#!/usr/bin/env python3
"""Reusable OOM & Hang Safety Watchdog Harness.

Spawns a command in its own process group, polls VmRSS summed across the entire
process group every 20ms, and immediately SIGKILLs the process group if either
peak RSS exceeds --max-rss-mb or wall-clock time exceeds --timeout.

Usage:
    python3 scripts/safe_run.py --max-rss-mb 512 --timeout 10 --cwd <dir> -- <cmd...>
"""

from __future__ import annotations

import argparse
import os
import signal
import subprocess
import sys
import time
from typing import Optional


def _parse_pgrp(pid: int) -> Optional[int]:
    try:
        with open(f"/proc/{pid}/stat", "rb") as f:
            data = f.read()
    except OSError:
        return None
    # comm can contain spaces and parentheses; locate the last ')'.
    rparen = data.rfind(b")")
    if rparen < 0:
        return None
    fields = data[rparen + 2 :].split()
    # fields[0]=state, fields[1]=ppid, fields[2]=pgrp
    if len(fields) < 3:
        return None
    try:
        return int(fields[2])
    except ValueError:
        return None


def _read_vm_rss_kb(pid: int) -> int:
    try:
        with open(f"/proc/{pid}/status", "rb") as f:
            for line in f:
                if line.startswith(b"VmRSS:"):
                    parts = line.split()
                    if len(parts) >= 2:
                        return int(parts[1])
                    return 0
    except (OSError, ValueError):
        return 0
    return 0


def measure_pgroup_rss_kb(pgid: int, root_pid: int) -> int:
    """Return summed VmRSS in KiB for every process in process group `pgid`."""
    total_kb = 0
    seen_root = False
    try:
        entries = os.listdir("/proc")
    except OSError:
        return _read_vm_rss_kb(root_pid)

    for entry in entries:
        if not entry.isdigit():
            continue
        pid = int(entry)
        if pid == root_pid:
            seen_root = True
            total_kb += _read_vm_rss_kb(pid)
            continue
        if _parse_pgrp(pid) == pgid:
            total_kb += _read_vm_rss_kb(pid)

    if not seen_root:
        total_kb += _read_vm_rss_kb(root_pid)
    return total_kb


def kill_pgroup(pgid: int, root_pid: int) -> None:
    try:
        os.killpg(pgid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    except OSError:
        try:
            os.kill(root_pid, signal.SIGKILL)
        except OSError:
            pass


def parse_args(argv: list[str]) -> tuple[argparse.Namespace, list[str]]:
    if "--" in argv:
        idx = argv.index("--")
        own_argv = argv[:idx]
        cmd = argv[idx + 1 :]
    else:
        own_argv = argv
        cmd = []

    parser = argparse.ArgumentParser(
        description="Run a command with hard process-group RSS and wall-time limits.",
    )
    parser.add_argument(
        "--max-rss-mb",
        type=float,
        default=512.0,
        help="Hard RSS ceiling in MiB summed across the process group (default: 512).",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=10.0,
        help="Hard wall-clock timeout in seconds (default: 10).",
    )
    parser.add_argument(
        "--cwd",
        type=str,
        default=None,
        help="Working directory for the child command.",
    )
    parser.add_argument(
        "--poll-ms",
        type=float,
        default=20.0,
        help="Polling interval in milliseconds (default: 20).",
    )

    if cmd:
        ns = parser.parse_args(own_argv)
    else:
        ns, cmd = parser.parse_known_args(own_argv)
        if cmd and cmd[0] == "--":
            cmd = cmd[1:]

    if not cmd:
        parser.error("missing command after '--'")
    if ns.max_rss_mb <= 0:
        parser.error("--max-rss-mb must be > 0")
    if ns.timeout <= 0:
        parser.error("--timeout must be > 0")
    if ns.poll_ms <= 0:
        parser.error("--poll-ms must be > 0")

    return ns, cmd


def main(argv: list[str]) -> int:
    ns, cmd = parse_args(argv)
    max_rss_kb = ns.max_rss_mb * 1024.0
    poll_sec = ns.poll_ms / 1000.0

    start = time.monotonic()
    try:
        proc = subprocess.Popen(
            cmd,
            cwd=ns.cwd,
            start_new_session=True,
        )
    except OSError as exc:
        print(f"[safe_run] failed to spawn command: {exc}", file=sys.stderr, flush=True)
        return 127

    pgid = proc.pid
    peak_rss_kb = 0
    kill_reason: Optional[str] = None

    try:
        while True:
            rss_kb = measure_pgroup_rss_kb(pgid, proc.pid)
            if rss_kb > peak_rss_kb:
                peak_rss_kb = rss_kb

            elapsed = time.monotonic() - start
            if rss_kb > max_rss_kb:
                kill_reason = "rss"
                kill_pgroup(pgid, proc.pid)
                break
            if elapsed >= ns.timeout:
                kill_reason = "timeout"
                kill_pgroup(pgid, proc.pid)
                break

            rc = proc.poll()
            if rc is not None:
                break

            remaining = ns.timeout - elapsed
            sleep_for = poll_sec if remaining > poll_sec else max(0.001, remaining)
            time.sleep(sleep_for)
    except KeyboardInterrupt:
        kill_pgroup(pgid, proc.pid)
        proc.wait()
        elapsed_ms = int((time.monotonic() - start) * 1000)
        peak_mb = peak_rss_kb / 1024.0
        print(
            f"[safe_run] exit=130 elapsed={elapsed_ms}ms peak_rss={peak_mb:.1f}MiB reason=interrupted",
            file=sys.stderr,
            flush=True,
        )
        return 130

    rc = proc.wait()
    # Ensure no stray children remain in the process group after root exits.
    kill_pgroup(pgid, proc.pid)

    elapsed_ms = int((time.monotonic() - start) * 1000)
    peak_mb = peak_rss_kb / 1024.0

    if kill_reason == "rss":
        exit_code = 137
        suffix = f" reason=rss_exceeded limit={ns.max_rss_mb:.1f}MiB"
    elif kill_reason == "timeout":
        exit_code = 124
        suffix = f" reason=timeout limit={ns.timeout:.2f}s"
    elif rc < 0:
        exit_code = 128 + (-rc)
        suffix = f" reason=signal({-rc})"
    else:
        exit_code = rc
        suffix = ""

    print(
        f"[safe_run] exit={exit_code} elapsed={elapsed_ms}ms peak_rss={peak_mb:.1f}MiB{suffix}",
        file=sys.stderr,
        flush=True,
    )
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
