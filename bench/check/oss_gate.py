#!/usr/bin/env python3
"""Real-world OSS TypeScript differential benchmark & accuracy gate for `mimir check`.

Benchmarks and diffs `mimir check` against `tsrs --fast`, `tsrs` (default), and
`tsgo` across the real-world open-source TypeScript corpus under
`references/oss-corpus/` (`zod`, `valibot`, `hono`, `kysely`, `type-fest`).

Generates clean, reproducible `tsconfig.mimir-diff.json` and `mimir.diff.toml`
files inside each gitignored corpus repo so all tools type-check the exact same
file set and compiler options with zero measurement artifacts.
"""

from __future__ import annotations

import argparse
import collections
import datetime
import json
import os
import platform
import re
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_CORPUS_DIR = REPO_ROOT / "references" / "oss-corpus"
DEFAULT_MIMIR_BIN = REPO_ROOT / "bin" / "mimir"
DEFAULT_TSGO_CACHE_PATHS = (
    Path.home() / ".cache" / "mimir-bench" / "bin" / "tsgo",
    Path("/home/colin/.cache/mimir-bench/bin/tsgo"),
)
DEFAULT_TSRS_CACHE_PATHS = (
    Path.home() / ".cache" / "mimir-bench" / "bin" / "tsrs",
    Path("/home/colin/.cache/mimir-bench/bin/tsrs"),
)

DEFAULT_TIMEOUT_S = 30.0
TOP_ERRORS_LIMIT = 5


@dataclass(frozen=True)
class ProjectSpec:
    name: str
    aliases: tuple[str, ...]
    rel_dir: str
    compiler_options: dict[str, Any]
    include: list[str]
    exclude: list[str] = field(default_factory=list)
    skip_lib_check: bool = True


PROJECTS: tuple[ProjectSpec, ...] = (
    ProjectSpec(
        name="zod-v4-src",
        aliases=("zod", "zod-v4"),
        rel_dir="zod/packages/zod",
        compiler_options={
            "target": "ES2022",
            "module": "ESNext",
            "moduleResolution": "bundler",
            "strict": True,
            "skipLibCheck": True,
            "noEmit": True,
            "types": ["node"],
            "lib": ["ES2022", "DOM"],
        },
        include=["src/v4/**/*.ts", "src/v3/**/*.ts"],
        exclude=["src/**/*.test.ts", "src/**/tests/**", "src/**/benchmarks/**"],
        skip_lib_check=True,
    ),
    ProjectSpec(
        name="valibot-src",
        aliases=("valibot",),
        rel_dir="valibot/library",
        compiler_options={
            "target": "ES2022",
            "module": "ESNext",
            "moduleResolution": "bundler",
            "allowImportingTsExtensions": True,
            "strict": True,
            "skipLibCheck": True,
            "noEmit": True,
            "lib": ["ES2022", "DOM"],
        },
        include=["src/**/*.ts"],
        exclude=["src/**/*.test.ts", "src/**/*.test-d.ts"],
        skip_lib_check=True,
    ),
    ProjectSpec(
        name="hono-src",
        aliases=("hono",),
        rel_dir="hono",
        compiler_options={
            "target": "ES2022",
            "module": "ESNext",
            "moduleResolution": "bundler",
            "strict": True,
            "skipLibCheck": True,
            "noEmit": True,
            "types": ["node"],
            "jsx": "react-jsx",
            "jsxImportSource": "./src/jsx",
            "lib": ["ES2022", "DOM", "DOM.Iterable"],
        },
        include=["src/**/*.ts", "src/**/*.tsx"],
        exclude=["src/**/*.test.ts", "src/**/*.test.tsx"],
        skip_lib_check=True,
    ),
    ProjectSpec(
        name="kysely-src",
        aliases=("kysely",),
        rel_dir="kysely",
        compiler_options={
            "target": "ES2022",
            "module": "ESNext",
            "moduleResolution": "bundler",
            "strict": True,
            "skipLibCheck": True,
            "noEmit": True,
            "types": ["node"],
            "lib": ["ES2022", "DOM"],
        },
        include=["src/**/*.ts"],
        exclude=[
            "src/**/*.test.ts",
            "src/dialect/postgres/**",
            "src/dialect/mysql/**",
            "src/dialect/sqlite/**",
            "src/dialect/mssql/**",
        ],
        skip_lib_check=True,
    ),
    ProjectSpec(
        name="type-fest",
        aliases=("typefest",),
        rel_dir="type-fest",
        compiler_options={
            "target": "ES2022",
            "module": "ESNext",
            "moduleResolution": "bundler",
            "strict": True,
            "skipLibCheck": False,
            "noEmit": True,
            "lib": ["ES2022", "DOM"],
        },
        include=["index.d.ts", "source/**/*.d.ts"],
        exclude=[],
        skip_lib_check=False,
    ),
)

PROJECT_BY_NAME: dict[str, ProjectSpec] = {p.name: p for p in PROJECTS}
PROJECT_BY_ALIAS: dict[str, ProjectSpec] = {}
for _spec in PROJECTS:
    PROJECT_BY_ALIAS[_spec.name] = _spec
    for _alias in _spec.aliases:
        PROJECT_BY_ALIAS[_alias] = _spec


@dataclass
class SingleRunResult:
    wall_ms: float
    peak_rss_mib: float
    exit_code: int
    timed_out: bool
    crashed: bool
    signal_name: str | None
    output: str


@dataclass
class ToolMeasurement:
    status: str  # "ok", "timeout", "crash", "error"
    exit_code: int | None
    timed_out: bool
    crashed: bool
    signal_name: str | None
    median_ms: float | None
    min_ms: float | None
    max_ms: float | None
    trial_ms: list[float]
    median_rss_mib: float | None
    trial_rss_mib: list[float]
    error_count: int | None
    warning_count: int
    top_errors: list[dict[str, Any]]
    failure_detail: str | None = None

    def to_dict(self) -> dict[str, Any]:
        d: dict[str, Any] = {
            "status": self.status,
            "exit_code": self.exit_code,
            "timed_out": self.timed_out,
            "crashed": self.crashed,
            "signal": self.signal_name,
            "median_ms": self.median_ms,
            "min_ms": self.min_ms,
            "max_ms": self.max_ms,
            "trial_ms": self.trial_ms,
            "median_rss_mib": self.median_rss_mib,
            "trial_rss_mib": self.trial_rss_mib,
            "error_count": self.error_count,
            "warning_count": self.warning_count,
            "top_errors": self.top_errors,
        }
        if self.failure_detail:
            d["failure_detail"] = self.failure_detail
        return d


# ---------------------------------------------------------------------------
# Config generation & project file counting
# ---------------------------------------------------------------------------


def write_diff_configs(spec: ProjectSpec, project_dir: Path) -> tuple[Path, Path]:
    """Write clean tsconfig.mimir-diff.json and mimir.diff.toml inside project_dir."""
    tsconfig_obj: dict[str, Any] = {
        "compilerOptions": spec.compiler_options,
        "include": spec.include,
    }
    if spec.exclude:
        tsconfig_obj["exclude"] = spec.exclude

    tsconfig_path = project_dir / "tsconfig.mimir-diff.json"
    tsconfig_path.write_text(json.dumps(tsconfig_obj, indent=2) + "\n", encoding="utf-8")

    skip_lib_str = "true" if spec.skip_lib_check else "false"
    mimir_toml_content = (
        "[workspace]\n"
        'include = ["**/*"]\n'
        'ignore = [".git/**", "node_modules/**", "dist/**", "build/**"]\n'
        "respect_gitignore = false\n"
        "threads = 0\n"
        "\n"
        "[check]\n"
        'tsconfig = "tsconfig.mimir-diff.json"\n'
        "svelte = false\n"
        "astro = false\n"
        "jsx = true\n"
        f"skip_lib_check = {skip_lib_str}\n"
        "warnings_as_errors = false\n"
    )
    mimir_toml_path = project_dir / "mimir.diff.toml"
    mimir_toml_path.write_text(mimir_toml_content, encoding="utf-8")
    return tsconfig_path, mimir_toml_path


def count_project_files(spec: ProjectSpec, project_dir: Path) -> int:
    """Count source files matching the project's tsconfig include/exclude globs."""
    included: set[Path] = set()
    for pat in spec.include:
        for p in project_dir.glob(pat):
            if not p.is_file():
                continue
            rel_parts = p.relative_to(project_dir).parts
            if ".git" in rel_parts or "node_modules" in rel_parts:
                continue
            included.add(p)

    if not spec.exclude or not included:
        return len(included)

    excluded_files: set[Path] = set()
    excluded_dirs: list[Path] = []
    for pat in spec.exclude:
        if pat.endswith("/**"):
            dir_pat = pat[:-3]
            for d in project_dir.glob(dir_pat):
                if d.is_dir():
                    excluded_dirs.append(d)
                elif d.is_file():
                    excluded_files.add(d)
        else:
            for p in project_dir.glob(pat):
                if p.is_file():
                    excluded_files.add(p)
                elif p.is_dir():
                    excluded_dirs.append(p)

    if not excluded_files and not excluded_dirs:
        return len(included)

    final_count = 0
    for f in included:
        if f in excluded_files:
            continue
        if any(d in f.parents for d in excluded_dirs):
            continue
        final_count += 1
    return final_count


# ---------------------------------------------------------------------------
# Diagnostic parsing & error clustering
# ---------------------------------------------------------------------------

# Compact mimir output:
#   path/file.ts:10:4-10:12 E[T3144] type_arg_constraint exp=...
#   1:1 E[T3156] instantiation_budget_limit at=0..0 ...
_MIMIR_DIAG_RE = re.compile(
    r"^(?:.+:)?\d+:\d+(?:-\d+:\d+)?\s+([EWHN])!?(?:\[([A-Za-z0-9_.-]+)\])?(?:\s+([^\s=]+))?"
)

# TypeScript (tsrs / tsgo) output:
#   source/foo.ts(12,4): error TS2344: ...
#   source/foo.ts:12:4 - error TS2344: ...
#   error TS5023: ...
_TS_DIAG_RE = re.compile(
    r"^(?:.+\(\d+,\d+\):\s+|.+:\d+:\d+\s+-\s+)?(error|warning)\s+(TS\d+):"
)


def parse_mimir_diagnostics(output: str) -> tuple[int, int, list[dict[str, Any]]]:
    """Parse mimir compact diagnostics -> (error_count, warning_count, top_5_clusters)."""
    errors = 0
    warnings = 0
    counts: collections.Counter[str] = collections.Counter()

    for line in output.splitlines():
        if not line or line[0] in (" ", "\t"):
            continue
        m = _MIMIR_DIAG_RE.match(line)
        if not m:
            continue
        sev, code, tag = m.group(1), m.group(2), m.group(3)
        if sev == "E":
            errors += 1
            if code and tag:
                key = f"{code}:{tag}"
            elif code:
                key = code
            elif tag:
                key = tag
            else:
                key = "unknown"
            counts[key] += 1
        elif sev == "W":
            warnings += 1

    top = [{"code": k, "count": v} for k, v in counts.most_common(TOP_ERRORS_LIMIT)]
    return errors, warnings, top


def parse_ts_diagnostics(output: str) -> tuple[int, int, list[dict[str, Any]]]:
    """Parse tsrs/tsgo diagnostics -> (error_count, warning_count, top_5_clusters)."""
    errors = 0
    warnings = 0
    counts: collections.Counter[str] = collections.Counter()

    for line in output.splitlines():
        if not line or line[0] in (" ", "\t"):
            continue
        m = _TS_DIAG_RE.match(line)
        if not m:
            continue
        sev, code = m.group(1), m.group(2)
        if sev == "error":
            errors += 1
            counts[code] += 1
        elif sev == "warning":
            warnings += 1

    top = [{"code": k, "count": v} for k, v in counts.most_common(TOP_ERRORS_LIMIT)]
    return errors, warnings, top


# ---------------------------------------------------------------------------
# Subprocess timing + Peak RSS measurement + Timeout & Crash detection
# ---------------------------------------------------------------------------


def _signal_name_for_rc(rc: int) -> str | None:
    if rc >= 0:
        return None
    sig_num = -rc
    try:
        return signal.Signals(sig_num).name
    except ValueError:
        return f"SIG{sig_num}"


def _run_once_timed(
    cmd: list[str],
    cwd: Path,
    timeout_s: float = DEFAULT_TIMEOUT_S,
    capture_output: bool = True,
    env: dict[str, str] | None = None,
) -> SingleRunResult:
    """Run cmd in cwd with exact per-child Peak RSS (`posix_spawnp` + `wait4`), timeout, and crash detection."""
    sys_name = platform.system()
    run_env = env if env is not None else os.environ

    if hasattr(os, "posix_spawnp") and hasattr(os, "wait4"):
        with tempfile.NamedTemporaryFile(prefix="mimir-oss-gate-", delete=True) as out_f:
            fd = out_f.fileno()
            prev_cwd = os.getcwd()
            os.chdir(cwd)
            timed_out = False
            finished = False
            lock = threading.Lock()
            pidfd: int | None = None
            timer: threading.Timer | None = None
            try:
                t0 = time.perf_counter_ns()
                pid = os.posix_spawnp(
                    cmd[0],
                    cmd,
                    run_env,
                    file_actions=[
                        (os.POSIX_SPAWN_DUP2, fd, 1),
                        (os.POSIX_SPAWN_DUP2, fd, 2),
                    ],
                )
                if hasattr(os, "pidfd_open") and hasattr(signal, "pidfd_send_signal"):
                    try:
                        pidfd = os.pidfd_open(pid, 0)
                    except OSError:
                        pidfd = None

                def _kill_on_timeout() -> None:
                    nonlocal timed_out
                    with lock:
                        if finished:
                            return
                        timed_out = True
                        try:
                            if pidfd is not None:
                                signal.pidfd_send_signal(pidfd, signal.SIGKILL)
                            else:
                                os.kill(pid, signal.SIGKILL)
                        except OSError:
                            pass

                timer = threading.Timer(timeout_s, _kill_on_timeout)
                timer.daemon = True
                timer.start()

                _, status, ru = os.wait4(pid, 0)
                t1 = time.perf_counter_ns()
            finally:
                with lock:
                    finished = True
                if timer is not None:
                    timer.cancel()
                if pidfd is not None:
                    try:
                        os.close(pidfd)
                    except OSError:
                        pass
                os.chdir(prev_cwd)

            rc = os.waitstatus_to_exitcode(status)
            wall_ms = (t1 - t0) / 1_000_000.0
            rss_mib = (ru.ru_maxrss / 1_048_576.0) if sys_name == "Darwin" else (ru.ru_maxrss / 1024.0)

            output = ""
            if capture_output:
                out_f.seek(0)
                output = out_f.read().decode("utf-8", errors="replace")

            crashed = (not timed_out) and (rc < 0)
            sig_name = _signal_name_for_rc(rc) if crashed else None
            return SingleRunResult(
                wall_ms=wall_ms,
                peak_rss_mib=rss_mib,
                exit_code=rc,
                timed_out=timed_out,
                crashed=crashed,
                signal_name=sig_name,
                output=output,
            )

    # Fallback when posix_spawnp/wait4 is unavailable.
    t0 = time.perf_counter_ns()
    try:
        proc = subprocess.run(
            cmd,
            cwd=cwd,
            env=run_env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=timeout_s,
        )
        t1 = time.perf_counter_ns()
        rc = proc.returncode
        crashed = rc < 0
        return SingleRunResult(
            wall_ms=(t1 - t0) / 1_000_000.0,
            peak_rss_mib=0.0,
            exit_code=rc,
            timed_out=False,
            crashed=crashed,
            signal_name=_signal_name_for_rc(rc) if crashed else None,
            output=proc.stdout if capture_output else "",
        )
    except subprocess.TimeoutExpired as exc:
        t1 = time.perf_counter_ns()
        out = exc.stdout.decode("utf-8", errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
        return SingleRunResult(
            wall_ms=(t1 - t0) / 1_000_000.0,
            peak_rss_mib=0.0,
            exit_code=-9,
            timed_out=True,
            crashed=False,
            signal_name=None,
            output=out if capture_output else "",
        )


def benchmark_tool(
    tool_kind: str,
    cmd: list[str],
    cwd: Path,
    warmup: int,
    runs: int,
    timeout_s: float,
) -> ToolMeasurement:
    """Benchmark a single tool on a project with warmup, median wall/RSS, and error clustering."""
    parser_fn = parse_mimir_diagnostics if tool_kind == "mimir" else parse_ts_diagnostics
    allowed_rcs = (0, 1) if tool_kind == "mimir" else (0, 1, 2)

    captured_output: str | None = None
    last_rc: int | None = None

    for _ in range(max(0, warmup)):
        res = _run_once_timed(cmd, cwd, timeout_s=timeout_s, capture_output=(captured_output is None))
        if res.timed_out:
            return ToolMeasurement(
                status="timeout",
                exit_code=res.exit_code,
                timed_out=True,
                crashed=False,
                signal_name=None,
                median_ms=round(res.wall_ms, 2),
                min_ms=None,
                max_ms=None,
                trial_ms=[],
                median_rss_mib=round(res.peak_rss_mib, 2) if res.peak_rss_mib > 0 else None,
                trial_rss_mib=[],
                error_count=None,
                warning_count=0,
                top_errors=[],
                failure_detail=f"timed out during warmup (>{timeout_s:g}s)",
            )
        if res.crashed:
            return ToolMeasurement(
                status="crash",
                exit_code=res.exit_code,
                timed_out=False,
                crashed=True,
                signal_name=res.signal_name,
                median_ms=round(res.wall_ms, 2),
                min_ms=None,
                max_ms=None,
                trial_ms=[],
                median_rss_mib=round(res.peak_rss_mib, 2) if res.peak_rss_mib > 0 else None,
                trial_rss_mib=[],
                error_count=None,
                warning_count=0,
                top_errors=[],
                failure_detail=f"crashed during warmup ({res.signal_name or f'rc={res.exit_code}'})",
            )
        if res.exit_code not in allowed_rcs:
            snippet = (res.output or "").strip().splitlines()[:3]
            return ToolMeasurement(
                status="error",
                exit_code=res.exit_code,
                timed_out=False,
                crashed=False,
                signal_name=None,
                median_ms=round(res.wall_ms, 2),
                min_ms=None,
                max_ms=None,
                trial_ms=[],
                median_rss_mib=round(res.peak_rss_mib, 2) if res.peak_rss_mib > 0 else None,
                trial_rss_mib=[],
                error_count=None,
                warning_count=0,
                top_errors=[],
                failure_detail=f"unexpected exit code {res.exit_code}: {' | '.join(snippet)}",
            )
        if captured_output is None:
            captured_output = res.output
        last_rc = res.exit_code

    trial_ms: list[float] = []
    trial_rss: list[float] = []

    for i in range(max(1, runs)):
        need_out = (captured_output is None) and (i == 0)
        res = _run_once_timed(cmd, cwd, timeout_s=timeout_s, capture_output=need_out)
        if res.timed_out:
            return ToolMeasurement(
                status="timeout",
                exit_code=res.exit_code,
                timed_out=True,
                crashed=False,
                signal_name=None,
                median_ms=round(res.wall_ms, 2),
                min_ms=None,
                max_ms=None,
                trial_ms=trial_ms,
                median_rss_mib=round(res.peak_rss_mib, 2) if res.peak_rss_mib > 0 else None,
                trial_rss_mib=trial_rss,
                error_count=None,
                warning_count=0,
                top_errors=[],
                failure_detail=f"timed out on run {i + 1}/{runs} (>{timeout_s:g}s)",
            )
        if res.crashed:
            return ToolMeasurement(
                status="crash",
                exit_code=res.exit_code,
                timed_out=False,
                crashed=True,
                signal_name=res.signal_name,
                median_ms=round(res.wall_ms, 2),
                min_ms=None,
                max_ms=None,
                trial_ms=trial_ms,
                median_rss_mib=round(res.peak_rss_mib, 2) if res.peak_rss_mib > 0 else None,
                trial_rss_mib=trial_rss,
                error_count=None,
                warning_count=0,
                top_errors=[],
                failure_detail=f"crashed on run {i + 1}/{runs} ({res.signal_name or f'rc={res.exit_code}'})",
            )
        if res.exit_code not in allowed_rcs:
            if not need_out:
                err_probe = _run_once_timed(cmd, cwd, timeout_s=timeout_s, capture_output=True)
                snippet = err_probe.output.strip().splitlines()[:3]
            else:
                snippet = res.output.strip().splitlines()[:3]
            return ToolMeasurement(
                status="error",
                exit_code=res.exit_code,
                timed_out=False,
                crashed=False,
                signal_name=None,
                median_ms=round(res.wall_ms, 2),
                min_ms=None,
                max_ms=None,
                trial_ms=trial_ms,
                median_rss_mib=round(res.peak_rss_mib, 2) if res.peak_rss_mib > 0 else None,
                trial_rss_mib=trial_rss,
                error_count=None,
                warning_count=0,
                top_errors=[],
                failure_detail=f"unexpected exit code {res.exit_code}: {' | '.join(snippet)}",
            )
        if need_out:
            captured_output = res.output
        last_rc = res.exit_code
        trial_ms.append(round(res.wall_ms, 3))
        trial_rss.append(round(res.peak_rss_mib, 2))

    err_count, warn_count, top_errors = parser_fn(captured_output or "")
    return ToolMeasurement(
        status="ok",
        exit_code=last_rc,
        timed_out=False,
        crashed=False,
        signal_name=None,
        median_ms=round(statistics.median(trial_ms), 2),
        min_ms=round(min(trial_ms), 2),
        max_ms=round(max(trial_ms), 2),
        trial_ms=trial_ms,
        median_rss_mib=round(statistics.median(trial_rss), 2),
        trial_rss_mib=trial_rss,
        error_count=err_count,
        warning_count=warn_count,
        top_errors=top_errors,
    )


# ---------------------------------------------------------------------------
# Binary resolution & host metadata
# ---------------------------------------------------------------------------


def _is_exec(p: Path) -> bool:
    return p.is_file() and os.access(p, os.X_OK)


def resolve_mimir(path_arg: str | None) -> Path:
    if path_arg:
        p = Path(path_arg).expanduser()
        if not p.is_absolute():
            p = (Path.cwd() / p).resolve()
        if not _is_exec(p):
            raise SystemExit(f"error: mimir binary not found or not executable: {p}")
        return p
    for candidate in (Path.cwd() / "bin" / "mimir", DEFAULT_MIMIR_BIN):
        if _is_exec(candidate):
            return candidate.resolve()
    which = shutil.which("mimir")
    if which:
        return Path(which).resolve()
    raise SystemExit(f"error: mimir binary not found (tried {DEFAULT_MIMIR_BIN} and PATH)")


def resolve_optional_tool(
    name: str,
    path_arg: str | None,
    cache_candidates: tuple[Path, ...],
) -> Path | None:
    if path_arg:
        p = Path(path_arg).expanduser()
        if not p.is_absolute():
            p = (Path.cwd() / p).resolve()
        if not _is_exec(p):
            raise SystemExit(f"error: {name} binary not found or not executable: {p}")
        return p
    xdg_cache = os.environ.get("XDG_CACHE_HOME")
    if xdg_cache:
        xdg_bin = Path(xdg_cache) / "mimir-bench" / "bin" / name
        if _is_exec(xdg_bin):
            return xdg_bin.resolve()
    for candidate in cache_candidates:
        if _is_exec(candidate):
            return candidate.resolve()
    which = shutil.which(name)
    if which:
        return Path(which).resolve()
    return None


def detect_host_meta() -> dict[str, Any]:
    cpu_model = platform.processor() or ""
    cpuinfo = Path("/proc/cpuinfo")
    if cpuinfo.is_file():
        for line in cpuinfo.read_text(encoding="utf-8", errors="ignore").splitlines():
            if line.lower().startswith("model name"):
                cpu_model = line.split(":", 1)[1].strip()
                break
    git_sha = ""
    try:
        gp = subprocess.run(
            ["git", "rev-parse", "--short=12", "HEAD"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            timeout=3,
        )
        if gp.returncode == 0:
            git_sha = gp.stdout.strip()
    except Exception:
        pass
    return {
        "os": platform.system().lower(),
        "arch": platform.machine(),
        "cpu_model": cpu_model,
        "logical_cores": os.cpu_count() or 1,
        "git_sha": git_sha,
    }


# ---------------------------------------------------------------------------
# Formatting & baseline comparison
# ---------------------------------------------------------------------------


def _fmt_cell(m: dict[str, Any] | None, ratio: float | None = None, show_ratio: bool = False) -> str:
    if m is None:
        return "-"
    st = m["status"]
    if st == "timeout":
        sec = (m.get("median_ms") or 0.0) / 1000.0
        return f"TIMEOUT({sec:.2f}s)" if sec < 10.0 else f"TIMEOUT({sec:.1f}s)"
    if st == "crash":
        sig = m.get("signal") or f"rc={m.get('exit_code')}"
        return f"CRASH({sig})"
    if st != "ok":
        return f"ERR(rc={m.get('exit_code')})"

    ms = m["median_ms"]
    rss = m["median_rss_mib"]
    errs = m["error_count"]
    base = f"{ms:>7.1f}ms {rss:>6.1f}MiB {errs:>5}e"
    if show_ratio:
        r_str = f"[{ratio:>5.2f}x]" if ratio is not None else "[  n/a]"
        return f"{base} {r_str}"
    return base


def _fmt_top_errors(m: dict[str, Any]) -> str:
    st = m["status"]
    if st == "timeout":
        return m.get("failure_detail") or "TIMEOUT"
    if st == "crash":
        return m.get("failure_detail") or f"CRASH({m.get('signal')})"
    if st != "ok":
        return m.get("failure_detail") or f"ERROR(rc={m.get('exit_code')})"
    errs = m["error_count"]
    if not errs:
        return "clean (0 errors)"
    clusters = m.get("top_errors") or []
    if not clusters:
        return f"{errs} errors (unclassified)"
    return ", ".join(f"{c['code']}({c['count']})" for c in clusters)


def print_report(
    report: dict[str, Any],
    has_tsrs: bool,
    has_tsgo: bool,
    baseline_cmp: list[dict[str, Any]] | None,
) -> None:
    cfg = report["config"]
    host = report["host"]
    threads_label = str(cfg["threads"]) if cfg["threads"] is not None else "auto"
    sha = host["git_sha"] or "unknown"
    print(
        f"oss_gate | runs={cfg['runs']} warmup={cfg['warmup']} timeout={cfg['timeout_s']:g}s "
        f"threads={threads_label} | host={host['arch']} ({host['logical_cores']}c) | sha={sha}"
    )
    tools = cfg["tools"]
    print(f"  mimir: {tools['mimir']}")
    if has_tsrs:
        print(f"  tsrs:  {tools['tsrs']}")
    if has_tsgo:
        print(f"  tsgo:  {tools['tsgo']}")

    skipped = report.get("skipped_projects") or []
    for sk in skipped:
        print(f"  [skip] {sk['project']}: directory not found ({sk['expected_dir']})")

    projects = report.get("projects") or {}
    if not projects:
        print("\nNo OSS corpus projects found to benchmark.")
        print(f"Expected corpus directory: {cfg['corpus_dir']}")
        return

    print("")
    if has_tsrs:
        print("Note: [Nx] on tsrs --fast = tsrs_fast_ms / mimir_ms (>1.00x means mimir is faster).")
        print("")

    headers = ["Project", "Files", "mimir (wall / RSS / errs)"]
    widths = [13, 5, 26]
    if has_tsrs:
        headers.extend(["tsrs --fast (wall / RSS / errs / vs)", "tsrs (wall / RSS / errs)"])
        widths.extend([36, 26])
    if has_tsgo:
        headers.append("tsgo (wall / RSS / errs)")
        widths.append(26)

    rows: list[list[str]] = []
    for pname, entry in projects.items():
        row = [
            pname,
            str(entry["files"]),
            _fmt_cell(entry.get("mimir")),
        ]
        if has_tsrs:
            row.append(
                _fmt_cell(
                    entry.get("tsrs_fast"),
                    ratio=entry.get("speedup_vs_tsrs_fast"),
                    show_ratio=True,
                )
            )
            row.append(_fmt_cell(entry.get("tsrs")))
        if has_tsgo:
            row.append(_fmt_cell(entry.get("tsgo")))
        rows.append(row)

    for r in rows:
        for idx, cell in enumerate(r):
            if len(cell) > widths[idx]:
                widths[idx] = len(cell)
    for idx, h in enumerate(headers):
        if len(h) > widths[idx]:
            widths[idx] = len(h)

    def _fmt_row(cols: list[str]) -> str:
        parts = []
        for idx, c in enumerate(cols):
            if idx == 1:
                parts.append(f"{c:>{widths[idx]}}")
            else:
                parts.append(f"{c:<{widths[idx]}}")
        return " | ".join(parts)

    print(_fmt_row(headers))
    print("-+-".join("-" * w for w in widths))
    for r in rows:
        print(_fmt_row(r))

    print("\nTop-5 Error Clusters:")
    for pname, entry in projects.items():
        slc_tag = "skipLibCheck=false" if not entry["skip_lib_check"] else "skipLibCheck=true"
        print(f"  {pname} ({entry['files']} files, {slc_tag}):")
        tool_labels: list[tuple[str, str]] = [("mimir", "mimir")]
        if has_tsrs:
            tool_labels.extend([("tsrs_fast", "tsrs --fast"), ("tsrs", "tsrs")])
        if has_tsgo:
            tool_labels.append(("tsgo", "tsgo"))
        for key, label in tool_labels:
            tm = entry.get(key)
            if tm is None:
                continue
            errs_str = str(tm["error_count"]) if tm["error_count"] is not None else tm["status"].upper()
            print(f"    {label:<11} [{errs_str:>7}]: {_fmt_top_errors(tm)}")

    if baseline_cmp is not None:
        print("\nBaseline Comparison (mimir vs baseline):")
        for item in baseline_cmp:
            pname = item["project"]
            if item.get("note"):
                print(f"  {pname:<13}: {item['note']}")
                continue
            wd = item["wall_delta_pct"]
            rd = item["rss_delta_pct"]
            ed = item["error_delta"]
            print(
                f"  {pname:<13}: "
                f"wall {item['cur_ms']:>7.1f}ms vs {item['base_ms']:>7.1f}ms ({wd:+6.1f}%) | "
                f"rss {item['cur_rss_mib']:>6.1f}MiB vs {item['base_rss_mib']:>6.1f}MiB ({rd:+5.1f}%) | "
                f"errs {item['cur_errors']:>4} vs {item['base_errors']:>4} ({ed:+d})"
            )


def compute_baseline_diff(
    current: dict[str, Any],
    baseline: dict[str, Any],
) -> list[dict[str, Any]]:
    results: list[dict[str, Any]] = []
    base_projects = baseline.get("projects") or {}
    for pname, cur_entry in (current.get("projects") or {}).items():
        base_entry = base_projects.get(pname)
        if not base_entry:
            results.append({"project": pname, "note": "not present in baseline"})
            continue
        cur_m = cur_entry.get("mimir")
        base_m = base_entry.get("mimir")
        if not cur_m or not base_m:
            results.append({"project": pname, "note": "missing mimir measurement"})
            continue
        if cur_m["status"] != "ok" or base_m["status"] != "ok":
            results.append(
                {
                    "project": pname,
                    "note": f"status changed: baseline={base_m['status']} -> current={cur_m['status']}",
                }
            )
            continue
        cur_ms = float(cur_m["median_ms"])
        base_ms = float(base_m["median_ms"])
        wall_delta_pct = ((cur_ms - base_ms) / base_ms * 100.0) if base_ms > 0 else 0.0

        cur_rss = float(cur_m["median_rss_mib"])
        base_rss = float(base_m["median_rss_mib"])
        rss_delta_pct = ((cur_rss - base_rss) / base_rss * 100.0) if base_rss > 0 else 0.0

        cur_err = int(cur_m["error_count"])
        base_err = int(base_m["error_count"])
        results.append(
            {
                "project": pname,
                "cur_ms": cur_ms,
                "base_ms": base_ms,
                "wall_delta_pct": round(wall_delta_pct, 2),
                "cur_rss_mib": cur_rss,
                "base_rss_mib": base_rss,
                "rss_delta_pct": round(rss_delta_pct, 2),
                "cur_errors": cur_err,
                "base_errors": base_err,
                "error_delta": cur_err - base_err,
            }
        )
    return results


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def build_parser() -> argparse.ArgumentParser:
    project_names = ",".join(p.name for p in PROJECTS)
    p = argparse.ArgumentParser(
        description=(
            "Differential benchmark & accuracy gate comparing `mimir check` against "
            "`tsrs --fast`, `tsrs`, and `tsgo` across the real-world OSS TypeScript corpus."
        )
    )
    p.add_argument(
        "--corpus-dir",
        default=str(DEFAULT_CORPUS_DIR),
        help=f"Path to OSS corpus directory (default: {DEFAULT_CORPUS_DIR})",
    )
    p.add_argument(
        "--projects",
        default=project_names,
        help=f"Comma-separated project names or aliases (default: {project_names})",
    )
    p.add_argument(
        "--runs",
        type=int,
        default=3,
        help="Number of measured warm runs per tool/project (default: 3)",
    )
    p.add_argument(
        "--warmup",
        type=int,
        default=1,
        help="Number of warmup runs per tool/project (default: 1)",
    )
    p.add_argument(
        "--timeout",
        type=float,
        default=DEFAULT_TIMEOUT_S,
        help=f"Per-invocation timeout in seconds (default: {DEFAULT_TIMEOUT_S:.0f})",
    )
    p.add_argument(
        "--mimir",
        default=None,
        help="Path to mimir binary (default: ./bin/mimir or PATH)",
    )
    p.add_argument(
        "--tsrs",
        default=None,
        help="Path to tsrs binary (default: ~/.cache/mimir-bench/bin/tsrs or PATH)",
    )
    p.add_argument(
        "--tsgo",
        default=None,
        help="Path to tsgo binary (default: ~/.cache/mimir-bench/bin/tsgo or PATH)",
    )
    p.add_argument(
        "--no-tsgo",
        action="store_true",
        help="Skip benchmarking tsgo",
    )
    p.add_argument(
        "--no-tsrs",
        action="store_true",
        help="Skip benchmarking tsrs and tsrs --fast",
    )
    p.add_argument(
        "--threads",
        type=int,
        default=None,
        help="Worker threads for mimir check (0 = auto; 1 also passes --singleThreaded to tsrs/tsgo)",
    )
    p.add_argument(
        "--json",
        action="store_true",
        help="Emit full structured JSON report to stdout",
    )
    p.add_argument(
        "--save-baseline",
        default=None,
        help="Write JSON benchmark report to this path",
    )
    p.add_argument(
        "--compare-baseline",
        default=None,
        help="Compare measured mimir results against a previously saved JSON baseline",
    )
    return p


def resolve_selected_projects(projects_arg: str) -> list[ProjectSpec]:
    selected: list[ProjectSpec] = []
    seen: set[str] = set()
    for raw in projects_arg.split(","):
        token = raw.strip()
        if not token:
            continue
        spec = PROJECT_BY_ALIAS.get(token)
        if spec is None:
            valid = ", ".join(p.name for p in PROJECTS)
            raise SystemExit(f"error: unknown project '{token}' (choose from: {valid})")
        if spec.name not in seen:
            seen.add(spec.name)
            selected.append(spec)
    if not selected:
        raise SystemExit("error: --projects must select at least one project")
    return selected


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)

    if args.runs < 1:
        raise SystemExit("error: --runs must be >= 1")
    if args.warmup < 0:
        raise SystemExit("error: --warmup must be >= 0")
    if args.timeout <= 0:
        raise SystemExit("error: --timeout must be > 0")
    if args.threads is not None and (args.threads < 0 or args.threads > 256):
        raise SystemExit("error: --threads must be in 0..256")

    corpus_dir = Path(args.corpus_dir).expanduser().resolve()
    selected = resolve_selected_projects(args.projects)
    mimir_bin = resolve_mimir(args.mimir)

    tsrs_bin: Path | None = None
    if not args.no_tsrs:
        tsrs_bin = resolve_optional_tool("tsrs", args.tsrs, DEFAULT_TSRS_CACHE_PATHS)
        if tsrs_bin is None and not args.json:
            print("note: tsrs binary not found; skipping tsrs benchmarks (pass --tsrs <path> or --no-tsrs)", file=sys.stderr)

    tsgo_bin: Path | None = None
    if not args.no_tsgo:
        tsgo_bin = resolve_optional_tool("tsgo", args.tsgo, DEFAULT_TSGO_CACHE_PATHS)
        if tsgo_bin is None and not args.json:
            print("note: tsgo binary not found; skipping tsgo benchmarks (pass --tsgo <path> or --no-tsgo)", file=sys.stderr)

    report: dict[str, Any] = {
        "schema_version": "1.0",
        "timestamp_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "host": detect_host_meta(),
        "config": {
            "corpus_dir": str(corpus_dir),
            "warmup": args.warmup,
            "runs": args.runs,
            "timeout_s": args.timeout,
            "threads": args.threads,
            "tools": {
                "mimir": str(mimir_bin),
                "tsrs": str(tsrs_bin) if tsrs_bin is not None else None,
                "tsgo": str(tsgo_bin) if tsgo_bin is not None else None,
            },
        },
        "skipped_projects": [],
        "projects": {},
    }

    for spec in selected:
        proj_dir = corpus_dir / spec.rel_dir
        if not proj_dir.is_dir():
            report["skipped_projects"].append(
                {
                    "project": spec.name,
                    "rel_dir": spec.rel_dir,
                    "expected_dir": str(proj_dir),
                }
            )
            continue

        tsconfig_path, mimir_toml_path = write_diff_configs(spec, proj_dir)
        file_count = count_project_files(spec, proj_dir)

        mimir_cmd = [str(mimir_bin), "check", "--config", str(mimir_toml_path)]
        if args.threads is not None:
            mimir_cmd.extend(["--threads", str(args.threads)])

        m_mimir = benchmark_tool("mimir", mimir_cmd, proj_dir, args.warmup, args.runs, args.timeout)

        entry: dict[str, Any] = {
            "rel_dir": spec.rel_dir,
            "files": file_count,
            "skip_lib_check": spec.skip_lib_check,
            "mimir": m_mimir.to_dict(),
        }

        single_thread_flag = ["--singleThreaded"] if args.threads == 1 else []

        if tsrs_bin is not None:
            tsrs_fast_cmd = [
                str(tsrs_bin),
                "--fast",
                *single_thread_flag,
                "--project",
                str(tsconfig_path),
                "--noEmit",
            ]
            tsrs_cmd = [
                str(tsrs_bin),
                *single_thread_flag,
                "--project",
                str(tsconfig_path),
                "--noEmit",
            ]
            m_tsrs_fast = benchmark_tool("tsrs_fast", tsrs_fast_cmd, proj_dir, args.warmup, args.runs, args.timeout)
            m_tsrs = benchmark_tool("tsrs", tsrs_cmd, proj_dir, args.warmup, args.runs, args.timeout)
            entry["tsrs_fast"] = m_tsrs_fast.to_dict()
            entry["tsrs"] = m_tsrs.to_dict()

            if (
                m_mimir.status == "ok"
                and m_tsrs_fast.status == "ok"
                and m_mimir.median_ms
                and m_tsrs_fast.median_ms
            ):
                entry["speedup_vs_tsrs_fast"] = round(m_tsrs_fast.median_ms / m_mimir.median_ms, 2)
            else:
                entry["speedup_vs_tsrs_fast"] = None

            if (
                m_mimir.status == "ok"
                and m_tsrs.status == "ok"
                and m_mimir.median_ms
                and m_tsrs.median_ms
            ):
                entry["speedup_vs_tsrs"] = round(m_tsrs.median_ms / m_mimir.median_ms, 2)
            else:
                entry["speedup_vs_tsrs"] = None

        if tsgo_bin is not None:
            tsgo_cmd = [
                str(tsgo_bin),
                *single_thread_flag,
                "--project",
                str(tsconfig_path),
                "--noEmit",
            ]
            m_tsgo = benchmark_tool("tsgo", tsgo_cmd, proj_dir, args.warmup, args.runs, args.timeout)
            entry["tsgo"] = m_tsgo.to_dict()
            if (
                m_mimir.status == "ok"
                and m_tsgo.status == "ok"
                and m_mimir.median_ms
                and m_tsgo.median_ms
            ):
                entry["speedup_vs_tsgo"] = round(m_tsgo.median_ms / m_mimir.median_ms, 2)
            else:
                entry["speedup_vs_tsgo"] = None

        report["projects"][spec.name] = entry

    baseline_cmp: list[dict[str, Any]] | None = None
    if args.compare_baseline:
        base_path = Path(args.compare_baseline).expanduser()
        if not base_path.is_file():
            raise SystemExit(f"error: baseline file not found: {base_path}")
        baseline_data = json.loads(base_path.read_text(encoding="utf-8"))
        baseline_cmp = compute_baseline_diff(report, baseline_data)
        report["baseline_comparison"] = baseline_cmp

    if args.save_baseline:
        save_path = Path(args.save_baseline).expanduser()
        save_path.parent.mkdir(parents=True, exist_ok=True)
        save_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print_report(report, has_tsrs=(tsrs_bin is not None), has_tsgo=(tsgo_bin is not None), baseline_cmp=baseline_cmp)
        if args.save_baseline:
            print(f"\nbaseline saved -> {args.save_baseline}")

    return 0


if __name__ == "__main__":
    sys.exit(main())
