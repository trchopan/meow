#!/usr/bin/env python3
"""Generic soak evidence analyzer, forensic differ, and SLO evaluator for Meow."""

from __future__ import annotations

import argparse
import csv
import json
import math
import re
import statistics
import sys
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple


DEFAULT_SLOS = {
    "fast": {
        "max_mem_delta_mb": 10.0,
        "max_cpu_median_pct": 15.0,
        "max_ports_delta": 100,
        "max_fds_delta": 20,
        "max_threads_delta": 8,
        "max_leaks": 0,
        "max_swift_refresh_p99_ms": 20.0,
        "max_swift_notifs_per_tick": 0.1,
    },
    "realtime": {
        "max_mem_slope_mb_per_hr": 1.0,
        "max_mem_delta_mb": 50.0,
        "max_cpu_median_pct": 2.0,
        "max_ports_delta": 100,
        "max_ports_slope_per_hr": 5.0,
        "max_fds_delta": 15,
        "max_threads_delta": 6,
        "max_leaks": 0,
    },
}


def percentile(values: Sequence[float], pct: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    idx = (len(ordered) - 1) * (pct / 100.0)
    lo = math.floor(idx)
    hi = math.ceil(idx)
    if lo == hi:
        return float(ordered[lo])
    frac = idx - lo
    return float(ordered[lo] * (1.0 - frac) + ordered[hi] * frac)


def linear_slope_per_hour(xs_secs: Sequence[float], ys: Sequence[float]) -> float:
    """Compute OLS linear regression slope converted to units per hour."""
    n = len(xs_secs)
    if n < 2:
        return 0.0
    mean_x = sum(xs_secs) / n
    mean_y = sum(ys) / n
    denom = sum((x - mean_x) ** 2 for x in xs_secs)
    if denom <= 1e-12:
        return 0.0
    numer = sum((x - mean_x) * (y - mean_y) for x, y in zip(xs_secs, ys))
    slope_per_sec = numer / denom
    return slope_per_sec * 3600.0


def summarize_series(xs_secs: Sequence[float], ys: Sequence[float]) -> Dict[str, float]:
    if not ys:
        return {
            "start": 0.0,
            "end": 0.0,
            "delta": 0.0,
            "median": 0.0,
            "p95": 0.0,
            "max": 0.0,
            "slope_per_hr": 0.0,
            "early_median": 0.0,
            "late_median": 0.0,
        }
    q = max(1, len(ys) // 4)
    return {
        "start": round(float(ys[0]), 3),
        "end": round(float(ys[-1]), 3),
        "delta": round(float(ys[-1] - ys[0]), 3),
        "median": round(float(statistics.median(ys)), 3),
        "p95": round(percentile(ys, 95.0), 3),
        "max": round(float(max(ys)), 3),
        "slope_per_hr": round(linear_slope_per_hour(xs_secs, ys), 3),
        "early_median": round(float(statistics.median(ys[:q])), 3),
        "late_median": round(float(statistics.median(ys[-q:])), 3),
    }


def load_metrics_csv(csv_path: Path) -> List[Dict[str, Any]]:
    if not csv_path.exists():
        return []
    rows: List[Dict[str, Any]] = []
    with csv_path.open("r", encoding="utf-8", newline="") as fh:
        reader = csv.DictReader(fh)
        for raw in reader:
            try:
                rows.append(
                    {
                        "timestamp_iso": raw["timestamp_iso"],
                        "elapsed_secs": float(raw["elapsed_secs"]),
                        "pid": int(raw["pid"]),
                        "ppid": int(raw["ppid"]),
                        "role": raw["role"],
                        "rss_mb": int(raw["rss_kb"]) / 1024.0,
                        "vsz_mb": int(raw["vsz_kb"]) / 1024.0,
                        "phys_footprint_mb": int(raw["phys_footprint_kb"]) / 1024.0,
                        "cpu_pct": float(raw["cpu_pct"]),
                        "threads": int(raw["threads"]),
                        "mach_ports": int(raw["mach_ports"]),
                        "open_fds": int(raw["open_fds"]),
                        "load_avg_1m": float(raw["load_avg_1m"]),
                    }
                )
            except (KeyError, ValueError):
                continue
    return rows


def parse_lsof_types(path: Path) -> Counter:
    counts: Counter = Counter()
    if not path.exists():
        return counts
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    for line in lines[1:]:
        parts = line.split()
        if len(parts) >= 5:
            counts[parts[4]] += 1
    return counts


def parse_vmmap_summary(path: Path) -> Dict[str, float]:
    """Extract REGION TYPE -> DIRTY + SWAPPED (or RESIDENT) MB from vmmap --summary."""
    regions: Dict[str, float] = {}
    if not path.exists():
        return regions
    in_table = False
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        if line.strip().startswith("REGION TYPE"):
            in_table = True
            continue
        if in_table:
            if line.strip().startswith("===") or line.strip().startswith("TOTAL"):
                if line.strip().startswith("TOTAL"):
                    break
                continue
            match = re.match(
                r"^([A-Za-z0-9 _/\-\(\)\.]+?)\s+([0-9\.]+[BKMGT]?)\s+([0-9\.]+[BKMGT]?)\s+([0-9\.]+[BKMGT]?)",
                line.strip(),
            )
            if not match:
                continue
            region_name = match.group(1).strip()
            resident_mb = _parse_vmmap_size_mb(match.group(3))
            dirty_mb = _parse_vmmap_size_mb(match.group(4))
            val = dirty_mb if dirty_mb is not None else (resident_mb or 0.0)
            regions[region_name] = regions.get(region_name, 0.0) + val
    return regions


def _parse_vmmap_size_mb(token: str) -> Optional[float]:
    match = re.fullmatch(r"([0-9]+(?:\.[0-9]+)?)([BKMGT]?)", token.strip(), re.IGNORECASE)
    if not match:
        return None
    val = float(match.group(1))
    unit = match.group(2).upper()
    factors = {
        "": 1.0 / (1024.0 * 1024.0),
        "B": 1.0 / (1024.0 * 1024.0),
        "K": 1.0 / 1024.0,
        "M": 1.0,
        "G": 1024.0,
        "T": 1024.0 * 1024.0,
    }
    return val * factors[unit]


def parse_leaks_count(path: Path) -> Optional[int]:
    if not path.exists():
        return None
    text = path.read_text(encoding="utf-8", errors="replace")
    match = re.search(r"(\d+)\s+leaks?\s+for\s+(\d+)\s+total\s+leaked\s+bytes", text)
    if match:
        return int(match.group(1))
    return None


def analyze_snapshots(snapshots_dir: Path) -> Dict[str, Any]:
    if not snapshots_dir.exists():
        return {"fd_diffs": {}, "vmmap_top_growth_mb": {}, "leaks": {}, "anomaly_files": []}

    by_role_pid: Dict[str, Dict[str, Path]] = defaultdict(dict)
    leaks_summary: Dict[str, int] = {}
    anomaly_files: List[str] = []

    for path in sorted(snapshots_dir.iterdir()):
        name = path.name
        if name.startswith("anomaly_"):
            anomaly_files.append(name)
        m = re.match(r"^(baseline|final)_(.+?)_(\d+)_\d+_\d+\.(lsof|vmmap|leaks)\.txt$", name)
        if not m:
            continue
        tag, role, pid, kind = m.groups()
        key = f"{role}({pid})"
        by_role_pid[key][f"{tag}_{kind}"] = path
        if kind == "leaks":
            count = parse_leaks_count(path)
            if count is not None:
                leaks_summary[key] = count

    fd_diffs: Dict[str, Dict[str, int]] = {}
    vmmap_growth: Dict[str, List[Tuple[str, float]]] = {}
    for key, files in sorted(by_role_pid.items()):
        if "baseline_lsof" in files and "final_lsof" in files:
            b_counts = parse_lsof_types(files["baseline_lsof"])
            f_counts = parse_lsof_types(files["final_lsof"])
            delta = {
                t: f_counts[t] - b_counts[t]
                for t in set(b_counts) | set(f_counts)
                if f_counts[t] - b_counts[t] != 0
            }
            if delta:
                fd_diffs[key] = delta
        if "baseline_vmmap" in files and "final_vmmap" in files:
            b_regions = parse_vmmap_summary(files["baseline_vmmap"])
            f_regions = parse_vmmap_summary(files["final_vmmap"])
            deltas = [
                (r, round(f_regions.get(r, 0.0) - b_regions.get(r, 0.0), 2))
                for r in set(b_regions) | set(f_regions)
            ]
            growing = sorted(
                [(r, d) for r, d in deltas if d >= 0.25],
                key=lambda item: item[1],
                reverse=True,
            )[:5]
            if growing:
                vmmap_growth[key] = growing

    return {
        "fd_diffs": fd_diffs,
        "vmmap_top_growth_mb": vmmap_growth,
        "leaks": leaks_summary,
        "anomaly_files": anomaly_files,
    }


def analyze_roles(
    rows: Sequence[Dict[str, Any]],
    warmup_fraction: float = 0.10,
    max_warmup_secs: float = 300.0,
) -> Dict[str, Any]:
    grouped: Dict[str, List[Dict[str, Any]]] = defaultdict(list)
    for row in rows:
        grouped[row["role"]].append(row)

    roles_summary: Dict[str, Any] = {}
    for role, r_rows in sorted(grouped.items()):
        r_rows.sort(key=lambda r: r["elapsed_secs"])
        pids = sorted({r["pid"] for r in r_rows})
        total_span = (
            r_rows[-1]["elapsed_secs"] - r_rows[0]["elapsed_secs"] if len(r_rows) > 1 else 0.0
        )
        warmup_secs = min(max_warmup_secs, total_span * warmup_fraction)
        cutoff = r_rows[0]["elapsed_secs"] + warmup_secs
        steady = [r for r in r_rows if r["elapsed_secs"] >= cutoff]
        if len(steady) < 2:
            steady = r_rows

        xs = [r["elapsed_secs"] for r in steady]
        roles_summary[role] = {
            "samples_total": len(r_rows),
            "samples_post_warmup": len(steady),
            "duration_secs": round(total_span, 2),
            "unique_pids": len(pids),
            "pids": pids,
            "rss_mb": summarize_series(xs, [r["rss_mb"] for r in steady]),
            "phys_footprint_mb": summarize_series(xs, [r["phys_footprint_mb"] for r in steady]),
            "cpu_pct": summarize_series(xs, [r["cpu_pct"] for r in steady]),
            "threads": summarize_series(xs, [float(r["threads"]) for r in steady]),
            "mach_ports": summarize_series(xs, [float(r["mach_ports"]) for r in steady]),
            "open_fds": summarize_series(xs, [float(r["open_fds"]) for r in steady]),
        }
    return roles_summary


def evaluate_slos(
    profile: str,
    roles: Dict[str, Any],
    snapshots: Dict[str, Any],
    swift_report: Optional[Dict[str, Any]],
) -> List[Dict[str, Any]]:
    cfg = DEFAULT_SLOS.get(profile, DEFAULT_SLOS["fast"])
    findings: List[Dict[str, Any]] = []

    for role, stats in roles.items():
        mem = stats["phys_footprint_mb"]
        if mem["delta"] > cfg["max_mem_delta_mb"]:
            findings.append(
                {
                    "scope": role,
                    "metric": "phys_footprint_mb.delta",
                    "observed": mem["delta"],
                    "threshold": cfg["max_mem_delta_mb"],
                    "status": "BREACH",
                }
            )
        if "max_mem_slope_mb_per_hr" in cfg and stats["duration_secs"] >= 600:
            if mem["slope_per_hr"] > cfg["max_mem_slope_mb_per_hr"]:
                findings.append(
                    {
                        "scope": role,
                        "metric": "phys_footprint_mb.slope_per_hr",
                        "observed": mem["slope_per_hr"],
                        "threshold": cfg["max_mem_slope_mb_per_hr"],
                        "status": "BREACH",
                    }
                )
        if stats["cpu_pct"]["median"] > cfg["max_cpu_median_pct"]:
            findings.append(
                {
                    "scope": role,
                    "metric": "cpu_pct.median",
                    "observed": stats["cpu_pct"]["median"],
                    "threshold": cfg["max_cpu_median_pct"],
                    "status": "BREACH",
                }
            )
        if stats["mach_ports"]["delta"] > cfg["max_ports_delta"]:
            findings.append(
                {
                    "scope": role,
                    "metric": "mach_ports.delta",
                    "observed": stats["mach_ports"]["delta"],
                    "threshold": cfg["max_ports_delta"],
                    "status": "BREACH",
                }
            )
        if stats["open_fds"]["delta"] > cfg["max_fds_delta"]:
            findings.append(
                {
                    "scope": role,
                    "metric": "open_fds.delta",
                    "observed": stats["open_fds"]["delta"],
                    "threshold": cfg["max_fds_delta"],
                    "status": "BREACH",
                }
            )
        if stats["threads"]["delta"] > cfg["max_threads_delta"]:
            findings.append(
                {
                    "scope": role,
                    "metric": "threads.delta",
                    "observed": stats["threads"]["delta"],
                    "threshold": cfg["max_threads_delta"],
                    "status": "BREACH",
                }
            )

    for key, leak_count in snapshots.get("leaks", {}).items():
        if leak_count > cfg["max_leaks"]:
            findings.append(
                {
                    "scope": key,
                    "metric": "leaks.count",
                    "observed": leak_count,
                    "threshold": cfg["max_leaks"],
                    "status": "BREACH",
                }
            )

    if swift_report and profile == "fast":
        lifecycle = swift_report.get("sustained_lifecycle", {})
        if lifecycle:
            p99 = lifecycle.get("refresh_latency_ms_p99", 0.0)
            if p99 > cfg["max_swift_refresh_p99_ms"]:
                findings.append(
                    {
                        "scope": "MeowApp(SwiftTest)",
                        "metric": "refresh_latency_ms_p99",
                        "observed": p99,
                        "threshold": cfg["max_swift_refresh_p99_ms"],
                        "status": "BREACH",
                    }
                )
            notifs_per_tick = lifecycle.get("notifications_per_tick", 0.0)
            if notifs_per_tick > cfg["max_swift_notifs_per_tick"]:
                findings.append(
                    {
                        "scope": "MeowApp(SwiftTest)",
                        "metric": "notifications_per_tick",
                        "observed": notifs_per_tick,
                        "threshold": cfg["max_swift_notifs_per_tick"],
                        "status": "BREACH",
                    }
                )
        churn = swift_report.get("process_churn", {})
        if churn:
            eof_cpu = churn.get("eof_window_cpu_secs", 0.0)
            if eof_cpu > 0.5:
                findings.append(
                    {
                        "scope": "ProcessController(SwiftTest)",
                        "metric": "eof_window_cpu_secs",
                        "observed": eof_cpu,
                        "threshold": 0.5,
                        "status": "BREACH",
                    }
                )

    return findings


def render_markdown(
    summary: Dict[str, Any], baseline: Optional[Dict[str, Any]] = None
) -> str:
    lines: List[str] = []
    lines.append(f"# Meow Soak Report (`{summary['profile']}`)")
    lines.append("")
    lines.append(f"- **Run directory**: `{summary['run_dir']}`")
    lines.append(f"- **Total CSV samples**: {summary['total_samples']}")
    breach_count = len(summary["slo_breaches"])
    slo_status = "PASS (0 breaches)" if breach_count == 0 else f"BREACH ({breach_count} finding(s))"
    lines.append(f"- **SLO status**: {slo_status}")
    lines.append("")

    if summary["roles"]:
        lines.append("## Process Resource Summary (Post-Warmup)")
        lines.append("")
        lines.append(
            "| Role | PIDs | Duration (s) | Footprint Start→End (Δ MB) | Slope (MB/hr) | CPU med / p95 (%) | Threads (Δ) | Mach Ports (Δ) | Open FDs (Δ) |"
        )
        lines.append(
            "| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |"
        )
        for role, st in summary["roles"].items():
            fp = st["phys_footprint_mb"]
            cpu = st["cpu_pct"]
            th = st["threads"]
            pt = st["mach_ports"]
            fd = st["open_fds"]
            lines.append(
                f"| `{role}` | {st['unique_pids']} | {st['duration_secs']:.0f} | "
                f"{fp['start']:.1f}→{fp['end']:.1f} ({fp['delta']:+.1f}) | {fp['slope_per_hr']:+.2f} | "
                f"{cpu['median']:.1f} / {cpu['p95']:.1f} | {th['end']:.0f} ({th['delta']:+.0f}) | "
                f"{pt['end']:.0f} ({pt['delta']:+.0f}) | {fd['end']:.0f} ({fd['delta']:+.0f}) |"
            )
        lines.append("")

    if summary.get("swift_report"):
        lines.append("## MeowApp Swift Lifecycle Soak")
        lines.append("")
        for section, metrics in summary["swift_report"].items():
            lines.append(f"### `{section}`")
            for k, v in sorted(metrics.items()):
                lines.append(f"- **{k}**: `{v}`")
            lines.append("")

    if summary.get("probe_summary"):
        lines.append("## Attach Probe Summary")
        lines.append("")
        for k, v in sorted(summary["probe_summary"].items()):
            lines.append(f"- **{k}**: `{v}`")
        lines.append("")

    if summary.get("churn_summary"):
        lines.append("## Intermittent Host Drop / Reconnect Churn")
        lines.append("")
        for k, v in sorted(summary["churn_summary"].items()):
            lines.append(f"- **{k}**: `{v}`")
        lines.append("")

    snaps = summary.get("snapshots", {})
    if snaps.get("leaks") or snaps.get("fd_diffs") or snaps.get("vmmap_top_growth_mb") or snaps.get("anomaly_files"):
        lines.append("## Forensic Snapshot Highlights")
        lines.append("")
        if snaps.get("leaks"):
            lines.append("- **Leaks check**: " + ", ".join(f"`{k}`={v}" for k, v in snaps["leaks"].items()))
        if snaps.get("fd_diffs"):
            for k, diff in snaps["fd_diffs"].items():
                lines.append(f"- **FD diff `{k}`**: `{diff}`")
        if snaps.get("vmmap_top_growth_mb"):
            for k, items in snaps["vmmap_top_growth_mb"].items():
                formatted = ", ".join(f"{r} ({d:+.2f} MB)" for r, d in items)
                lines.append(f"- **Top vmmap growth `{k}`**: {formatted}")
        if snaps.get("anomaly_files"):
            lines.append(f"- **Anomaly captures**: {len(snaps['anomaly_files'])} file(s) in `snapshots/`")
        lines.append("")

    if summary["slo_breaches"]:
        lines.append("## SLO Findings")
        lines.append("")
        lines.append("| Scope | Metric | Observed | Threshold |")
        lines.append("| :--- | :--- | :---: | :---: |")
        for b in summary["slo_breaches"]:
            lines.append(
                f"| `{b['scope']}` | `{b['metric']}` | `{b['observed']}` | `<= {b['threshold']}` |"
            )
        lines.append("")

    if baseline is not None:
        lines.append("## Comparison vs. Baseline")
        lines.append("")
        lines.append("| Role | Metric | Baseline | Current | Delta |")
        lines.append("| :--- | :--- | :---: | :---: | :---: |")
        all_roles = sorted(set(baseline.get("roles", {})) | set(summary.get("roles", {})))
        for role in all_roles:
            b_role = baseline.get("roles", {}).get(role)
            c_role = summary.get("roles", {}).get(role)
            if not b_role or not c_role:
                continue
            for metric_key, sub_key in [
                ("phys_footprint_mb", "delta"),
                ("phys_footprint_mb", "slope_per_hr"),
                ("cpu_pct", "median"),
                ("mach_ports", "delta"),
                ("open_fds", "delta"),
            ]:
                bv = b_role[metric_key][sub_key]
                cv = c_role[metric_key][sub_key]
                lines.append(
                    f"| `{role}` | `{metric_key}.{sub_key}` | {bv} | {cv} | {cv - bv:+.3f} |"
                )
        lines.append("")

    return "\n".join(lines).rstrip() + "\n"


def parse_probe_log(path: Path) -> Optional[Dict[str, str]]:
    if not path.exists():
        return None
    text = path.read_text(encoding="utf-8", errors="replace")
    parsed: Dict[str, str] = {}
    in_summary = False
    for line in text.splitlines():
        if line.strip() == "client probe summary:":
            in_summary = True
            continue
        if not in_summary:
            continue
        for token in line.split():
            if "=" in token:
                k, v = token.split("=", 1)
                parsed[k] = v.rstrip(",)")
    return parsed or None


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Analyze Meow soak metrics, forensic snapshots, and SLOs."
    )
    parser.add_argument("--run-dir", required=True, help="Soak run directory containing metrics.csv")
    parser.add_argument(
        "--profile",
        choices=["fast", "realtime"],
        default="realtime",
        help="SLO threshold profile (default: realtime)",
    )
    parser.add_argument(
        "--swift-json",
        help="Optional path to Swift SoakTests JSON output",
    )
    parser.add_argument(
        "--probe-log",
        help="Optional path to attach probe stdout log",
    )
    parser.add_argument(
        "--churn-json",
        help="Optional path to host drop/reconnect churn JSON summary",
    )
    parser.add_argument(
        "--compare",
        help="Optional baseline summary.json for before/after comparison",
    )
    parser.add_argument(
        "--strict",
        action="store_true",
        help="Exit with code 1 if any SLO breach is detected",
    )
    args = parser.parse_args(argv)

    run_dir = Path(args.run_dir)
    rows = load_metrics_csv(run_dir / "metrics.csv")
    roles = analyze_roles(rows)
    snapshots = analyze_snapshots(run_dir / "snapshots")

    swift_report = None
    if args.swift_json and Path(args.swift_json).exists():
        swift_report = json.loads(Path(args.swift_json).read_text(encoding="utf-8"))

    probe_summary = parse_probe_log(Path(args.probe_log)) if args.probe_log else None

    churn_summary = None
    if args.churn_json and Path(args.churn_json).exists():
        churn_summary = json.loads(Path(args.churn_json).read_text(encoding="utf-8"))

    breaches = evaluate_slos(args.profile, roles, snapshots, swift_report)

    summary = {
        "profile": args.profile,
        "run_dir": str(run_dir),
        "total_samples": len(rows),
        "roles": roles,
        "snapshots": snapshots,
        "swift_report": swift_report,
        "probe_summary": probe_summary,
        "churn_summary": churn_summary,
        "slo_breaches": breaches,
    }

    baseline = None
    if args.compare and Path(args.compare).exists():
        baseline = json.loads(Path(args.compare).read_text(encoding="utf-8"))

    (run_dir / "summary.json").write_text(
        json.dumps(summary, indent=2) + "\n", encoding="utf-8"
    )
    md = render_markdown(summary, baseline=baseline)
    (run_dir / "summary.md").write_text(md, encoding="utf-8")
    print(md, end="")

    if args.strict and breaches:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
