"""Typed schema, JSON-line parsing, framing, and baseline diff logic for Mimir's benchmark suite.

Python 3 stdlib only. Compact, deterministic, AI-agent-first contracts.
"""

from __future__ import annotations

from dataclasses import asdict, dataclass, field
import json
import statistics
from typing import Any, Optional

SCHEMA_VERSION = "1.0"
JSON_FRAME_BEGIN = "___MIMIR_BENCH_JSON_BEGIN___"
JSON_FRAME_END = "___MIMIR_BENCH_JSON_END___"

DEFAULT_SPEED_REGRESSION_PCT = 5.0
DEFAULT_SPEED_IMPROVED_PCT = 5.0
DEFAULT_RSS_REGRESSION_PCT = 10.0


@dataclass
class DriverSample:
    """Single-line JSON measurement emitted by every benchmark driver subprocess."""

    tool: str
    competitor: str
    suite: str
    case: str
    bytes: int
    rounds: int
    median_ms: float
    min_ms: float
    max_ms: float
    mb_s: float
    peak_rss_mib: float
    arena_mib: float = 0.0
    diags: int = 0
    sink: int = 0

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "DriverSample":
        required = (
            "tool",
            "competitor",
            "suite",
            "case",
            "bytes",
            "rounds",
            "median_ms",
            "min_ms",
            "max_ms",
            "mb_s",
            "peak_rss_mib",
        )
        missing = [k for k in required if k not in data]
        if missing:
            raise ValueError(f"Driver JSON missing required keys: {', '.join(missing)}")
        return cls(
            tool=str(data["tool"]),
            competitor=str(data["competitor"]),
            suite=str(data["suite"]),
            case=str(data["case"]),
            bytes=int(data["bytes"]),
            rounds=int(data["rounds"]),
            median_ms=float(data["median_ms"]),
            min_ms=float(data["min_ms"]),
            max_ms=float(data["max_ms"]),
            mb_s=float(data["mb_s"]),
            peak_rss_mib=float(data["peak_rss_mib"]),
            arena_mib=float(data["arena_mib"]) if data.get("arena_mib") is not None else 0.0,
            diags=int(data["diags"]) if data.get("diags") is not None else 0,
            sink=int(data["sink"]) if data.get("sink") is not None else 0,
        )

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


def parse_driver_json_line(stdout: str) -> DriverSample:
    """Extract and validate the single JSON object line emitted by a benchmark driver."""
    lines = [ln.strip() for ln in stdout.splitlines() if ln.strip()]
    for line in reversed(lines):
        if line.startswith("{") and line.endswith("}"):
            try:
                raw = json.loads(line)
            except json.JSONDecodeError as exc:
                raise ValueError(f"Malformed driver JSON line: {exc}: {line[:200]}") from exc
            if not isinstance(raw, dict):
                raise ValueError(f"Expected JSON object from driver, got {type(raw).__name__}")
            return DriverSample.from_dict(raw)
    preview = stdout.strip()[:240] if stdout else "<empty>"
    raise ValueError(f"No JSON object line found in driver stdout: {preview!r}")


@dataclass
class TrialSummary:
    """Aggregated measurement across interleaved trials for one tool on one case."""

    tool: str
    competitor: str
    status: str  # "ok" | "skipped" | "error"
    reason: str = ""
    bytes: int = 0
    rounds: int = 0
    trials: int = 0
    median_ms: float = 0.0
    min_ms: float = 0.0
    max_ms: float = 0.0
    mb_s: float = 0.0
    peak_rss_mib: float = 0.0
    arena_mib: float = 0.0
    diags: int = 0
    sink: int = 0
    trial_ms: list[float] = field(default_factory=list)
    trial_rss_mib: list[float] = field(default_factory=list)

    @classmethod
    def from_samples(cls, samples: list[DriverSample]) -> "TrialSummary":
        if not samples:
            raise ValueError("Cannot aggregate empty DriverSample list")
        first = samples[0]
        ms_vals = [s.median_ms for s in samples]
        rss_vals = [s.peak_rss_mib for s in samples if s.peak_rss_mib > 0.0]
        arena_vals = [s.arena_mib for s in samples if s.arena_mib > 0.0]
        med_ms = float(statistics.median(ms_vals))
        min_ms = float(min(s.min_ms for s in samples))
        max_ms = float(max(s.max_ms for s in samples))
        med_rss = float(statistics.median(rss_vals)) if rss_vals else 0.0
        med_arena = float(statistics.median(arena_vals)) if arena_vals else 0.0
        mb_s = (first.bytes / 1_000_000.0) / (med_ms / 1000.0) if med_ms > 0.0 and first.bytes > 0 else 0.0
        return cls(
            tool=first.tool,
            competitor=first.competitor,
            status="ok",
            bytes=first.bytes,
            rounds=first.rounds,
            trials=len(samples),
            median_ms=round(med_ms, 4),
            min_ms=round(min_ms, 4),
            max_ms=round(max_ms, 4),
            mb_s=round(mb_s, 3),
            peak_rss_mib=round(med_rss, 3),
            arena_mib=round(med_arena, 3),
            diags=max(s.diags for s in samples),
            sink=first.sink,
            trial_ms=[round(v, 4) for v in ms_vals],
            trial_rss_mib=[round(v, 3) for v in rss_vals],
        )

    @classmethod
    def skipped(cls, tool: str, competitor: str, reason: str) -> "TrialSummary":
        return cls(tool=tool, competitor=competitor, status="skipped", reason=reason)

    @classmethod
    def error(cls, tool: str, competitor: str, reason: str) -> "TrialSummary":
        return cls(tool=tool, competitor=competitor, status="error", reason=reason)

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "TrialSummary":
        return cls(
            tool=str(data["tool"]),
            competitor=str(data["competitor"]),
            status=str(data["status"]),
            reason=str(data.get("reason", "")),
            bytes=int(data.get("bytes", 0)),
            rounds=int(data.get("rounds", 0)),
            trials=int(data.get("trials", 0)),
            median_ms=float(data.get("median_ms", 0.0)),
            min_ms=float(data.get("min_ms", 0.0)),
            max_ms=float(data.get("max_ms", 0.0)),
            mb_s=float(data.get("mb_s", 0.0)),
            peak_rss_mib=float(data.get("peak_rss_mib", 0.0)),
            arena_mib=float(data["arena_mib"]) if data.get("arena_mib") is not None else 0.0,
            diags=int(data["diags"]) if data.get("diags") is not None else 0,
            sink=int(data["sink"]) if data.get("sink") is not None else 0,
            trial_ms=[float(x) for x in data.get("trial_ms", [])],
            trial_rss_mib=[float(x) for x in data.get("trial_rss_mib", [])],
        )

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass
class ComparisonRow:
    """Head-to-head comparison row: Mimir vs one competitor on a single case."""

    suite: str
    case: str
    competitor: str
    mode: str  # "inproc" | "cold_cli"
    bytes: int
    mimir: TrialSummary
    other: TrialSummary
    speedup: Optional[float] = None
    rss_ratio: Optional[float] = None
    fairness_note: str = ""
    expected_diags: Optional[int] = 0
    verify_sink: bool = False
    fairness_warnings: list[str] = field(default_factory=list)

    @classmethod
    def build(
        cls,
        *,
        suite: str,
        case: str,
        competitor: str,
        mode: str,
        byte_size: int,
        mimir: TrialSummary,
        other: TrialSummary,
        fairness_note: str = "",
        expected_diags: Optional[int] = 0,
        verify_sink: bool = False,
    ) -> "ComparisonRow":
        speedup: Optional[float] = None
        rss_ratio: Optional[float] = None
        if mimir.status == "ok" and other.status == "ok":
            if mimir.median_ms > 0.0 and other.median_ms > 0.0:
                speedup = round(other.median_ms / mimir.median_ms, 3)
            if mimir.peak_rss_mib > 0.0 and other.peak_rss_mib > 0.0:
                rss_ratio = round(other.peak_rss_mib / mimir.peak_rss_mib, 3)

        warnings: list[str] = []
        if expected_diags is not None:
            if mimir.status == "ok" and mimir.diags != expected_diags:
                warnings.append(f"mimir diags={mimir.diags} (expected {expected_diags})")
            if other.status == "ok" and other.diags != expected_diags:
                warnings.append(f"{competitor} diags={other.diags} (expected {expected_diags})")
        if verify_sink:
            if mimir.status == "ok" and mimir.sink == 0:
                warnings.append("mimir sink=0 (possible dead-code elimination)")
            if other.status == "ok" and other.sink == 0:
                warnings.append(f"{competitor} sink=0 (possible dead-code elimination)")

        resolved_bytes = byte_size or mimir.bytes or other.bytes
        return cls(
            suite=suite,
            case=case,
            competitor=competitor,
            mode=mode,
            bytes=resolved_bytes,
            mimir=mimir,
            other=other,
            speedup=speedup,
            rss_ratio=rss_ratio,
            fairness_note=fairness_note,
            expected_diags=expected_diags,
            verify_sink=verify_sink,
            fairness_warnings=warnings,
        )

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "ComparisonRow":
        return cls(
            suite=str(data["suite"]),
            case=str(data["case"]),
            competitor=str(data["competitor"]),
            mode=str(data.get("mode", "inproc")),
            bytes=int(data.get("bytes", 0)),
            mimir=TrialSummary.from_dict(data["mimir"]),
            other=TrialSummary.from_dict(data["other"]),
            speedup=float(data["speedup"]) if data.get("speedup") is not None else None,
            rss_ratio=float(data["rss_ratio"]) if data.get("rss_ratio") is not None else None,
            fairness_note=str(data.get("fairness_note", "")),
            expected_diags=int(data["expected_diags"]) if data.get("expected_diags") is not None else None,
            verify_sink=bool(data.get("verify_sink", False)),
            fairness_warnings=[str(w) for w in data.get("fairness_warnings", [])],
        )

    def key(self) -> tuple[str, str, str]:
        return (self.suite, self.case, self.competitor)

    def to_dict(self) -> dict[str, Any]:
        return {
            "suite": self.suite,
            "case": self.case,
            "competitor": self.competitor,
            "mode": self.mode,
            "bytes": self.bytes,
            "mimir": self.mimir.to_dict(),
            "other": self.other.to_dict(),
            "speedup": self.speedup,
            "rss_ratio": self.rss_ratio,
            "fairness_note": self.fairness_note,
            "expected_diags": self.expected_diags,
            "verify_sink": self.verify_sink,
            "fairness_warnings": self.fairness_warnings,
        }


@dataclass
class HostInfo:
    """Hardware, OS, toolchain, and git metadata for a benchmark machine."""

    host_id: str
    hostname: str
    os: str
    arch: str
    cpu_model: str
    physical_cores: int
    logical_cores: int
    ram_gib: float
    toolchains: dict[str, str] = field(default_factory=dict)
    git_sha: str = ""
    git_dirty: bool = False
    git_branch: str = ""

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "HostInfo":
        return cls(
            host_id=str(data["host_id"]),
            hostname=str(data.get("hostname", "")),
            os=str(data.get("os", "")),
            arch=str(data.get("arch", "")),
            cpu_model=str(data.get("cpu_model", "")),
            physical_cores=int(data.get("physical_cores", 1)),
            logical_cores=int(data.get("logical_cores", 1)),
            ram_gib=float(data.get("ram_gib", 0.0)),
            toolchains={str(k): str(v) for k, v in data.get("toolchains", {}).items()},
            git_sha=str(data.get("git_sha", "")),
            git_dirty=bool(data.get("git_dirty", False)),
            git_branch=str(data.get("git_branch", "")),
        )

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass
class HostRunReport:
    """Benchmark report for a single host (local or remote peer)."""

    host_id: str
    status: str  # "ok" | "offline" | "error"
    timestamp_utc: str
    schema_version: str = SCHEMA_VERSION
    reason: str = ""
    host: Optional[HostInfo] = None
    fixture_manifest_sha: str = ""
    suites_requested: list[str] = field(default_factory=list)
    results: list[ComparisonRow] = field(default_factory=list)

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "HostRunReport":
        host_raw = data.get("host")
        return cls(
            schema_version=str(data.get("schema_version", SCHEMA_VERSION)),
            host_id=str(data["host_id"]),
            status=str(data.get("status", "ok")),
            reason=str(data.get("reason", "")),
            timestamp_utc=str(data.get("timestamp_utc", "")),
            host=HostInfo.from_dict(host_raw) if isinstance(host_raw, dict) else None,
            fixture_manifest_sha=str(data.get("fixture_manifest_sha", "")),
            suites_requested=[str(s) for s in data.get("suites_requested", [])],
            results=[ComparisonRow.from_dict(r) for r in data.get("results", [])],
        )

    def to_dict(self) -> dict[str, Any]:
        return {
            "schema_version": self.schema_version,
            "host_id": self.host_id,
            "status": self.status,
            "reason": self.reason,
            "timestamp_utc": self.timestamp_utc,
            "host": self.host.to_dict() if self.host is not None else None,
            "fixture_manifest_sha": self.fixture_manifest_sha,
            "suites_requested": self.suites_requested,
            "results": [r.to_dict() for r in self.results],
        }


@dataclass
class CombinedReport:
    """Combined cross-machine report containing 1..N HostRunReport objects."""

    timestamp_utc: str
    git_sha: str
    git_dirty: bool
    suites_requested: list[str]
    hosts: list[HostRunReport]
    schema_version: str = SCHEMA_VERSION

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "CombinedReport":
        return cls(
            schema_version=str(data.get("schema_version", SCHEMA_VERSION)),
            timestamp_utc=str(data.get("timestamp_utc", "")),
            git_sha=str(data.get("git_sha", "")),
            git_dirty=bool(data.get("git_dirty", False)),
            suites_requested=[str(s) for s in data.get("suites_requested", [])],
            hosts=[HostRunReport.from_dict(h) for h in data.get("hosts", [])],
        )

    def to_dict(self) -> dict[str, Any]:
        return {
            "schema_version": self.schema_version,
            "timestamp_utc": self.timestamp_utc,
            "git_sha": self.git_sha,
            "git_dirty": self.git_dirty,
            "suites_requested": self.suites_requested,
            "hosts": [h.to_dict() for h in self.hosts],
        }


@dataclass
class BaselineDiffEntry:
    """Delta for one Mimir case vs its saved baseline on the same host."""

    suite: str
    case: str
    competitor: str
    base_ms: float
    curr_ms: float
    base_mb_s: float
    curr_mb_s: float
    speed_delta_pct: float  # Positive = faster, negative = slower
    base_rss_mib: float
    curr_rss_mib: float
    rss_delta_pct: float  # Positive = higher RSS (worse), negative = lower RSS (better)
    status: str  # "REGRESSION" | "IMPROVED" | "NEUTRAL" | "NEW"
    badge: str

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass
class BaselineDiffReport:
    """Full diff report for one host against its versioned baseline."""

    host_id: str
    baseline_git_sha: str
    current_git_sha: str
    speed_threshold_pct: float
    rss_threshold_pct: float
    entries: list[BaselineDiffEntry] = field(default_factory=list)

    @property
    def regressions(self) -> list[BaselineDiffEntry]:
        return [e for e in self.entries if e.status == "REGRESSION"]

    @property
    def improvements(self) -> list[BaselineDiffEntry]:
        return [e for e in self.entries if e.status == "IMPROVED"]

    def to_dict(self) -> dict[str, Any]:
        return {
            "host_id": self.host_id,
            "baseline_git_sha": self.baseline_git_sha,
            "current_git_sha": self.current_git_sha,
            "speed_threshold_pct": self.speed_threshold_pct,
            "rss_threshold_pct": self.rss_threshold_pct,
            "regression_count": len(self.regressions),
            "improvement_count": len(self.improvements),
            "entries": [e.to_dict() for e in self.entries],
        }


def compare_against_baseline(
    current: HostRunReport,
    baseline: HostRunReport,
    *,
    speed_threshold_pct: float = DEFAULT_SPEED_REGRESSION_PCT,
    rss_threshold_pct: float = DEFAULT_RSS_REGRESSION_PCT,
) -> BaselineDiffReport:
    """Compare Mimir speed and Peak RSS against a saved per-host baseline.

    Flags REGRESSION when speed drops > speed_threshold_pct (default 5%) or
    Peak RSS rises > rss_threshold_pct (default 10%).
    Flags IMPROVED when speed rises > speed_threshold_pct (default 5%) without RSS regression.
    """
    base_by_case: dict[tuple[str, str], ComparisonRow] = {}
    for row in baseline.results:
        if row.mimir.status == "ok":
            base_by_case.setdefault((row.suite, row.case), row)

    seen_cases: set[tuple[str, str]] = set()
    entries: list[BaselineDiffEntry] = []

    for row in current.results:
        if row.mimir.status != "ok":
            continue
        case_key = (row.suite, row.case)
        if case_key in seen_cases:
            continue
        seen_cases.add(case_key)

        base_row = base_by_case.get(case_key)
        if base_row is None:
            entries.append(
                BaselineDiffEntry(
                    suite=row.suite,
                    case=row.case,
                    competitor=row.competitor,
                    base_ms=0.0,
                    curr_ms=row.mimir.median_ms,
                    base_mb_s=0.0,
                    curr_mb_s=row.mimir.mb_s,
                    speed_delta_pct=0.0,
                    base_rss_mib=0.0,
                    curr_rss_mib=row.mimir.peak_rss_mib,
                    rss_delta_pct=0.0,
                    status="NEW",
                    badge="🆕 NEW",
                )
            )
            continue

        base_ms = base_row.mimir.median_ms
        curr_ms = row.mimir.median_ms
        base_mb_s = base_row.mimir.mb_s
        curr_mb_s = row.mimir.mb_s
        base_rss = base_row.mimir.peak_rss_mib
        curr_rss = row.mimir.peak_rss_mib

        # Speed delta: positive means faster (higher MB/s or lower median_ms).
        if base_mb_s > 0.0 and curr_mb_s > 0.0:
            speed_delta_pct = ((curr_mb_s - base_mb_s) / base_mb_s) * 100.0
        elif base_ms > 0.0 and curr_ms > 0.0:
            speed_delta_pct = ((base_ms - curr_ms) / curr_ms) * 100.0
        else:
            speed_delta_pct = 0.0

        if base_rss > 0.0 and curr_rss > 0.0:
            rss_delta_pct = ((curr_rss - base_rss) / base_rss) * 100.0
        else:
            rss_delta_pct = 0.0

        speed_regressed = speed_delta_pct < -speed_threshold_pct
        rss_regressed = rss_delta_pct > rss_threshold_pct
        speed_improved = speed_delta_pct > speed_threshold_pct

        if speed_regressed or rss_regressed:
            status = "REGRESSION"
            badge = "⚠️ REGRESSION"
        elif speed_improved:
            status = "IMPROVED"
            badge = "✅ IMPROVED"
        else:
            status = "NEUTRAL"
            badge = "➖ NEUTRAL"

        entries.append(
            BaselineDiffEntry(
                suite=row.suite,
                case=row.case,
                competitor=row.competitor,
                base_ms=round(base_ms, 4),
                curr_ms=round(curr_ms, 4),
                base_mb_s=round(base_mb_s, 3),
                curr_mb_s=round(curr_mb_s, 3),
                speed_delta_pct=round(speed_delta_pct, 2),
                base_rss_mib=round(base_rss, 3),
                curr_rss_mib=round(curr_rss, 3),
                rss_delta_pct=round(rss_delta_pct, 2),
                status=status,
                badge=badge,
            )
        )

    return BaselineDiffReport(
        host_id=current.host_id,
        baseline_git_sha=baseline.host.git_sha if baseline.host else "",
        current_git_sha=current.host.git_sha if current.host else "",
        speed_threshold_pct=speed_threshold_pct,
        rss_threshold_pct=rss_threshold_pct,
        entries=entries,
    )


def emit_framed_json(payload: dict[str, Any]) -> str:
    """Wrap JSON payload in strict delimiters immune to remote .bashrc banners."""
    body = json.dumps(payload, separators=(",", ":"), sort_keys=False)
    return f"{JSON_FRAME_BEGIN}\n{body}\n{JSON_FRAME_END}\n"


def extract_framed_json(text: str) -> dict[str, Any]:
    """Extract JSON payload strictly between JSON_FRAME_BEGIN and JSON_FRAME_END."""
    start_idx = text.find(JSON_FRAME_BEGIN)
    if start_idx < 0:
        raise ValueError(f"Missing {JSON_FRAME_BEGIN} marker in remote output")
    after_start = start_idx + len(JSON_FRAME_BEGIN)
    end_idx = text.find(JSON_FRAME_END, after_start)
    if end_idx < 0:
        raise ValueError(f"Missing {JSON_FRAME_END} marker in remote output")
    raw_json = text[after_start:end_idx].strip()
    try:
        parsed = json.loads(raw_json)
    except json.JSONDecodeError as exc:
        raise ValueError(f"Invalid JSON inside framed output: {exc}") from exc
    if not isinstance(parsed, dict):
        raise ValueError(f"Expected JSON object in framed output, got {type(parsed).__name__}")
    return parsed
