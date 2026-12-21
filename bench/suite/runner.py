#!/usr/bin/env python3
"""Unified, fair, bidirectional cross-machine benchmark runner for Mimir.

Orchestrates all 14 benchmark suites across local and optional SSH peer hosts,
lazily builds drivers into ~/.cache/mimir-bench/, runs interleaved A/B trials
(in-process and cold-CLI via os.wait4), writes JSON + Markdown reports, and
enforces baseline speed/RSS regression gates.

Python 3 stdlib only.
"""

from __future__ import annotations

import argparse
import concurrent.futures
from dataclasses import dataclass
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from typing import Any, Optional

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from fixtures import (  # noqa: E402
    DEFAULT_CACHE_DIR,
    MaterializedFixtures,
    ensure_fixtures,
)
from schema import (  # noqa: E402
    DEFAULT_RSS_REGRESSION_PCT,
    DEFAULT_SPEED_REGRESSION_PCT,
    BaselineDiffReport,
    CombinedReport,
    ComparisonRow,
    DriverSample,
    HostInfo,
    HostRunReport,
    TrialSummary,
    compare_against_baseline,
    emit_framed_json,
    extract_framed_json,
    parse_driver_json_line,
)
from suites import (  # noqa: E402
    SUITES,
    CaseSpec,
    SuiteSpec,
    filter_cases,
    resolve_suites,
)

DEFAULT_HOST_CONFIG_PATH = Path.home() / ".config" / "mimir" / "bench-hosts.json"
DEFAULT_RESULTS_DIR = REPO_ROOT / "bench" / "results"
DEFAULT_BASELINES_DIR = REPO_ROOT / "bench" / "baselines"

EXTRA_TOOL_DIRS = (
    Path.home() / ".local" / "bin",
    Path.home() / ".cargo" / "bin",
    Path("/usr/local/go/bin"),
    Path("/usr/local/bin"),
    Path("/opt/homebrew/bin"),
)


# ---------------------------------------------------------------------------
# Logging & Host Configuration
# ---------------------------------------------------------------------------


def _log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


def _utc_now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


@dataclass(frozen=True)
class PeerConfig:
    id: str
    ssh: str
    repo: str


@dataclass(frozen=True)
class HostConfig:
    self_id: str
    peer: Optional[PeerConfig] = None
    source: str = "auto"


def default_host_id() -> str:
    host = socket.gethostname().split(".")[0].lower()
    arch = platform.machine().lower()
    if arch == "aarch64":
        arch = "arm64"
    return f"{host}-{arch}"


def load_host_config(config_path: Optional[Path] = None) -> HostConfig:
    """Load ~/.config/mimir/bench-hosts.json with optional MIMIR_BENCH_PEER override."""
    env_cfg = os.environ.get("MIMIR_BENCH_HOSTS_CONFIG", "").strip()
    path = config_path or (Path(env_cfg).expanduser() if env_cfg else DEFAULT_HOST_CONFIG_PATH)

    self_id = default_host_id()
    peer: Optional[PeerConfig] = None
    source = "auto"

    if path.is_file():
        try:
            raw = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(raw, dict):
                if raw.get("self_id"):
                    self_id = str(raw["self_id"])
                p_raw = raw.get("peer")
                if isinstance(p_raw, dict) and p_raw.get("ssh") and p_raw.get("repo"):
                    peer = PeerConfig(
                        id=str(p_raw.get("id") or p_raw["ssh"]),
                        ssh=str(p_raw["ssh"]),
                        repo=str(p_raw["repo"]),
                    )
                source = str(path)
        except (OSError, json.JSONDecodeError) as exc:
            _log(f"[warn] ignoring malformed host config {path}: {exc}")

    env_peer = os.environ.get("MIMIR_BENCH_PEER", "").strip()
    if env_peer:
        parts = env_peer.split(":")
        if len(parts) >= 2 and parts[0] and parts[1]:
            peer_ssh = parts[0]
            peer_repo = parts[1]
            peer_id = parts[2] if len(parts) >= 3 and parts[2] else peer_ssh
            peer = PeerConfig(id=peer_id, ssh=peer_ssh, repo=peer_repo)
            source = "env:MIMIR_BENCH_PEER"

    return HostConfig(self_id=self_id, peer=peer, source=source)


def write_host_config(
    *,
    config_path: Path,
    self_id: str,
    peer_id: str,
    peer_ssh: str,
    peer_repo: str,
) -> Path:
    config_path.parent.mkdir(parents=True, exist_ok=True)
    payload = {
        "self_id": self_id,
        "peer": {
            "id": peer_id,
            "ssh": peer_ssh,
            "repo": peer_repo,
        },
    }
    config_path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    return config_path


# ---------------------------------------------------------------------------
# Toolchain, Hardware, and Git Probing
# ---------------------------------------------------------------------------


def find_tool(name: str, env_var: str = "") -> Optional[str]:
    if env_var:
        override = os.environ.get(env_var, "").strip()
        if override and os.access(override, os.X_OK):
            return override
    found = shutil.which(name)
    if found:
        return found
    for d in EXTRA_TOOL_DIRS:
        candidate = d / name
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
    return None


def _run_quick_cmd(cmd: list[str], cwd: Optional[Path] = None, timeout: float = 5.0) -> tuple[int, str]:
    try:
        res = subprocess.run(
            cmd,
            cwd=str(cwd) if cwd else None,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=timeout,
            check=False,
        )
        return res.returncode, res.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return 1, ""


def detect_physical_cores() -> int:
    """Detect physical CPU core count across Linux (ARM64 + x86_64) and macOS."""
    if sys.platform == "darwin":
        rc, out = _run_quick_cmd(["sysctl", "-n", "hw.physicalcpu"])
        if rc == 0 and out.isdigit() and int(out) > 0:
            return int(out)
    elif sys.platform.startswith("linux"):
        cpu_base = Path("/sys/devices/system/cpu")
        if cpu_base.is_dir():
            groups: set[str] = set()
            for entry in sorted(cpu_base.glob("cpu[0-9]*")):
                topo = entry / "topology"
                for fname in ("core_cpus_list", "thread_siblings_list"):
                    p = topo / fname
                    if p.is_file():
                        try:
                            val = p.read_text(encoding="utf-8").strip()
                            if val:
                                groups.add(val)
                                break
                        except OSError:
                            pass
            if groups:
                return len(groups)
        try:
            text = Path("/proc/cpuinfo").read_text(encoding="utf-8", errors="replace")
            pairs: set[tuple[str, str]] = set()
            phys = ""
            core = ""
            for line in text.splitlines():
                if not line.strip():
                    if phys and core:
                        pairs.add((phys, core))
                    phys, core = "", ""
                elif line.startswith("physical id"):
                    phys = line.split(":", 1)[1].strip()
                elif line.startswith("core id"):
                    core = line.split(":", 1)[1].strip()
            if phys and core:
                pairs.add((phys, core))
            if pairs:
                return len(pairs)
        except OSError:
            pass
    return max(1, os.cpu_count() or 1)


def detect_cpu_model() -> str:
    if sys.platform == "darwin":
        rc, out = _run_quick_cmd(["sysctl", "-n", "machdep.cpu.brand_string"])
        if rc == 0 and out:
            return out
    elif sys.platform.startswith("linux"):
        rc, out = _run_quick_cmd(["lscpu"])
        if rc == 0 and out:
            for line in out.splitlines():
                if line.lower().startswith("model name:"):
                    val = line.split(":", 1)[1].strip()
                    if val and val != "-":
                        return val
        try:
            text = Path("/proc/cpuinfo").read_text(encoding="utf-8", errors="replace")
            for line in text.splitlines():
                if line.startswith("model name") or line.startswith("Model"):
                    val = line.split(":", 1)[1].strip()
                    if val:
                        return val
        except OSError:
            pass
    return platform.processor() or platform.machine()


def detect_ram_gib() -> float:
    if sys.platform == "darwin":
        rc, out = _run_quick_cmd(["sysctl", "-n", "hw.memsize"])
        if rc == 0 and out.isdigit():
            return round(int(out) / (1024.0 ** 3), 2)
    elif sys.platform.startswith("linux"):
        try:
            for line in Path("/proc/meminfo").read_text(encoding="utf-8").splitlines():
                if line.startswith("MemTotal:"):
                    parts = line.split()
                    if len(parts) >= 2 and parts[1].isdigit():
                        return round(int(parts[1]) / (1024.0 ** 2), 2)
        except OSError:
            pass
    return 0.0


def detect_git_state(
    repo_root: Path,
    *,
    sha_override: str = "",
    dirty_override: Optional[bool] = None,
) -> tuple[str, str, bool, str]:
    """Return (short_sha, full_sha, dirty, branch)."""
    if sha_override:
        return sha_override[:12], sha_override, bool(dirty_override), ""
    rc, full_sha = _run_quick_cmd(["git", "rev-parse", "HEAD"], cwd=repo_root)
    if rc != 0 or not re.fullmatch(r"[0-9a-fA-F]{40}", full_sha):
        return "unknown", "", False, ""
    _, branch = _run_quick_cmd(["git", "rev-parse", "--abbrev-ref", "HEAD"], cwd=repo_root)
    _, status_out = _run_quick_cmd(["git", "status", "--porcelain"], cwd=repo_root)
    dirty = bool(status_out.strip())
    return full_sha[:12], full_sha, dirty, branch


def detect_toolchains() -> dict[str, str]:
    versions: dict[str, str] = {"python": platform.python_version()}
    probes = (
        ("odin", "ODIN", ["version"]),
        ("rustc", "", ["--version"]),
        ("cargo", "", ["--version"]),
        ("go", "", ["version"]),
        ("node", "", ["--version"]),
    )
    for name, env_var, args in probes:
        exe = find_tool(name, env_var)
        if not exe:
            versions[name] = "missing"
            continue
        rc, out = _run_quick_cmd([exe, *args])
        versions[name] = out.splitlines()[0].strip() if rc == 0 and out else "present"
    return versions


def collect_host_info(
    host_id: str,
    repo_root: Path,
    *,
    sha_override: str = "",
    dirty_override: Optional[bool] = None,
) -> HostInfo:
    short_sha, _, dirty, branch = detect_git_state(
        repo_root, sha_override=sha_override, dirty_override=dirty_override
    )
    arch = platform.machine().lower()
    if arch == "aarch64":
        arch = "arm64"
    return HostInfo(
        host_id=host_id,
        hostname=socket.gethostname(),
        os=platform.system().lower(),
        arch=arch,
        cpu_model=detect_cpu_model(),
        physical_cores=detect_physical_cores(),
        logical_cores=max(1, os.cpu_count() or 1),
        ram_gib=detect_ram_gib(),
        toolchains=detect_toolchains(),
        git_sha=short_sha,
        git_dirty=dirty,
        git_branch=branch,
    )


# ---------------------------------------------------------------------------
# Subprocess Execution & Exact Cold-CLI / Peak RSS Measurement (os.wait4)
# ---------------------------------------------------------------------------


@dataclass
class ExecResult:
    returncode: int
    wall_ms: float
    peak_rss_mib: float
    stdout: str
    stderr: str


def _maxrss_to_mib(ru_maxrss: int) -> float:
    if sys.platform == "darwin":
        return ru_maxrss / (1024.0 * 1024.0)
    return ru_maxrss / 1024.0


def run_measured(
    cmd: list[str],
    *,
    cwd: Optional[Path] = None,
    env: Optional[dict[str, str]] = None,
) -> ExecResult:
    """Execute a subprocess measuring exact wall-clock ms and child Peak RSS via os.wait4."""
    proc_env = env if env is not None else os.environ.copy()

    with tempfile.TemporaryFile() as out_f, tempfile.TemporaryFile() as err_f:
        if cwd is None and hasattr(os, "posix_spawnp") and hasattr(os, "wait4"):
            t0 = time.perf_counter_ns()
            pid = os.posix_spawnp(
                cmd[0],
                cmd,
                proc_env,
                file_actions=[
                    (os.POSIX_SPAWN_DUP2, out_f.fileno(), 1),
                    (os.POSIX_SPAWN_DUP2, err_f.fileno(), 2),
                ],
            )
            _, status, ru = os.wait4(pid, 0)
            t1 = time.perf_counter_ns()
            rc = os.waitstatus_to_exitcode(status)
            rss_mib = _maxrss_to_mib(ru.ru_maxrss)
        else:
            t0 = time.perf_counter_ns()
            proc = subprocess.Popen(
                cmd,
                cwd=str(cwd) if cwd else None,
                env=proc_env,
                stdout=out_f,
                stderr=err_f,
            )
            if hasattr(os, "wait4"):
                _, status, ru = os.wait4(proc.pid, 0)
                t1 = time.perf_counter_ns()
                rc = os.waitstatus_to_exitcode(status)
                proc.returncode = rc
                rss_mib = _maxrss_to_mib(ru.ru_maxrss)
            else:
                rc = proc.wait()
                t1 = time.perf_counter_ns()
                rss_mib = 0.0

        out_f.seek(0)
        err_f.seek(0)
        stdout = out_f.read().decode("utf-8", errors="replace")
        stderr = err_f.read().decode("utf-8", errors="replace")

    return ExecResult(
        returncode=rc,
        wall_ms=(t1 - t0) / 1_000_000.0,
        peak_rss_mib=rss_mib,
        stdout=stdout,
        stderr=stderr,
    )


# ---------------------------------------------------------------------------
# Lazy Driver Auto-Builder (Persistent ~/.cache/mimir-bench/)
# ---------------------------------------------------------------------------


@dataclass
class DriverStatus:
    available: bool
    path: str = ""
    reason: str = ""
    extra: str = ""


def _newest_mtime(paths: list[Path], suffixes: tuple[str, ...]) -> float:
    newest = 0.0
    for root in paths:
        if not root.exists():
            continue
        if root.is_file():
            newest = max(newest, root.stat().st_mtime)
            continue
        for p in root.rglob("*"):
            if p.is_file() and (not suffixes or p.suffix in suffixes or p.name in suffixes):
                try:
                    newest = max(newest, p.stat().st_mtime)
                except OSError:
                    pass
    return newest


def _file_sha256(path: Path) -> str:
    if not path.is_file():
        return ""
    return hashlib.sha256(path.read_bytes()).hexdigest()


def resolve_ts_lib_dir(repo_root: Path, cache_dir: Path, explicit: str = "") -> Optional[Path]:
    """Locate official TypeScript .d.ts lib directory."""
    candidates: list[Path] = []
    if explicit:
        candidates.append(Path(explicit).expanduser())
    env_lib = os.environ.get("MIMIR_TS_LIB_DIR", "").strip()
    if env_lib:
        candidates.append(Path(env_lib).expanduser())
    candidates.extend(
        [
            repo_root / "references" / "typescript" / "src" / "lib",
            repo_root / "node_modules" / "typescript" / "lib",
            cache_dir / "node" / "node_modules" / "typescript" / "lib",
            repo_root / "references" / "typescript-go" / "internal" / "bundled" / "libs",
        ]
    )
    for c in candidates:
        if c.is_dir() and ((c / "es5.d.ts").is_file() or (c / "lib.es5.d.ts").is_file()):
            return c
    return None


def _hash_source_tree(roots: list[Path], suffixes: tuple[str, ...]) -> str:
    """Compute deterministic SHA-256 over all matching source files so doc/baseline edits skip rebuilds."""
    h = hashlib.sha256()
    paths: list[Path] = []
    for root in roots:
        if not root.exists():
            continue
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames.sort()
            for fname in sorted(filenames):
                if any(fname.endswith(suf) for suf in suffixes) and not fname.endswith("_test.odin"):
                    paths.append(Path(dirpath) / fname)
    for p in paths:
        h.update(str(p.name).encode("utf-8"))
        h.update(b"\x00")
        h.update(p.read_bytes())
        h.update(b"\x00")
    return h.hexdigest()[:24]


class DriverManager:
    """Lazily builds and caches all benchmark drivers into ~/.cache/mimir-bench/."""

    def __init__(
        self,
        *,
        repo_root: Path,
        cache_dir: Path,
        no_build: bool = False,
        ts_lib_dir: str = "",
        git_sha: str = "",
        git_dirty: bool = False,
    ) -> None:
        self.repo_root = repo_root
        self.cache_dir = cache_dir
        self.no_build = no_build
        self.ts_lib_dir_explicit = ts_lib_dir
        self.git_sha = git_sha
        self.git_dirty = git_dirty
        self._cache: dict[str, DriverStatus] = {}

    def _build_env(self) -> dict[str, str]:
        env = os.environ.copy()
        extra_paths = [str(d) for d in EXTRA_TOOL_DIRS if d.is_dir()]
        if extra_paths:
            env["PATH"] = os.pathsep.join(extra_paths + [env.get("PATH", "")])
        return env

    def ensure_mimir(self) -> DriverStatus:
        if "mimir" in self._cache:
            return self._cache["mimir"]

        driver_src = self.repo_root / "bench" / "suite" / "mimir_driver"
        if not driver_src.is_dir() or not any(driver_src.glob("*.odin")):
            st = DriverStatus(False, reason=f"mimir_driver source not found at {driver_src}")
            self._cache["mimir"] = st
            return st

        odin = find_tool("odin", "ODIN")
        if not odin:
            st = DriverStatus(False, reason="odin compiler not found in PATH or ~/.local/bin/odin")
            self._cache["mimir"] = st
            return st

        bin_dir = self.cache_dir / "bin"
        bin_dir.mkdir(parents=True, exist_ok=True)
        out_bin = bin_dir / "mimir-bench-driver"
        stamp_path = bin_dir / "mimir-bench-driver.stamp"

        src_hash = _hash_source_tree([self.repo_root / "packages", driver_src], (".odin",))
        stamp_value = f"odin:{src_hash}"
        cached_stamp = stamp_path.read_text(encoding="utf-8").strip() if stamp_path.is_file() else ""

        need_build = not out_bin.is_file() or (not self.no_build and cached_stamp != stamp_value)
        if need_build:
            _log(f"[build] mimir-bench-driver (-o:speed) -> {out_bin}")
            cmd = [
                odin,
                "build",
                str(driver_src),
                f"-collection:mimir={self.repo_root / 'packages' / 'core'}",
                f"-collection:mimir_css={self.repo_root / 'packages' / 'css'}",
                f"-collection:mimir_check={self.repo_root / 'packages' / 'check'}",
                f"-collection:mimir_fmt={self.repo_root / 'packages' / 'fmt'}",
                f"-collection:mimir_lint={self.repo_root / 'packages' / 'lint'}",
                "-o:speed",
                f"-out:{out_bin}",
            ]
            res = subprocess.run(
                cmd,
                cwd=str(self.repo_root),
                env=self._build_env(),
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                check=False,
            )
            if res.returncode != 0:
                tail = "\n".join(res.stdout.strip().splitlines()[-12:])
                st = DriverStatus(False, reason=f"odin build failed (rc={res.returncode}): {tail}")
                self._cache["mimir"] = st
                return st
            stamp_path.write_text(stamp_value + "\n", encoding="utf-8")

        st = DriverStatus(True, path=str(out_bin))
        self._cache["mimir"] = st
        return st

    def ensure_rust(self) -> DriverStatus:
        if "rust" in self._cache:
            return self._cache["rust"]

        crate_dir = self.repo_root / "bench" / "suite" / "competitors" / "rust"
        manifest = crate_dir / "Cargo.toml"
        if not manifest.is_file():
            st = DriverStatus(False, reason=f"skipped (rust competitor crate not present at {manifest})")
            self._cache["rust"] = st
            return st

        cargo = find_tool("cargo")
        if not cargo:
            st = DriverStatus(False, reason="skipped (cargo not installed)")
            self._cache["rust"] = st
            return st

        target_dir = self.cache_dir / "cargo-target"
        out_bin = target_dir / "release" / "rust-competitor-driver"
        src_mtime = _newest_mtime([crate_dir], (".rs", "Cargo.toml", "Cargo.lock"))
        need_build = not out_bin.is_file() or (not self.no_build and out_bin.stat().st_mtime < src_mtime)

        if need_build:
            _log(f"[build] rust-competitor-driver (--release) -> {out_bin}")
            env = self._build_env()
            env["CARGO_TARGET_DIR"] = str(target_dir)
            ram_gib = detect_ram_gib()
            if ram_gib > 0.0 and ram_gib <= 12.0 and "CARGO_BUILD_JOBS" not in env:
                env["CARGO_BUILD_JOBS"] = "1"
            res = subprocess.run(
                [cargo, "build", "--release", "--manifest-path", str(manifest)],
                cwd=str(self.repo_root),
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                check=False,
            )
            if res.returncode != 0:
                tail = "\n".join(res.stdout.strip().splitlines()[-12:])
                st = DriverStatus(False, reason=f"cargo build failed (rc={res.returncode}): {tail}")
                self._cache["rust"] = st
                return st

        st = DriverStatus(True, path=str(out_bin))
        self._cache["rust"] = st
        return st

    def ensure_astro_rs(self) -> DriverStatus:
        if "astro_rs" in self._cache:
            return self._cache["astro_rs"]

        ref_dir = self.repo_root / "references" / "astro-compiler-rs"
        if not ref_dir.is_dir():
            st = DriverStatus(False, reason="skipped (run make refs REFS=astro)")
            self._cache["astro_rs"] = st
            return st

        crate_dir = self.repo_root / "bench" / "suite" / "competitors" / "astro_rs"
        manifest_in = crate_dir / "Cargo.toml.in"
        manifest = crate_dir / "Cargo.toml"
        work_manifest = manifest
        if not manifest.is_file():
            if not manifest_in.is_file():
                st = DriverStatus(False, reason=f"skipped (astro_rs driver crate not present at {manifest_in})")
                self._cache["astro_rs"] = st
                return st
            work_dir = self.cache_dir / "astro-rs-work"
            work_dir.mkdir(parents=True, exist_ok=True)
            work_manifest = work_dir / "Cargo.toml"
            rendered = manifest_in.read_text(encoding="utf-8").replace("ASTRO_RS_ROOT", str(ref_dir.resolve()))
            if not work_manifest.is_file() or work_manifest.read_text(encoding="utf-8") != rendered:
                work_manifest.write_text(rendered, encoding="utf-8")
            src_link = work_dir / "src"
            src_target = (crate_dir / "src").resolve()
            if src_link.is_symlink():
                if src_link.resolve() != src_target:
                    src_link.unlink()
                    src_link.symlink_to(src_target)
            elif not src_link.exists():
                src_link.symlink_to(src_target)

        cargo = find_tool("cargo")
        if not cargo:
            st = DriverStatus(False, reason="skipped (cargo not installed)")
            self._cache["astro_rs"] = st
            return st

        target_dir = self.cache_dir / "astro-rs-target"
        out_bin = target_dir / "release" / "astro-rs-driver"
        src_mtime = _newest_mtime([crate_dir], (".rs", "Cargo.toml", "Cargo.toml.in", "Cargo.lock"))
        need_build = not out_bin.is_file() or (not self.no_build and out_bin.stat().st_mtime < src_mtime)

        if need_build:
            _log(f"[build] astro-rs-driver (--release) -> {out_bin}")
            env = self._build_env()
            env["CARGO_TARGET_DIR"] = str(target_dir)
            ram_gib = detect_ram_gib()
            if ram_gib > 0.0 and ram_gib <= 12.0 and "CARGO_BUILD_JOBS" not in env:
                env["CARGO_BUILD_JOBS"] = "1"
            res = subprocess.run(
                [cargo, "build", "--release", "--manifest-path", str(work_manifest)],
                cwd=str(self.repo_root),
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                check=False,
            )
            if res.returncode != 0:
                tail = "\n".join(res.stdout.strip().splitlines()[-12:])
                st = DriverStatus(False, reason=f"astro-rs cargo build failed (rc={res.returncode}): {tail}")
                self._cache["astro_rs"] = st
                return st

        st = DriverStatus(True, path=str(out_bin))
        self._cache["astro_rs"] = st
        return st

    def ensure_tsgo(self) -> DriverStatus:
        if "tsgo" in self._cache:
            return self._cache["tsgo"]

        override = find_tool("tsgo", "TSGO")
        if override:
            st = DriverStatus(True, path=override)
            self._cache["tsgo"] = st
            return st

        bin_dir = self.cache_dir / "bin"
        bin_dir.mkdir(parents=True, exist_ok=True)
        cached_bin = bin_dir / "tsgo"
        tsgo_src = self.repo_root / "references" / "typescript-go"

        if cached_bin.is_file() and os.access(cached_bin, os.X_OK):
            st = DriverStatus(True, path=str(cached_bin))
            self._cache["tsgo"] = st
            return st

        if not (tsgo_src / "cmd" / "tsgo").is_dir():
            st = DriverStatus(False, reason="skipped (run make refs REFS=check)")
            self._cache["tsgo"] = st
            return st

        go = find_tool("go")
        if not go:
            st = DriverStatus(False, reason="skipped (go toolchain not installed)")
            self._cache["tsgo"] = st
            return st

        _log(f"[build] tsgo -> {cached_bin}")
        res = subprocess.run(
            [go, "build", "-o", str(cached_bin), "./cmd/tsgo"],
            cwd=str(tsgo_src),
            env=self._build_env(),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            tail = "\n".join(res.stdout.strip().splitlines()[-12:])
            st = DriverStatus(False, reason=f"tsgo go build failed (rc={res.returncode}): {tail}")
            self._cache["tsgo"] = st
            return st

        st = DriverStatus(True, path=str(cached_bin))
        self._cache["tsgo"] = st
        return st

    def ensure_node(self) -> DriverStatus:
        if "node" in self._cache:
            return self._cache["node"]

        node_dir = self.repo_root / "bench" / "suite" / "competitors" / "node"
        run_mjs = node_dir / "run.mjs"
        pkg_json = node_dir / "package.json"
        if not run_mjs.is_file() or not pkg_json.is_file():
            st = DriverStatus(False, reason=f"skipped (node competitor driver not present at {node_dir})")
            self._cache["node"] = st
            return st

        node_bin = find_tool("node")
        npm_bin = find_tool("npm")
        if not node_bin or not npm_bin:
            st = DriverStatus(False, reason="skipped (node/npm not installed)")
            self._cache["node"] = st
            return st

        cache_node = self.cache_dir / "node"
        cache_node.mkdir(parents=True, exist_ok=True)
        node_modules = cache_node / "node_modules"
        stamp_path = cache_node / ".deps.sha256"

        lock_src = node_dir / "package-lock.json"
        desired_sha = _file_sha256(pkg_json) + ":" + _file_sha256(lock_src)
        cached_sha = stamp_path.read_text(encoding="utf-8").strip() if stamp_path.is_file() else ""

        if not node_modules.is_dir() or (not self.no_build and cached_sha != desired_sha):
            shutil.copy2(pkg_json, cache_node / "package.json")
            has_lock = lock_src.is_file()
            if has_lock:
                shutil.copy2(lock_src, cache_node / "package-lock.json")
            npm_cmd = [npm_bin, "ci", "--no-audit", "--no-fund"] if has_lock else [npm_bin, "install", "--no-audit", "--no-fund"]
            _log(f"[build] node deps ({'npm ci' if has_lock else 'npm install'}) -> {cache_node}")
            res = subprocess.run(
                npm_cmd,
                cwd=str(cache_node),
                env=self._build_env(),
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                check=False,
            )
            if res.returncode != 0:
                tail = "\n".join(res.stdout.strip().splitlines()[-12:])
                st = DriverStatus(False, reason=f"npm install failed (rc={res.returncode}): {tail}")
                self._cache["node"] = st
                return st
            stamp_path.write_text(desired_sha + "\n", encoding="utf-8")

        st = DriverStatus(True, path=node_bin, extra=str(node_modules))
        self._cache["node"] = st
        return st

    def ensure_for_suite(self, suite: SuiteSpec) -> DriverStatus:
        if suite.driver == "rust":
            return self.ensure_rust()
        if suite.driver == "astro_rs":
            return self.ensure_astro_rs()
        if suite.driver == "tsgo":
            return self.ensure_tsgo()
        if suite.driver in ("node", "node_cold_cli"):
            return self.ensure_node()
        return DriverStatus(False, reason=f"unknown driver '{suite.driver}'")


# ---------------------------------------------------------------------------
# Case Execution (Interleaved A/B for In-Process and Cold-CLI)
# ---------------------------------------------------------------------------


def _build_mimir_cmd(
    mimir_bin: str,
    suite: SuiteSpec,
    case: CaseSpec,
    fixture_path: Path,
    rounds: int,
    *,
    physical_cores: int,
    ts_lib_dir: Optional[Path],
) -> list[str]:
    cmd = [mimir_bin, suite.name, case.name, str(fixture_path), str(rounds)]
    if case.extra_kind == "physical_cores":
        cmd.append(str(physical_cores))
    elif case.extra_kind == "ts_lib_dir" and ts_lib_dir is not None:
        cmd.append(str(ts_lib_dir))
    return cmd


def _build_competitor_cmd(
    driver_status: DriverStatus,
    repo_root: Path,
    suite: SuiteSpec,
    case: CaseSpec,
    competitor: str,
    fixture_path: Path,
    rounds: int,
    *,
    physical_cores: int,
) -> list[str]:
    if suite.driver == "rust":
        cmd = [driver_status.path, suite.name, case.name, str(fixture_path), str(rounds)]
        if case.pass_competitor_arg:
            cmd.append(competitor)
        elif case.extra_kind == "physical_cores":
            cmd.append(str(physical_cores))
        return cmd
    if suite.driver == "astro_rs":
        return [driver_status.path, case.name, str(fixture_path), str(rounds)]
    if suite.driver == "tsgo":
        return [driver_status.path, "--project", str(fixture_path), "--noEmit"]
    if suite.driver in ("node", "node_cold_cli"):
        run_mjs = repo_root / "bench" / "suite" / "competitors" / "node" / "run.mjs"
        return [driver_status.path, str(run_mjs), suite.name, case.name, str(fixture_path), str(rounds), driver_status.extra]
    raise ValueError(f"Unsupported driver '{suite.driver}'")


def _invoke_inproc_sample(
    cmd: list[str],
    *,
    tool: str,
    competitor: str,
) -> tuple[Optional[DriverSample], str]:
    exec_res = run_measured(cmd)
    if exec_res.returncode != 0:
        err_preview = (exec_res.stderr.strip() or exec_res.stdout.strip())[:300]
        return None, f"exit code {exec_res.returncode}: {err_preview}"
    try:
        sample = parse_driver_json_line(exec_res.stdout)
    except ValueError as exc:
        return None, str(exc)
    # Prefer self-reported /proc/self/status VmHWM when positive; Linux wait4 ru_maxrss
    # inherits the parent Python process's HWM across fork()/posix_spawn().
    if sample.peak_rss_mib <= 0.0 and exec_res.peak_rss_mib > 0.0:
        sample.peak_rss_mib = round(exec_res.peak_rss_mib, 3)
    return sample, ""


def _invoke_cold_cli_sample(
    cmd: list[str],
    *,
    tool: str,
    competitor: str,
    suite_name: str,
    case_name: str,
    fixture_bytes: int,
    parse_json_stdout: bool,
) -> tuple[Optional[DriverSample], str]:
    exec_res = run_measured(cmd)
    diags = 0
    arena_mib = 0.0
    sink = 0
    reported_bytes = fixture_bytes
    reported_rss = 0.0

    if parse_json_stdout:
        parsed: Optional[DriverSample] = None
        try:
            parsed = parse_driver_json_line(exec_res.stdout)
        except ValueError:
            parsed = None
        if parsed is not None:
            diags = parsed.diags
            arena_mib = parsed.arena_mib
            sink = parsed.sink
            if parsed.bytes > 0:
                reported_bytes = parsed.bytes
            reported_rss = parsed.peak_rss_mib
        elif exec_res.returncode != 0:
            err_preview = (exec_res.stderr.strip() or exec_res.stdout.strip())[:300]
            return None, f"exit code {exec_res.returncode}: {err_preview}"
    else:
        # Direct CLI binary (e.g., tsgo): count TypeScript error lines if any.
        combined = (exec_res.stdout + "\n" + exec_res.stderr).strip()
        ts_errs = len(re.findall(r"\berror TS\d+:", combined))
        if ts_errs > 0:
            diags = ts_errs
        elif exec_res.returncode != 0:
            return None, f"exit code {exec_res.returncode}: {combined[:300]}"

    # Prefer self-reported VmHWM when available (avoids Linux parent-fork ru_maxrss floor).
    peak_rss = reported_rss if reported_rss > 0.0 else exec_res.peak_rss_mib
    mb_s = (reported_bytes / 1_000_000.0) / (exec_res.wall_ms / 1000.0) if exec_res.wall_ms > 0 and reported_bytes > 0 else 0.0
    sample = DriverSample(
        tool=tool,
        competitor=competitor,
        suite=suite_name,
        case=case_name,
        bytes=reported_bytes,
        rounds=1,
        median_ms=round(exec_res.wall_ms, 4),
        min_ms=round(exec_res.wall_ms, 4),
        max_ms=round(exec_res.wall_ms, 4),
        mb_s=round(mb_s, 3),
        peak_rss_mib=round(peak_rss, 3),
        arena_mib=round(arena_mib, 3),
        diags=diags,
        sink=sink,
    )
    return sample, ""


def run_case(
    *,
    suite: SuiteSpec,
    case: CaseSpec,
    fixtures: MaterializedFixtures,
    mimir_status: DriverStatus,
    comp_status: DriverStatus,
    repo_root: Path,
    physical_cores: int,
    ts_lib_dir: Optional[Path],
    rounds_override: Optional[int],
    trials_override: Optional[int],
) -> list[ComparisonRow]:
    """Run one case with interleaved A/B trials and return ComparisonRow(s)."""
    fixture_path = fixtures.path_for(case.fixture)
    fixture_bytes = fixtures.bytes_for(case.fixture)
    rounds = 1 if suite.mode == "cold_cli" else (rounds_override or case.rounds)
    trials = trials_override or suite.trials

    mimir_blocked_reason = ""
    if not mimir_status.available:
        mimir_blocked_reason = mimir_status.reason
    elif case.extra_kind == "ts_lib_dir" and ts_lib_dir is None and suite.name == "check":
        mimir_blocked_reason = "skipped (TypeScript .d.ts libs not found; run make refs REFS=check or set MIMIR_TS_LIB_DIR)"

    mimir_cmd: Optional[list[str]] = None
    if not mimir_blocked_reason:
        mimir_cmd = _build_mimir_cmd(
            mimir_status.path,
            suite,
            case,
            fixture_path,
            rounds,
            physical_cores=physical_cores,
            ts_lib_dir=ts_lib_dir,
        )

    comp_cmds: dict[str, list[str]] = {}
    if comp_status.available:
        for comp in case.competitors:
            comp_cmds[comp] = _build_competitor_cmd(
                comp_status,
                repo_root,
                suite,
                case,
                comp,
                fixture_path,
                rounds,
                physical_cores=physical_cores,
            )

    # Cold-CLI warmup (1 unmeasured run per available tool to warm page cache)
    if suite.mode == "cold_cli" and suite.warmup > 0:
        for _ in range(suite.warmup):
            if mimir_cmd is not None:
                run_measured(mimir_cmd)
            for comp in case.competitors:
                if comp in comp_cmds:
                    run_measured(comp_cmds[comp])

    mimir_samples: list[DriverSample] = []
    mimir_err = ""
    comp_samples: dict[str, list[DriverSample]] = {c: [] for c in case.competitors}
    comp_errs: dict[str, str] = {}

    for trial_idx in range(trials):
        # Alternate execution order on odd trials for A/B fairness.
        order = ["mimir", *case.competitors] if (trial_idx % 2 == 0) else [*case.competitors, "mimir"]
        for actor in order:
            if actor == "mimir":
                if mimir_cmd is None or mimir_err:
                    continue
                if suite.mode == "cold_cli":
                    sample, err = _invoke_cold_cli_sample(
                        mimir_cmd,
                        tool="mimir",
                        competitor="mimir",
                        suite_name=suite.name,
                        case_name=case.name,
                        fixture_bytes=fixture_bytes,
                        parse_json_stdout=True,
                    )
                else:
                    sample, err = _invoke_inproc_sample(mimir_cmd, tool="mimir", competitor="mimir")
                if err:
                    mimir_err = err
                elif sample is not None:
                    mimir_samples.append(sample)
            else:
                if actor not in comp_cmds or actor in comp_errs:
                    continue
                if suite.mode == "cold_cli":
                    sample, err = _invoke_cold_cli_sample(
                        comp_cmds[actor],
                        tool=suite.driver,
                        competitor=actor,
                        suite_name=suite.name,
                        case_name=case.name,
                        fixture_bytes=fixture_bytes,
                        parse_json_stdout=(suite.driver != "tsgo"),
                    )
                else:
                    sample, err = _invoke_inproc_sample(comp_cmds[actor], tool=suite.driver, competitor=actor)
                if err:
                    comp_errs[actor] = err
                elif sample is not None:
                    comp_samples[actor].append(sample)

    if mimir_blocked_reason:
        mimir_summary = (
            TrialSummary.skipped("mimir", "mimir", mimir_blocked_reason)
            if mimir_blocked_reason.startswith("skipped")
            else TrialSummary.error("mimir", "mimir", mimir_blocked_reason)
        )
    elif mimir_err:
        mimir_summary = TrialSummary.error("mimir", "mimir", mimir_err)
    elif mimir_samples:
        mimir_summary = TrialSummary.from_samples(mimir_samples)
    else:
        mimir_summary = TrialSummary.error("mimir", "mimir", "no samples recorded")

    rows: list[ComparisonRow] = []
    for comp in case.competitors:
        if not comp_status.available:
            other_summary = (
                TrialSummary.skipped(suite.driver, comp, comp_status.reason)
                if comp_status.reason.startswith("skipped")
                else TrialSummary.error(suite.driver, comp, comp_status.reason)
            )
        elif comp in comp_errs:
            other_summary = TrialSummary.error(suite.driver, comp, comp_errs[comp])
        elif comp_samples[comp]:
            other_summary = TrialSummary.from_samples(comp_samples[comp])
        else:
            other_summary = TrialSummary.error(suite.driver, comp, "no samples recorded")

        rows.append(
            ComparisonRow.build(
                suite=suite.name,
                case=case.name,
                competitor=comp,
                mode=suite.mode,
                byte_size=fixture_bytes,
                mimir=mimir_summary,
                other=other_summary,
                fairness_note=suite.fairness_note,
                expected_diags=suite.expected_diags,
                verify_sink=suite.verify_sink,
            )
        )
    return rows


# ---------------------------------------------------------------------------
# Local Run & Bidirectional SSH Peer Execution
# ---------------------------------------------------------------------------


def run_local_host(
    *,
    host_id: str,
    repo_root: Path,
    cache_dir: Path,
    suites: list[SuiteSpec],
    case_filter: Optional[str],
    rounds_override: Optional[int],
    trials_override: Optional[int],
    no_build: bool,
    ts_lib_dir_explicit: str,
    git_sha_override: str = "",
    git_dirty_override: Optional[bool] = None,
) -> HostRunReport:
    host_info = collect_host_info(
        host_id, repo_root, sha_override=git_sha_override, dirty_override=git_dirty_override
    )
    _log(
        f"[{host_id}] host={host_info.os}/{host_info.arch} "
        f"cores={host_info.physical_cores}P/{host_info.logical_cores}L "
        f"ram={host_info.ram_gib:.1f}GiB git={host_info.git_sha}{'*' if host_info.git_dirty else ''}"
    )

    fixtures = ensure_fixtures(cache_dir=cache_dir, suites=suites)
    _log(
        f"[{host_id}] fixtures ready ({len(fixtures.reused)} cached, {len(fixtures.regenerated)} generated, "
        f"manifest={fixtures.manifest_sha256[:12]})"
    )

    drivers = DriverManager(
        repo_root=repo_root,
        cache_dir=cache_dir,
        no_build=no_build,
        ts_lib_dir=ts_lib_dir_explicit,
        git_sha=host_info.git_sha,
        git_dirty=host_info.git_dirty,
    )
    mimir_status = drivers.ensure_mimir()
    if not mimir_status.available:
        _log(f"[{host_id}] mimir driver unavailable: {mimir_status.reason}")

    # Ensure node deps before resolving ts_lib_dir if node suites are requested so typescript/lib is discoverable.
    if any(s.driver in ("node", "node_cold_cli") for s in suites):
        drivers.ensure_node()
    ts_lib_dir = resolve_ts_lib_dir(repo_root, cache_dir, ts_lib_dir_explicit)

    results: list[ComparisonRow] = []
    for suite in suites:
        cases = filter_cases(suite, case_filter)
        if not cases:
            continue
        comp_status = drivers.ensure_for_suite(suite)
        if not comp_status.available:
            _log(f"[{host_id}] [{suite.name}] competitor unavailable: {comp_status.reason}")
        for case in cases:
            _log(f"[{host_id}] [{suite.name}] running {case.name} ...")
            case_rows = run_case(
                suite=suite,
                case=case,
                fixtures=fixtures,
                mimir_status=mimir_status,
                comp_status=comp_status,
                repo_root=repo_root,
                physical_cores=host_info.physical_cores,
                ts_lib_dir=ts_lib_dir,
                rounds_override=rounds_override,
                trials_override=trials_override,
            )
            results.extend(case_rows)

    return HostRunReport(
        host_id=host_id,
        status="ok",
        timestamp_utc=_utc_now_iso(),
        host=host_info,
        fixture_manifest_sha=fixtures.manifest_sha256,
        suites_requested=[s.name for s in suites],
        results=results,
    )


def probe_ssh_peer(ssh_alias: str, timeout_s: int = 2) -> bool:
    rc, _ = _run_quick_cmd(
        ["ssh", "-o", "BatchMode=yes", "-o", f"ConnectTimeout={timeout_s}", ssh_alias, "true"],
        timeout=float(timeout_s + 3),
    )
    return rc == 0


def _remote_git_head(peer: PeerConfig) -> str:
    rc, out = _run_quick_cmd(
        [
            "ssh",
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=5",
            peer.ssh,
            f"git -C {shlex.quote(peer.repo)} rev-parse HEAD 2>/dev/null || true",
        ],
        timeout=10.0,
    )
    if rc != 0:
        return ""
    for line in reversed(out.splitlines()):
        token = line.strip()
        if re.fullmatch(r"[0-9a-fA-F]{40}", token):
            return token
    return ""


def sync_working_tree_to_peer(repo_root: Path, peer: PeerConfig) -> str:
    """Tar working source to ~/.cache/mimir-bench/work on peer (immune to .bashrc banners)."""
    include_paths = [
        p for p in ("packages", "bench/suite", "Makefile", "scripts") if (repo_root / p).exists()
    ]
    tar_cmd = [
        "tar",
        "--exclude=__pycache__",
        "--exclude=*.pyc",
        "--exclude=bench/results",
        "-czf",
        "-",
        *include_paths,
    ]
    remote_work = "$HOME/.cache/mimir-bench/work"
    remote_refs = shlex.quote(f"{peer.repo.rstrip('/')}/references")
    remote_unpack = (
        f"mkdir -p {remote_work} && tar xzf - -C {remote_work} && "
        f"if [ -d {remote_refs} ] && [ ! -e {remote_work}/references ]; then "
        f"ln -s {remote_refs} {remote_work}/references; fi"
    )
    ssh_cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", peer.ssh, remote_unpack]

    _log(f"[peer:{peer.id}] syncing working tree -> {peer.ssh}:~/.cache/mimir-bench/work")
    tar_proc = subprocess.Popen(
        tar_cmd,
        cwd=str(repo_root),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    ssh_proc = subprocess.Popen(
        ssh_cmd,
        stdin=tar_proc.stdout,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    assert tar_proc.stdout is not None
    tar_proc.stdout.close()
    _, ssh_err = ssh_proc.communicate()
    _, tar_err = tar_proc.communicate()
    if tar_proc.returncode != 0 or ssh_proc.returncode != 0:
        raise RuntimeError(
            f"sync to {peer.ssh} failed (tar={tar_proc.returncode}, ssh={ssh_proc.returncode}): "
            f"{(tar_err or b'').decode('utf-8', 'replace')} {(ssh_err or b'').decode('utf-8', 'replace')}"
        )
    return "~/.cache/mimir-bench/work"


def run_remote_peer(
    *,
    peer: PeerConfig,
    repo_root: Path,
    suites: list[SuiteSpec],
    case_filter: Optional[str],
    rounds_override: Optional[int],
    trials_override: Optional[int],
    no_build: bool,
    force_sync: bool,
    auto_sync: bool,
) -> HostRunReport:
    if not probe_ssh_peer(peer.ssh, timeout_s=2):
        _log(f"[peer] {peer.id} unreachable — continuing local-only")
        return HostRunReport(
            host_id=peer.id,
            status="offline",
            reason=f"SSH unreachable ({peer.ssh})",
            timestamp_utc=_utc_now_iso(),
            suites_requested=[s.name for s in suites],
        )

    short_sha, full_sha, local_dirty, _ = detect_git_state(repo_root)
    use_sync = force_sync
    if not use_sync and auto_sync:
        peer_sha = _remote_git_head(peer)
        if local_dirty or (full_sha and peer_sha != full_sha):
            use_sync = True

    remote_dir = peer.repo
    extra_remote_flags: list[str] = []
    if use_sync:
        try:
            sync_working_tree_to_peer(repo_root, peer)
            remote_dir = "$HOME/.cache/mimir-bench/work"
            if short_sha and short_sha != "unknown":
                extra_remote_flags.extend(["--git-sha-override", short_sha])
                if local_dirty:
                    extra_remote_flags.append("--git-dirty-override")
        except RuntimeError as exc:
            return HostRunReport(
                host_id=peer.id,
                status="error",
                reason=str(exc),
                timestamp_utc=_utc_now_iso(),
                suites_requested=[s.name for s in suites],
            )
    else:
        remote_dir = shlex.quote(peer.repo)

    remote_args = [
        "python3",
        "bench/suite/runner.py",
        "run",
        "--hosts",
        "local",
        "--self-id",
        peer.id,
        "--suite",
        ",".join(s.name for s in suites),
        "--emit-framed-json",
    ]
    if case_filter:
        remote_args.extend(["--case", case_filter])
    if rounds_override is not None:
        remote_args.extend(["--rounds", str(rounds_override)])
    if trials_override is not None:
        remote_args.extend(["--trials", str(trials_override)])
    if no_build:
        remote_args.append("--no-build")
    remote_args.extend(extra_remote_flags)

    remote_cmd_str = f"cd {remote_dir} && " + " ".join(shlex.quote(a) for a in remote_args)
    _log(f"[peer:{peer.id}] starting remote benchmark via ssh {peer.ssh}")
    proc = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", peer.ssh, remote_cmd_str],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=False,
    )
    if proc.stderr:
        for line in proc.stderr.splitlines():
            _log(f"  {line}")

    try:
        payload = extract_framed_json(proc.stdout)
        return HostRunReport.from_dict(payload)
    except ValueError as exc:
        err_tail = (proc.stderr.strip() or proc.stdout.strip())[-400:]
        return HostRunReport(
            host_id=peer.id,
            status="error",
            reason=f"failed to parse remote framed JSON (rc={proc.returncode}): {exc} | {err_tail}",
            timestamp_utc=_utc_now_iso(),
            suites_requested=[s.name for s in suites],
        )


# ---------------------------------------------------------------------------
# Markdown Report Rendering & Baseline Storage
# ---------------------------------------------------------------------------


def _fmt_ms(val: float) -> str:
    if val <= 0.0:
        return "-"
    return f"{val:.2f}" if val >= 10.0 else f"{val:.3f}"


def _fmt_mbs(val: float) -> str:
    return f"{val:.1f}" if val > 0.0 else "-"


def _fmt_rss(val: float) -> str:
    return f"{val:.1f} MiB" if val > 0.0 else "-"


def _fmt_speedup(val: Optional[float]) -> str:
    if val is None:
        return "-"
    return f"**{val:.2f}x**"


def _fmt_ratio(val: Optional[float]) -> str:
    if val is None:
        return "-"
    return f"{val:.2f}x"


def _fmt_summary_cell(summary: TrialSummary) -> tuple[str, str, str]:
    if summary.status == "ok":
        return _fmt_ms(summary.median_ms), _fmt_mbs(summary.mb_s), _fmt_rss(summary.peak_rss_mib)
    if summary.status == "skipped":
        return "skipped", "-", "-"
    return "error", "-", "-"


def render_markdown_report(
    report: CombinedReport,
    diffs: Optional[list[BaselineDiffReport]] = None,
) -> str:
    """Render a compact, high-signal Markdown report."""
    lines: list[str] = []
    dirty_suffix = " (dirty)" if report.git_dirty else ""
    lines.append("# Mimir Unified Benchmark Report")
    lines.append("")
    lines.append(
        f"- **Timestamp (UTC):** `{report.timestamp_utc}` | **Git:** `{report.git_sha}{dirty_suffix}` | "
        f"**Suites:** `{', '.join(report.suites_requested)}`"
    )
    lines.append("")

    # Host matrix
    lines.append("## Hosts")
    lines.append("")
    lines.append("| Host ID | Status | Platform | CPU | Cores | RAM | Toolchains |")
    lines.append("| --- | --- | --- | --- | --- | ---: | --- |")
    for h in report.hosts:
        if h.status != "ok" or h.host is None:
            lines.append(f"| `{h.host_id}` | `{h.status}` | - | - | - | - | {h.reason} |")
            continue
        hi = h.host
        tc = ", ".join(f"{k}:{v.split()[0]}" for k, v in hi.toolchains.items() if v != "missing")
        lines.append(
            f"| `{hi.host_id}` | `ok` | `{hi.os}/{hi.arch}` | {hi.cpu_model} | "
            f"{hi.physical_cores}P/{hi.logical_cores}L | {hi.ram_gib:.1f} GiB | `{tc}` |"
        )
    lines.append("")

    # Per-host detailed tables grouped by suite
    for h in report.hosts:
        if h.status != "ok":
            continue
        lines.append(f"## Host: `{h.host_id}`")
        lines.append("")
        by_suite: dict[str, list[ComparisonRow]] = {}
        for row in h.results:
            by_suite.setdefault(row.suite, []).append(row)

        for suite_name, rows in by_suite.items():
            lines.append(f"### Suite: `{suite_name}`")
            lines.append("")
            lines.append(
                "| Case | Competitor | Mimir ms | Mimir MB/s | Mimir RSS | "
                "Comp ms | Comp MB/s | Comp RSS | Speedup | RSS Ratio | Diags |"
            )
            lines.append("| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |")
            notes: list[str] = []
            warnings: list[str] = []
            for r in rows:
                m_ms, m_mbs, m_rss = _fmt_summary_cell(r.mimir)
                o_ms, o_mbs, o_rss = _fmt_summary_cell(r.other)
                diag_cell = (
                    f"{r.mimir.diags}/{r.other.diags}"
                    if r.mimir.status == "ok" and r.other.status == "ok"
                    else f"{r.mimir.diags if r.mimir.status == 'ok' else r.mimir.status}/"
                    f"{r.other.diags if r.other.status == 'ok' else r.other.status}"
                )
                lines.append(
                    f"| `{r.case}` | `{r.competitor}` | {m_ms} | {m_mbs} | {m_rss} | "
                    f"{o_ms} | {o_mbs} | {o_rss} | {_fmt_speedup(r.speedup)} | {_fmt_ratio(r.rss_ratio)} | `{diag_cell}` |"
                )
                if r.fairness_note and r.fairness_note not in notes:
                    notes.append(r.fairness_note)
                for w in r.fairness_warnings:
                    warnings.append(f"`{r.case}` ({r.competitor}): {w}")
                if r.other.status != "ok" and r.other.reason:
                    reason_line = f"`{r.competitor}`: {r.other.reason}"
                    if reason_line not in warnings:
                        warnings.append(reason_line)
                if r.mimir.status != "ok" and r.mimir.reason:
                    reason_line = f"`mimir`: {r.mimir.reason}"
                    if reason_line not in warnings:
                        warnings.append(reason_line)

            lines.append("")
            for n in notes:
                lines.append(f"> Fairness: {n}")
            for w in warnings:
                lines.append(f"> Note: {w}")
            if notes or warnings:
                lines.append("")

    # Cross-machine side-by-side summary when >= 2 hosts succeeded
    ok_hosts = [h for h in report.hosts if h.status == "ok"]
    if len(ok_hosts) >= 2:
        lines.append("## Cross-Machine Summary")
        lines.append("")
        hdr = ["Suite", "Case", "Competitor"]
        sep = ["---", "---", "---"]
        for h in ok_hosts:
            hdr.extend([f"{h.host_id} ms", f"{h.host_id} Speedup"])
            sep.extend(["---:", "---:"])
        lines.append("| " + " | ".join(hdr) + " |")
        lines.append("| " + " | ".join(sep) + " |")

        all_keys: list[tuple[str, str, str]] = []
        seen_keys: set[tuple[str, str, str]] = set()
        host_maps: list[dict[tuple[str, str, str], ComparisonRow]] = []
        for h in ok_hosts:
            hmap: dict[tuple[str, str, str], ComparisonRow] = {}
            for r in h.results:
                k = r.key()
                hmap[k] = r
                if k not in seen_keys:
                    seen_keys.add(k)
                    all_keys.append(k)
            host_maps.append(hmap)

        for k in all_keys:
            row_cells = [f"`{k[0]}`", f"`{k[1]}`", f"`{k[2]}`"]
            for hmap in host_maps:
                r = hmap.get(k)
                if r is None or r.mimir.status != "ok":
                    row_cells.extend(["-", "-"])
                else:
                    row_cells.extend([_fmt_ms(r.mimir.median_ms), _fmt_speedup(r.speedup)])
            lines.append("| " + " | ".join(row_cells) + " |")
        lines.append("")

    if diffs:
        lines.append("## Baseline Diff")
        lines.append("")
        for d in diffs:
            lines.extend(_render_diff_section(d))

    return "\n".join(lines).rstrip() + "\n"


def _render_diff_section(diff: BaselineDiffReport) -> list[str]:
    lines: list[str] = [
        f"### Host `{diff.host_id}` (`{diff.baseline_git_sha or 'base'}` -> `{diff.current_git_sha or 'curr'}`)",
        "",
        f"Regressions: **{len(diff.regressions)}** | Improvements: **{len(diff.improvements)}** | "
        f"Gate: speed > -{diff.speed_threshold_pct:.1f}%, RSS < +{diff.rss_threshold_pct:.1f}%",
        "",
        "| Suite | Case | Base ms | Curr ms | Speed Δ | Base RSS | Curr RSS | RSS Δ | Status |",
        "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |",
    ]
    for e in diff.entries:
        spd_s = f"{e.speed_delta_pct:+.1f}%" if e.status != "NEW" else "-"
        rss_s = f"{e.rss_delta_pct:+.1f}%" if e.status != "NEW" and e.base_rss_mib > 0 else "-"
        lines.append(
            f"| `{e.suite}` | `{e.case}` | {_fmt_ms(e.base_ms)} | {_fmt_ms(e.curr_ms)} | {spd_s} | "
            f"{_fmt_rss(e.base_rss_mib)} | {_fmt_rss(e.curr_rss_mib)} | {rss_s} | {e.badge} |"
        )
    lines.append("")
    return lines


def save_report_artifacts(
    report: CombinedReport,
    markdown: str,
    out_dir: Path,
) -> tuple[Path, Path]:
    out_dir.mkdir(parents=True, exist_ok=True)
    ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    latest_json = out_dir / "latest.json"
    latest_md = out_dir / "latest.md"
    ts_json = out_dir / f"run-{ts}.json"
    ts_md = out_dir / f"run-{ts}.md"

    json_text = json.dumps(report.to_dict(), indent=2) + "\n"
    latest_json.write_text(json_text, encoding="utf-8")
    ts_json.write_text(json_text, encoding="utf-8")
    latest_md.write_text(markdown, encoding="utf-8")
    ts_md.write_text(markdown, encoding="utf-8")
    return latest_json, latest_md


def save_host_baseline(host_report: HostRunReport, baselines_dir: Path) -> Path:
    baselines_dir.mkdir(parents=True, exist_ok=True)
    path = baselines_dir / f"{host_report.host_id}.json"
    path.write_text(json.dumps(host_report.to_dict(), indent=2) + "\n", encoding="utf-8")
    return path


def load_host_baseline(host_id: str, baselines_dir: Path) -> Optional[HostRunReport]:
    path = baselines_dir / f"{host_id}.json"
    if not path.is_file():
        return None
    raw = json.loads(path.read_text(encoding="utf-8"))
    return HostRunReport.from_dict(raw)


# ---------------------------------------------------------------------------
# Subcommands: run, list, doctor, diff, init-host, fixtures
# ---------------------------------------------------------------------------


def cmd_list(args: argparse.Namespace) -> int:
    suites = resolve_suites(args.suite)
    if args.as_json:
        out = [
            {
                "name": s.name,
                "driver": s.driver,
                "mode": s.mode,
                "trials": s.trials,
                "warmup": s.warmup,
                "cases": [
                    {
                        "name": c.name,
                        "fixture": c.fixture,
                        "competitors": list(c.competitors),
                        "rounds": c.rounds,
                    }
                    for c in filter_cases(s, args.case)
                ],
                "fairness_note": s.fairness_note,
            }
            for s in suites
        ]
        print(json.dumps(out, indent=2))
        return 0

    total_cases = 0
    total_pairs = 0
    print(f"{'SUITE':<14} {'MODE':<9} {'DRIVER':<14} {'CASES':>5}  COMPETITORS")
    print(f"{'-' * 14} {'-' * 9} {'-' * 14} {'-' * 5}  {'-' * 36}")
    for s in suites:
        cases = filter_cases(s, args.case)
        comps = sorted({comp for c in cases for comp in c.competitors})
        total_cases += len(cases)
        total_pairs += sum(len(c.competitors) for c in cases)
        print(f"{s.name:<14} {s.mode:<9} {s.driver:<14} {len(cases):>5}  {', '.join(comps)}")
        if args.verbose:
            for c in cases:
                print(f"    - {c.name:<30} fixture={c.fixture} vs={','.join(c.competitors)}")
    print(f"\nTotal: {len(suites)} suites, {total_cases} cases, {total_pairs} Mimir-vs-competitor pairs")
    return 0


def cmd_doctor(args: argparse.Namespace) -> int:
    cache_dir = Path(args.cache_dir).expanduser()
    host_cfg = load_host_config(Path(args.host_config).expanduser() if args.host_config else None)
    host_info = collect_host_info(host_cfg.self_id, REPO_ROOT)

    refs_expected = {
        "typescript": ("check", "make refs REFS=check"),
        "typescript-go": ("check", "make refs REFS=check"),
        "astro-compiler-rs": ("astro", "make refs REFS=astro"),
        "oxc": ("core", "make refs REFS=core"),
        "svelte": ("svelte", "make refs REFS=svelte"),
    }
    refs_status: dict[str, dict[str, Any]] = {}
    for name, (suite_hint, fix_cmd) in refs_expected.items():
        p = REPO_ROOT / "references" / name
        refs_status[name] = {
            "present": p.is_dir(),
            "suite": suite_hint,
            "remediation": "" if p.is_dir() else fix_cmd,
        }

    cached_bins = {
        "mimir-bench-driver": (cache_dir / "bin" / "mimir-bench-driver").is_file(),
        "rust-competitor-driver": (cache_dir / "cargo-target" / "release" / "rust-competitor-driver").is_file(),
        "astro-rs-driver": (cache_dir / "astro-rs-target" / "release" / "astro-rs-driver").is_file(),
        "tsgo": bool(find_tool("tsgo", "TSGO") or (cache_dir / "bin" / "tsgo").is_file()),
        "node_modules": (cache_dir / "node" / "node_modules").is_dir(),
    }

    ts_lib = resolve_ts_lib_dir(REPO_ROOT, cache_dir, args.ts_lib_dir or "")

    peer_status: dict[str, Any] = {"configured": host_cfg.peer is not None}
    if host_cfg.peer is not None:
        reachable = probe_ssh_peer(host_cfg.peer.ssh, timeout_s=2)
        peer_status.update(
            {
                "id": host_cfg.peer.id,
                "ssh": host_cfg.peer.ssh,
                "repo": host_cfg.peer.repo,
                "reachable": reachable,
            }
        )

    summary = {
        "host": host_info.to_dict(),
        "host_config_source": host_cfg.source,
        "cache_dir": str(cache_dir),
        "ts_lib_dir": str(ts_lib) if ts_lib else None,
        "references": refs_status,
        "cached_drivers": cached_bins,
        "peer": peer_status,
    }

    if args.as_json:
        print(json.dumps(summary, indent=2))
        return 0

    print("=== Mimir Benchmark Doctor ===")
    print(
        f"Host:       {host_info.host_id} ({host_info.os}/{host_info.arch}, "
        f"{host_info.physical_cores}P/{host_info.logical_cores}L cores, {host_info.ram_gib:.1f} GiB RAM)"
    )
    print(f"CPU:        {host_info.cpu_model}")
    print(f"Git:        {host_info.git_sha}{'*' if host_info.git_dirty else ''} ({host_info.git_branch or 'detached'})")
    print(f"Config:     {host_cfg.source}")
    print(f"Cache:      {cache_dir}")
    print(f"TS libs:    {ts_lib if ts_lib else 'MISSING (run: make refs REFS=check)'}")
    print("\nToolchains:")
    for k, v in host_info.toolchains.items():
        mark = "OK" if v != "missing" else "MISSING"
        print(f"  {k:<10} [{mark:<7}] {v}")
    print("\nReferences:")
    for name, info in refs_status.items():
        mark = "OK" if info["present"] else "MISSING"
        hint = f" -> {info['remediation']}" if info["remediation"] else ""
        print(f"  {name:<20} [{mark:<7}] (suite: {info['suite']}){hint}")
    print("\nCached Drivers:")
    for name, present in cached_bins.items():
        print(f"  {name:<24} [{'CACHED' if present else 'UNBUILT'}]")
    print("\nPeer Host:")
    if host_cfg.peer is None:
        print("  Not configured (local-only). Run: python3 bench/suite/runner.py init-host --self-id ... --peer-id ... --peer-ssh ... --peer-repo ...")
    else:
        reach = "REACHABLE" if peer_status.get("reachable") else "UNREACHABLE"
        print(f"  {host_cfg.peer.id} via ssh '{host_cfg.peer.ssh}' ({host_cfg.peer.repo}) [{reach}]")
    return 0


def cmd_init_host(args: argparse.Namespace) -> int:
    cfg_path = Path(args.config).expanduser()
    written = write_host_config(
        config_path=cfg_path,
        self_id=args.self_id,
        peer_id=args.peer_id,
        peer_ssh=args.peer_ssh,
        peer_repo=args.peer_repo,
    )
    print(f"Wrote host configuration to {written}")
    return 0


def cmd_diff(args: argparse.Namespace) -> int:
    current_path = Path(args.current).expanduser()
    if not current_path.is_file():
        print(f"error: current report not found: {current_path}", file=sys.stderr)
        return 1

    raw_curr = json.loads(current_path.read_text(encoding="utf-8"))
    if "hosts" in raw_curr:
        combined = CombinedReport.from_dict(raw_curr)
        host_reports = [h for h in combined.hosts if h.status == "ok"]
    else:
        host_reports = [HostRunReport.from_dict(raw_curr)]

    if args.host:
        host_reports = [h for h in host_reports if h.host_id == args.host]
        if not host_reports:
            print(f"error: host '{args.host}' not found in {current_path}", file=sys.stderr)
            return 1

    baselines_dir = Path(args.baselines_dir).expanduser()
    diffs: list[BaselineDiffReport] = []
    for hr in host_reports:
        if args.baseline:
            base_path = Path(args.baseline).expanduser()
            if not base_path.is_file():
                print(f"error: baseline file not found: {base_path}", file=sys.stderr)
                return 1
            baseline = HostRunReport.from_dict(json.loads(base_path.read_text(encoding="utf-8")))
        else:
            baseline = load_host_baseline(hr.host_id, baselines_dir)
            if baseline is None:
                print(f"[diff] no saved baseline for host '{hr.host_id}' in {baselines_dir} (run with --update-baseline)")
                continue
        diffs.append(
            compare_against_baseline(
                hr,
                baseline,
                speed_threshold_pct=args.speed_threshold,
                rss_threshold_pct=args.rss_threshold,
            )
        )

    if not diffs:
        return 0

    if args.as_json:
        print(json.dumps([d.to_dict() for d in diffs], indent=2))
    else:
        for d in diffs:
            print("\n".join(_render_diff_section(d)))

    total_regressions = sum(len(d.regressions) for d in diffs)
    if args.fail_on_regression and total_regressions > 0:
        return 2
    return 0


def cmd_fixtures(args: argparse.Namespace) -> int:
    selected = resolve_suites(args.suite)
    mat = ensure_fixtures(cache_dir=Path(args.cache_dir).expanduser(), suites=selected, force=args.force)
    print(f"Fixtures ready at {mat.root} (manifest={mat.manifest_sha256[:12]}, total={len(mat.entries)})")
    return 0


def cmd_run(args: argparse.Namespace) -> int:
    suites = resolve_suites(args.suite)
    cache_dir = Path(args.cache_dir).expanduser()
    out_dir = Path(args.out_dir).expanduser()
    baselines_dir = Path(args.baselines_dir).expanduser()
    host_cfg = load_host_config(Path(args.host_config).expanduser() if args.host_config else None)
    self_id = args.self_id or host_cfg.self_id

    if args.emit_framed_json:
        local_report = run_local_host(
            host_id=self_id,
            repo_root=REPO_ROOT,
            cache_dir=cache_dir,
            suites=suites,
            case_filter=args.case,
            rounds_override=args.rounds,
            trials_override=args.trials,
            no_build=args.no_build,
            ts_lib_dir_explicit=args.ts_lib_dir or "",
            git_sha_override=args.git_sha_override or "",
            git_dirty_override=args.git_dirty_override,
        )
        sys.stdout.write(emit_framed_json(local_report.to_dict()))
        sys.stdout.flush()
        return 0

    run_local = args.hosts in ("local", "both")
    run_peer = args.hosts in ("peer", "both") and host_cfg.peer is not None
    if args.hosts == "peer" and host_cfg.peer is None:
        print("error: --hosts peer requested, but no peer host is configured (run init-host or set MIMIR_BENCH_PEER)", file=sys.stderr)
        return 1

    host_reports: list[HostRunReport] = []
    if run_local and run_peer and host_cfg.peer is not None:
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            fut_local = pool.submit(
                run_local_host,
                host_id=self_id,
                repo_root=REPO_ROOT,
                cache_dir=cache_dir,
                suites=suites,
                case_filter=args.case,
                rounds_override=args.rounds,
                trials_override=args.trials,
                no_build=args.no_build,
                ts_lib_dir_explicit=args.ts_lib_dir or "",
            )
            fut_peer = pool.submit(
                run_remote_peer,
                peer=host_cfg.peer,
                repo_root=REPO_ROOT,
                suites=suites,
                case_filter=args.case,
                rounds_override=args.rounds,
                trials_override=args.trials,
                no_build=args.no_build,
                force_sync=args.sync,
                auto_sync=args.auto_sync,
            )
            host_reports.append(fut_local.result())
            host_reports.append(fut_peer.result())
    elif run_local:
        host_reports.append(
            run_local_host(
                host_id=self_id,
                repo_root=REPO_ROOT,
                cache_dir=cache_dir,
                suites=suites,
                case_filter=args.case,
                rounds_override=args.rounds,
                trials_override=args.trials,
                no_build=args.no_build,
                ts_lib_dir_explicit=args.ts_lib_dir or "",
            )
        )
    elif run_peer and host_cfg.peer is not None:
        host_reports.append(
            run_remote_peer(
                peer=host_cfg.peer,
                repo_root=REPO_ROOT,
                suites=suites,
                case_filter=args.case,
                rounds_override=args.rounds,
                trials_override=args.trials,
                no_build=args.no_build,
                force_sync=args.sync,
                auto_sync=args.auto_sync,
            )
        )

    short_sha, _, git_dirty, _ = detect_git_state(REPO_ROOT)
    combined = CombinedReport(
        timestamp_utc=_utc_now_iso(),
        git_sha=short_sha,
        git_dirty=git_dirty,
        suites_requested=[s.name for s in suites],
        hosts=host_reports,
    )

    diffs: list[BaselineDiffReport] = []
    if args.compare_baseline:
        for hr in host_reports:
            if hr.status != "ok":
                continue
            base = load_host_baseline(hr.host_id, baselines_dir)
            if base is not None:
                diffs.append(
                    compare_against_baseline(
                        hr,
                        base,
                        speed_threshold_pct=args.speed_threshold,
                        rss_threshold_pct=args.rss_threshold,
                    )
                )
            else:
                _log(f"[baseline] no baseline for {hr.host_id} in {baselines_dir}")

    if args.update_baseline:
        for hr in host_reports:
            if hr.status == "ok":
                saved = save_host_baseline(hr, baselines_dir)
                _log(f"[baseline] updated {saved}")

    md = render_markdown_report(combined, diffs=diffs or None)
    latest_json, latest_md = save_report_artifacts(combined, md, out_dir)
    print(md)
    _log(f"[results] saved {latest_json} and {latest_md}")

    if args.fail_on_regression and sum(len(d.regressions) for d in diffs) > 0:
        return 2
    return 0


# ---------------------------------------------------------------------------
# CLI Argument Parser
# ---------------------------------------------------------------------------


def build_parser() -> argparse.ArgumentParser:
    default_cache = os.environ.get("MIMIR_BENCH_CACHE", str(DEFAULT_CACHE_DIR))

    parser = argparse.ArgumentParser(
        prog="runner.py",
        description="Mimir unified, fair, bidirectional cross-machine benchmark runner.",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    # run
    p_run = sub.add_parser("run", help="Run benchmark suites locally and/or on configured SSH peer")
    p_run.add_argument("--suite", "--suites", dest="suite", default="all", help="Comma-separated suite names or 'all'")
    p_run.add_argument("--case", default=None, help="Filter cases by exact name or comma-separated substring")
    p_run.add_argument("--hosts", choices=("local", "peer", "both"), default="both", help="Execution targets (default: both)")
    p_run.add_argument("--self-id", default=None, help="Override local host_id")
    p_run.add_argument("--rounds", type=int, default=None, help="Override in-process rounds per subprocess")
    p_run.add_argument("--trials", type=int, default=None, help="Override outer interleaved A/B trials")
    p_run.add_argument("--sync", action="store_true", help="Force syncing local source tree to peer ~/.cache/mimir-bench/work")
    p_run.add_argument("--auto-sync", dest="auto_sync", action="store_true", default=True, help="Auto-sync when dirty or HEAD differs (default)")
    p_run.add_argument("--no-auto-sync", dest="auto_sync", action="store_false", help="Disable automatic source sync to peer")
    p_run.add_argument("--no-build", action="store_true", help="Reuse cached driver binaries without rebuilding")
    p_run.add_argument("--compare-baseline", action="store_true", help="Compare against saved per-host baseline")
    p_run.add_argument("--update-baseline", action="store_true", help="Write results as the new per-host baseline")
    p_run.add_argument("--fail-on-regression", action="store_true", help="Exit with code 2 on baseline regression")
    p_run.add_argument("--speed-threshold", type=float, default=DEFAULT_SPEED_REGRESSION_PCT, help="Speed regression threshold pct (default: 5.0)")
    p_run.add_argument("--rss-threshold", type=float, default=DEFAULT_RSS_REGRESSION_PCT, help="Peak RSS regression threshold pct (default: 10.0)")
    p_run.add_argument("--emit-framed-json", action="store_true", help="Emit framed JSON for SSH orchestration")
    p_run.add_argument("--git-sha-override", default=None, help=argparse.SUPPRESS)
    p_run.add_argument("--git-dirty-override", action="store_true", default=False, help=argparse.SUPPRESS)
    p_run.add_argument("--out-dir", default=str(DEFAULT_RESULTS_DIR), help="Results output directory")
    p_run.add_argument("--baselines-dir", default=str(DEFAULT_BASELINES_DIR), help="Baselines directory")
    p_run.add_argument("--cache-dir", default=default_cache, help="Persistent cache root")
    p_run.add_argument("--host-config", default=None, help="Path to bench-hosts.json")
    p_run.add_argument("--ts-lib-dir", default=None, help="Path to TypeScript .d.ts libs")
    p_run.set_defaults(func=cmd_run)

    # list
    p_list = sub.add_parser("list", help="List available benchmark suites and cases")
    p_list.add_argument("--suite", "--suites", dest="suite", default="all", help="Suite filter")
    p_list.add_argument("--case", default=None, help="Case filter")
    p_list.add_argument("-v", "--verbose", action="store_true", help="Show individual cases")
    p_list.add_argument("--json", action="store_true", dest="as_json", help="Emit JSON")
    p_list.set_defaults(func=cmd_list)

    # doctor
    p_doc = sub.add_parser("doctor", help="Check toolchains, references, cache, and peer SSH reachability")
    p_doc.add_argument("--cache-dir", default=default_cache, help="Persistent cache root")
    p_doc.add_argument("--host-config", default=None, help="Path to bench-hosts.json")
    p_doc.add_argument("--ts-lib-dir", default=None, help="Path to TypeScript .d.ts libs")
    p_doc.add_argument("--json", action="store_true", dest="as_json", help="Emit JSON")
    p_doc.set_defaults(func=cmd_doctor)

    # diff
    p_diff = sub.add_parser("diff", help="Compare benchmark results against saved per-host baselines")
    p_diff.add_argument("--current", default=str(DEFAULT_RESULTS_DIR / "latest.json"), help="Current report JSON")
    p_diff.add_argument("--baseline", default=None, help="Explicit baseline JSON path")
    p_diff.add_argument("--baselines-dir", default=str(DEFAULT_BASELINES_DIR), help="Baselines directory")
    p_diff.add_argument("--host", default=None, help="Filter to a specific host_id")
    p_diff.add_argument("--speed-threshold", type=float, default=DEFAULT_SPEED_REGRESSION_PCT)
    p_diff.add_argument("--rss-threshold", type=float, default=DEFAULT_RSS_REGRESSION_PCT)
    p_diff.add_argument("--fail-on-regression", action="store_true")
    p_diff.add_argument("--json", action="store_true", dest="as_json")
    p_diff.set_defaults(func=cmd_diff)

    # init-host
    p_init = sub.add_parser("init-host", help="Write ~/.config/mimir/bench-hosts.json for bidirectional runs")
    p_init.add_argument("--self-id", required=True, help="Identifier for this host (e.g. pi5-arm64)")
    p_init.add_argument("--peer-id", required=True, help="Identifier for peer host (e.g. ryzen5-7600-x86_64)")
    p_init.add_argument("--peer-ssh", required=True, help="SSH alias/host for peer (e.g. fedora)")
    p_init.add_argument("--peer-repo", required=True, help="Repo path on peer host")
    p_init.add_argument("--config", default=str(DEFAULT_HOST_CONFIG_PATH), help="Output config path")
    p_init.set_defaults(func=cmd_init_host)

    # fixtures
    p_fix = sub.add_parser("fixtures", help="Materialize and verify deterministic benchmark fixtures")
    p_fix.add_argument("--suite", "--suites", dest="suite", default="all")
    p_fix.add_argument("--cache-dir", default=default_cache)
    p_fix.add_argument("--force", action="store_true")
    p_fix.set_defaults(func=cmd_fixtures)

    return parser


def main(argv: Optional[list[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())
