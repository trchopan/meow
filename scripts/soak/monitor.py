#!/usr/bin/env python3
"""Generic macOS process-tree soak monitor & forensic evidence collector for Meow.

Uses standard user-space macOS utilities (ps, top, lsof, sample, vmmap, leaks,
pmset, memory_pressure) without requiring sudo.
"""

from __future__ import annotations

import argparse
import csv
import datetime as dt
import json
import os
import re
import signal
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple


CSV_FIELDS = [
    "timestamp_iso",
    "elapsed_secs",
    "pid",
    "ppid",
    "role",
    "rss_kb",
    "vsz_kb",
    "phys_footprint_kb",
    "cpu_pct",
    "threads",
    "mach_ports",
    "open_fds",
    "load_avg_1m",
]


@dataclass
class ProcessInfo:
    pid: int
    ppid: int
    rss_kb: int
    vsz_kb: int
    cpu_pct: float
    etime: str
    command: str
    role: str


@dataclass
class TopStats:
    cpu_pct: Optional[float] = None
    phys_footprint_kb: Optional[int] = None
    threads: Optional[int] = None
    mach_ports: Optional[int] = None


@dataclass
class PidBaseline:
    first_seen_elapsed: float
    rss_kb: int
    mach_ports: int
    open_fds: int
    high_cpu_streak: int = 0
    baseline_snapped: bool = False
    last_anomaly_elapsed: float = -1e9


def parse_size_to_kb(raw: str) -> Optional[int]:
    """Parse macOS top MEM strings like '1904K', '42M+', '1.2G-', '512B' into KB."""
    cleaned = raw.strip().rstrip("+-")
    if not cleaned or cleaned.upper() == "N/A":
        return None
    match = re.fullmatch(r"([0-9]+(?:\.[0-9]+)?)\s*([BKMGT]?)", cleaned, re.IGNORECASE)
    if not match:
        return None
    value = float(match.group(1))
    unit = match.group(2).upper()
    multipliers = {
        "": 1.0 / 1024.0,
        "B": 1.0 / 1024.0,
        "K": 1.0,
        "M": 1024.0,
        "G": 1024.0 * 1024.0,
        "T": 1024.0 * 1024.0 * 1024.0,
    }
    return int(round(value * multipliers[unit]))


def parse_count_field(raw: str) -> Optional[int]:
    """Parse macOS top count fields like '4/1', '22+', '18-' into an int."""
    cleaned = raw.strip().split("/")[0].rstrip("+-")
    if not cleaned or cleaned.upper() == "N/A":
        return None
    try:
        return int(cleaned)
    except ValueError:
        return None


def classify_meow_command(command: str) -> Optional[str]:
    """Classify a process command line into a Meow role, or None if unrelated."""
    stripped = command.strip()
    if not stripped:
        return None
    parts = stripped.split()
    exe_token = parts[0]
    exe_name = os.path.basename(exe_token)

    # Ignore wrapper shells, compilers, test runners, and soak scripts themselves.
    if exe_name in {
        "sh",
        "zsh",
        "bash",
        "python",
        "python3",
        "cargo",
        "swift",
        "xctest",
        "grep",
        "rg",
        "ps",
        "top",
        "lsof",
        "sample",
        "vmmap",
        "heap",
        "leaks",
    }:
        return None

    if exe_name == "MeowApp" or exe_token.endswith("/Meow.app/Contents/MacOS/MeowApp"):
        return "MeowApp"

    if exe_name == "meow":
        subcmd = parts[1] if len(parts) > 1 else ""
        if subcmd == "attach":
            return "meow-attach"
        if subcmd == "host":
            return "meow-host"
        if subcmd == "overlay-ui":
            return "meow-overlay-ui"
        if subcmd in {"dev-smoke", "bench-flush"}:
            return f"meow-{subcmd}"
        return "meow-other"

    return None


def run_cmd(
    args: Sequence[str], timeout: float = 10.0
) -> Tuple[int, str, str]:
    try:
        proc = subprocess.run(
            args,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
        return proc.returncode, proc.stdout, proc.stderr
    except subprocess.TimeoutExpired:
        return 124, "", "timeout"
    except FileNotFoundError:
        return 127, "", f"command not found: {args[0]}"
    except Exception as exc:  # pragma: no cover - defensive
        return 1, "", str(exc)


def list_processes(
    explicit_pids: Optional[Sequence[int]] = None,
    explicit_roles: Optional[Dict[int, str]] = None,
) -> Dict[int, ProcessInfo]:
    if explicit_pids:
        pid_arg = ",".join(str(p) for p in explicit_pids)
        cmd = [
            "ps",
            "-p",
            pid_arg,
            "-o",
            "pid=,ppid=,rss=,vsz=,%cpu=,etime=,command=",
        ]
    else:
        cmd = [
            "ps",
            "-axo",
            "pid=,ppid=,rss=,vsz=,%cpu=,etime=,command=",
        ]

    rc, stdout, _ = run_cmd(cmd, timeout=5.0)
    if rc != 0 and not stdout.strip():
        return {}

    result: Dict[int, ProcessInfo] = {}
    for line in stdout.splitlines():
        line = line.strip()
        if not line:
            continue
        parts = line.split(None, 6)
        if len(parts) < 7:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
            rss_kb = int(parts[2])
            vsz_kb = int(parts[3])
            cpu_pct = float(parts[4])
        except ValueError:
            continue
        etime = parts[5]
        command = parts[6]

        if explicit_pids:
            role = (
                (explicit_roles or {}).get(pid)
                or classify_meow_command(command)
                or f"pid-{pid}"
            )
        else:
            role = classify_meow_command(command)
            if role is None:
                continue

        result[pid] = ProcessInfo(
            pid=pid,
            ppid=ppid,
            rss_kb=rss_kb,
            vsz_kb=vsz_kb,
            cpu_pct=cpu_pct,
            etime=etime,
            command=command,
            role=role,
        )
    return result


def parse_top_output(stdout: str) -> Dict[int, TopStats]:
    """Parse output of `top -l 1 -stats pid,cpu,mem,th,ports -pid ...`."""
    stats: Dict[int, TopStats] = {}
    header_seen = False
    for line in stdout.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        if stripped.startswith("PID ") and "%CPU" in stripped:
            header_seen = True
            continue
        if not header_seen:
            continue
        parts = stripped.split()
        if len(parts) < 5:
            continue
        try:
            pid = int(parts[0])
        except ValueError:
            continue
        try:
            cpu_pct: Optional[float] = float(parts[1].rstrip("+-"))
        except ValueError:
            cpu_pct = None
        stats[pid] = TopStats(
            cpu_pct=cpu_pct,
            phys_footprint_kb=parse_size_to_kb(parts[2]),
            threads=parse_count_field(parts[3]),
            mach_ports=parse_count_field(parts[4]),
        )
    return stats


def collect_top_stats(pids: Sequence[int]) -> Dict[int, TopStats]:
    if not pids:
        return {}
    cmd: List[str] = ["top", "-l", "1", "-stats", "pid,cpu,mem,th,ports"]
    for pid in pids:
        cmd.extend(["-pid", str(pid)])
    rc, stdout, _ = run_cmd(cmd, timeout=10.0)
    if rc != 0 and not stdout.strip():
        return {}
    return parse_top_output(stdout)


def count_open_fds(pid: int) -> Optional[int]:
    rc, stdout, _ = run_cmd(["lsof", "-nP", "-p", str(pid)], timeout=8.0)
    if rc != 0 and not stdout.strip():
        return None
    lines = [ln for ln in stdout.splitlines() if ln.strip()]
    if not lines:
        return 0
    # Subtract header row.
    return max(0, len(lines) - 1)


def capture_forensic_snapshot(
    snapshots_dir: Path,
    tag: str,
    proc: ProcessInfo,
    enable_sample: bool,
    sample_secs: int,
    run_leaks: bool,
) -> Dict[str, str]:
    snapshots_dir.mkdir(parents=True, exist_ok=True)
    ts = dt.datetime.now().strftime("%Y%m%d_%H%M%S")
    prefix = f"{tag}_{proc.role}_{proc.pid}_{ts}"
    captured: Dict[str, str] = {}

    # 1. lsof snapshot
    rc, stdout, stderr = run_cmd(["lsof", "-nP", "-p", str(proc.pid)], timeout=10.0)
    if rc == 0 or stdout:
        out_path = snapshots_dir / f"{prefix}.lsof.txt"
        out_path.write_text(stdout or stderr, encoding="utf-8")
        captured["lsof"] = str(out_path)

    # 2. vmmap --summary snapshot
    rc, stdout, stderr = run_cmd(
        ["vmmap", "--summary", str(proc.pid)], timeout=15.0
    )
    if rc == 0 or stdout:
        out_path = snapshots_dir / f"{prefix}.vmmap.txt"
        out_path.write_text(stdout or stderr, encoding="utf-8")
        captured["vmmap"] = str(out_path)

    # 3. heap -s summary snapshot (top retained object classes)
    rc, stdout, stderr = run_cmd(["heap", "-s", str(proc.pid)], timeout=20.0)
    if rc == 0 or stdout:
        out_path = snapshots_dir / f"{prefix}.heap.txt"
        lines = (stdout or stderr).splitlines()[:80]
        out_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
        captured["heap"] = str(out_path)

    # 4. sample call stacks (main thread & worker hotspots)
    if enable_sample:
        sample_path = snapshots_dir / f"{prefix}.sample.txt"
        rc, _, _ = run_cmd(
            ["sample", str(proc.pid), str(sample_secs), "-file", str(sample_path)],
            timeout=float(sample_secs + 15),
        )
        if rc == 0 and sample_path.exists():
            captured["sample"] = str(sample_path)

    # 5. optional leaks check (briefly pauses process, best run at final snapshot)
    if run_leaks:
        rc, stdout, stderr = run_cmd(["leaks", str(proc.pid)], timeout=30.0)
        out_path = snapshots_dir / f"{prefix}.leaks.txt"
        out_path.write_text(
            f"# exit_code={rc}\n{stdout}\n{stderr}".strip() + "\n",
            encoding="utf-8",
        )
        captured["leaks"] = str(out_path)

    return captured


def write_system_context(out_dir: Path, start_time: dt.datetime, phase: str) -> None:
    ctx_path = out_dir / f"system_context_{phase}.txt"
    sections: List[str] = []

    sections.append(f"=== System Context ({phase}) @ {dt.datetime.now().isoformat()} ===")
    for label, cmd in [
        ("sw_vers", ["sw_vers"]),
        ("uname", ["uname", "-a"]),
        ("memory_pressure", ["memory_pressure", "-Q"]),
    ]:
        rc, stdout, stderr = run_cmd(cmd, timeout=8.0)
        sections.append(f"\n--- {label} (rc={rc}) ---\n{(stdout or stderr).strip()}")

    # Capture pmset sleep/wake events from the run window (best-effort)
    rc, stdout, stderr = run_cmd(["pmset", "-g", "log"], timeout=15.0)
    if rc == 0 and stdout:
        start_prefix = start_time.strftime("%Y-%m-%d")
        relevant = []
        for line in stdout.splitlines():
            if any(
                kw in line
                for kw in ("Sleep  ", "Wake  ", "DarkWake", "Display is turned")
            ):
                if line[:10] >= start_prefix:
                    relevant.append(line)
        tail = relevant[-200:]
        sections.append(
            f"\n--- pmset sleep/wake since {start_prefix} ({len(relevant)} total, showing last {len(tail)}) ---\n"
            + "\n".join(tail)
        )
    else:
        sections.append(f"\n--- pmset (rc={rc}) ---\n{stderr.strip()}")

    ctx_path.write_text("\n".join(sections) + "\n", encoding="utf-8")


def log_event(events_path: Path, event_type: str, payload: Dict[str, object]) -> None:
    record = {
        "timestamp_iso": dt.datetime.now(dt.timezone.utc).isoformat(),
        "event": event_type,
        **payload,
    }
    with events_path.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps(record) + "\n")


def parse_pid_role_args(values: Sequence[str]) -> Tuple[List[int], Dict[int, str]]:
    pids: List[int] = []
    roles: Dict[int, str] = {}
    for item in values:
        if ":" in item:
            pid_str, role = item.split(":", 1)
            pid = int(pid_str)
            pids.append(pid)
            roles[pid] = role
        else:
            pids.append(int(item))
    return pids, roles


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Generic macOS soak monitor & forensic evidence collector for Meow."
    )
    parser.add_argument("--out-dir", required=True, help="Directory for soak outputs")
    parser.add_argument(
        "--discover-meow",
        action="store_true",
        help="Dynamically discover MeowApp and meow processes",
    )
    parser.add_argument(
        "--pid",
        action="append",
        default=[],
        help="Explicit PID (or PID:role) to monitor; repeatable",
    )
    parser.add_argument(
        "--interval-secs",
        type=float,
        default=30.0,
        help="Sampling interval in seconds (default: 30)",
    )
    parser.add_argument(
        "--duration-secs",
        type=float,
        default=0.0,
        help="Total duration in seconds (0 = run until SIGINT/SIGTERM)",
    )
    parser.add_argument(
        "--baseline-after-secs",
        type=float,
        default=5.0,
        help="Capture baseline forensic snapshot after a PID has lived this many seconds",
    )
    parser.add_argument(
        "--anomaly-cooldown-secs",
        type=float,
        default=900.0,
        help="Minimum seconds between anomaly snapshots per PID",
    )
    parser.add_argument(
        "--anomaly-cpu-pct",
        type=float,
        default=25.0,
        help="Sustained CPU%% threshold (3 consecutive ticks) for anomaly snapshot",
    )
    parser.add_argument(
        "--anomaly-rss-delta-mb",
        type=float,
        default=100.0,
        help="RSS growth over baseline (MB) triggering anomaly snapshot",
    )
    parser.add_argument(
        "--anomaly-ports-delta",
        type=int,
        default=500,
        help="Mach port growth over baseline triggering anomaly snapshot",
    )
    parser.add_argument(
        "--anomaly-fds-delta",
        type=int,
        default=100,
        help="Open FD growth over baseline triggering anomaly snapshot",
    )
    parser.add_argument(
        "--no-sample",
        action="store_true",
        help="Disable macOS `sample` stack capture in forensic snapshots",
    )
    parser.add_argument(
        "--sample-secs",
        type=int,
        default=2,
        help="Duration in seconds for `sample` snapshots (default: 2)",
    )
    parser.add_argument(
        "--check-leaks",
        action="store_true",
        help="Run `leaks <pid>` during final forensic snapshot",
    )
    parser.add_argument(
        "--exit-when-gone",
        action="store_true",
        help="Exit once all explicit --pid targets have terminated",
    )
    parser.add_argument(
        "--quiet",
        action="store_true",
        help="Suppress periodic stdout heartbeat lines",
    )

    args = parser.parse_args(argv)
    if not args.discover_meow and not args.pid:
        parser.error("Provide either --discover-meow or at least one --pid")

    explicit_pids, explicit_roles = parse_pid_role_args(args.pid)
    out_dir = Path(args.out_dir)
    snapshots_dir = out_dir / "snapshots"
    out_dir.mkdir(parents=True, exist_ok=True)
    snapshots_dir.mkdir(parents=True, exist_ok=True)

    csv_path = out_dir / "metrics.csv"
    events_path = out_dir / "events.jsonl"
    start_dt = dt.datetime.now()
    start_mono = time.monotonic()

    stop_requested = False

    def handle_signal(signum: int, _frame: object) -> None:
        nonlocal stop_requested
        stop_requested = True
        log_event(events_path, "signal_received", {"signum": signum})

    signal.signal(signal.SIGINT, handle_signal)
    signal.signal(signal.SIGTERM, handle_signal)

    write_system_context(out_dir, start_dt, "start")
    log_event(
        events_path,
        "monitor_start",
        {
            "discover_meow": args.discover_meow,
            "explicit_pids": explicit_pids,
            "interval_secs": args.interval_secs,
            "duration_secs": args.duration_secs,
        },
    )

    baselines: Dict[int, PidBaseline] = {}
    last_seen_procs: Dict[int, ProcessInfo] = {}
    tick = 0

    csv_exists = csv_path.exists() and csv_path.stat().st_size > 0
    with csv_path.open("a", newline="", encoding="utf-8") as csv_file:
        writer = csv.DictWriter(csv_file, fieldnames=CSV_FIELDS)
        if not csv_exists:
            writer.writeheader()
            csv_file.flush()

        while not stop_requested:
            tick_start = time.monotonic()
            elapsed = tick_start - start_mono
            if args.duration_secs > 0 and elapsed >= args.duration_secs:
                break

            procs = list_processes(
                explicit_pids=explicit_pids if not args.discover_meow else None,
                explicit_roles=explicit_roles,
            )

            # Record process exits
            for old_pid in list(last_seen_procs.keys()):
                if old_pid not in procs:
                    old = last_seen_procs.pop(old_pid)
                    log_event(
                        events_path,
                        "process_exited",
                        {"pid": old.pid, "role": old.role, "elapsed_secs": round(elapsed, 2)},
                    )

            if args.exit_when_gone and explicit_pids and not procs:
                log_event(
                    events_path,
                    "all_targets_exited",
                    {"elapsed_secs": round(elapsed, 2)},
                )
                break

            top_map = collect_top_stats(list(procs.keys()))
            try:
                load_1m = os.getloadavg()[0]
            except OSError:
                load_1m = 0.0

            now_iso = dt.datetime.now(dt.timezone.utc).isoformat()
            heartbeat_parts: List[str] = []

            for pid, proc in sorted(procs.items()):
                top_stat = top_map.get(pid, TopStats())
                fds = count_open_fds(pid)
                cpu_val = top_stat.cpu_pct if top_stat.cpu_pct is not None else proc.cpu_pct
                footprint_kb = (
                    top_stat.phys_footprint_kb
                    if top_stat.phys_footprint_kb is not None
                    else proc.rss_kb
                )
                threads = top_stat.threads if top_stat.threads is not None else 0
                ports = top_stat.mach_ports if top_stat.mach_ports is not None else 0
                open_fds = fds if fds is not None else 0

                writer.writerow(
                    {
                        "timestamp_iso": now_iso,
                        "elapsed_secs": f"{elapsed:.2f}",
                        "pid": proc.pid,
                        "ppid": proc.ppid,
                        "role": proc.role,
                        "rss_kb": proc.rss_kb,
                        "vsz_kb": proc.vsz_kb,
                        "phys_footprint_kb": footprint_kb,
                        "cpu_pct": f"{cpu_val:.2f}",
                        "threads": threads,
                        "mach_ports": ports,
                        "open_fds": open_fds,
                        "load_avg_1m": f"{load_1m:.2f}",
                    }
                )

                if pid not in last_seen_procs:
                    log_event(
                        events_path,
                        "process_discovered",
                        {
                            "pid": proc.pid,
                            "ppid": proc.ppid,
                            "role": proc.role,
                            "command": proc.command,
                            "elapsed_secs": round(elapsed, 2),
                        },
                    )
                last_seen_procs[pid] = proc

                if pid not in baselines:
                    baselines[pid] = PidBaseline(
                        first_seen_elapsed=elapsed,
                        rss_kb=proc.rss_kb,
                        mach_ports=ports,
                        open_fds=open_fds,
                    )
                base = baselines[pid]

                # Capture one baseline forensic snapshot once PID is warmed up
                if (
                    not base.baseline_snapped
                    and (elapsed - base.first_seen_elapsed) >= args.baseline_after_secs
                ):
                    base.baseline_snapped = True
                    base.rss_kb = proc.rss_kb
                    base.mach_ports = ports
                    base.open_fds = open_fds
                    files = capture_forensic_snapshot(
                        snapshots_dir,
                        "baseline",
                        proc,
                        enable_sample=not args.no_sample,
                        sample_secs=args.sample_secs,
                        run_leaks=False,
                    )
                    log_event(
                        events_path,
                        "snapshot_captured",
                        {
                            "tag": "baseline",
                            "pid": proc.pid,
                            "role": proc.role,
                            "files": files,
                        },
                    )

                # Anomaly detection (throttled per PID)
                if cpu_val >= args.anomaly_cpu_pct:
                    base.high_cpu_streak += 1
                else:
                    base.high_cpu_streak = 0

                reasons: List[str] = []
                if base.high_cpu_streak >= 3:
                    reasons.append(f"sustained_cpu={cpu_val:.1f}%")
                rss_delta_mb = (proc.rss_kb - base.rss_kb) / 1024.0
                if rss_delta_mb >= args.anomaly_rss_delta_mb or (
                    base.rss_kb > 0 and proc.rss_kb >= base.rss_kb * 2 and rss_delta_mb >= 30.0
                ):
                    reasons.append(f"rss_delta=+{rss_delta_mb:.1f}MB")
                if ports - base.mach_ports >= args.anomaly_ports_delta:
                    reasons.append(f"ports_delta=+{ports - base.mach_ports}")
                if open_fds - base.open_fds >= args.anomaly_fds_delta:
                    reasons.append(f"fds_delta=+{open_fds - base.open_fds}")

                if reasons and (elapsed - base.last_anomaly_elapsed) >= args.anomaly_cooldown_secs:
                    base.last_anomaly_elapsed = elapsed
                    files = capture_forensic_snapshot(
                        snapshots_dir,
                        "anomaly",
                        proc,
                        enable_sample=not args.no_sample,
                        sample_secs=args.sample_secs,
                        run_leaks=False,
                    )
                    log_event(
                        events_path,
                        "anomaly_detected",
                        {
                            "pid": proc.pid,
                            "role": proc.role,
                            "reasons": reasons,
                            "files": files,
                            "elapsed_secs": round(elapsed, 2),
                        },
                    )

                heartbeat_parts.append(
                    f"{proc.role}({proc.pid}): rss={proc.rss_kb/1024:.1f}MB "
                    f"mem={footprint_kb/1024:.1f}MB cpu={cpu_val:.1f}% "
                    f"th={threads} ports={ports} fds={open_fds}"
                )

            csv_file.flush()
            tick += 1

            if not args.quiet:
                if heartbeat_parts:
                    print(
                        f"[soak t={elapsed:7.1f}s] " + " | ".join(heartbeat_parts),
                        flush=True,
                    )
                else:
                    print(
                        f"[soak t={elapsed:7.1f}s] waiting for target processes...",
                        flush=True,
                    )

            # Sleep until next tick, checking stop_requested frequently
            next_tick = tick_start + args.interval_secs
            while not stop_requested:
                now = time.monotonic()
                if args.duration_secs > 0 and (now - start_mono) >= args.duration_secs:
                    stop_requested = True
                    break
                remaining = next_tick - now
                if remaining <= 0:
                    break
                time.sleep(min(0.5, remaining))

    # Capture final forensic snapshots on still-alive processes
    final_procs = list_processes(
        explicit_pids=explicit_pids if not args.discover_meow else None,
        explicit_roles=explicit_roles,
    )
    for pid, proc in sorted(final_procs.items()):
        files = capture_forensic_snapshot(
            snapshots_dir,
            "final",
            proc,
            enable_sample=not args.no_sample,
            sample_secs=args.sample_secs,
            run_leaks=args.check_leaks,
        )
        log_event(
            events_path,
            "snapshot_captured",
            {
                "tag": "final",
                "pid": proc.pid,
                "role": proc.role,
                "files": files,
            },
        )

    write_system_context(out_dir, start_dt, "end")
    log_event(
        events_path,
        "monitor_stop",
        {"ticks": tick, "elapsed_secs": round(time.monotonic() - start_mono, 2)},
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
