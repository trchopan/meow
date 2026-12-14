#!/usr/bin/env python3
"""Unit tests for scripts/soak/monitor.py and scripts/soak/analyze.py."""

import json
import sys
import tempfile
import unittest
from pathlib import Path

SOAK_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SOAK_DIR))

import analyze  # noqa: E402
import monitor  # noqa: E402


class MonitorParsingTests(unittest.TestCase):
    def test_parse_size_to_kb(self) -> None:
        self.assertEqual(monitor.parse_size_to_kb("1904K"), 1904)
        self.assertEqual(monitor.parse_size_to_kb("42M+"), 42 * 1024)
        self.assertEqual(monitor.parse_size_to_kb("1.5G-"), int(round(1.5 * 1024 * 1024)))
        self.assertIsNone(monitor.parse_size_to_kb("N/A"))

    def test_parse_count_field(self) -> None:
        self.assertEqual(monitor.parse_count_field("4/1"), 4)
        self.assertEqual(monitor.parse_count_field("22+"), 22)
        self.assertEqual(monitor.parse_count_field("18-"), 18)
        self.assertIsNone(monitor.parse_count_field("N/A"))

    def test_classify_meow_command(self) -> None:
        self.assertEqual(
            monitor.classify_meow_command("/Applications/Meow.app/Contents/MacOS/MeowApp"),
            "MeowApp",
        )
        self.assertEqual(
            monitor.classify_meow_command("/tmp/Meow.app/Contents/MacOS/meow attach id sec --side right"),
            "meow-attach",
        )
        self.assertEqual(
            monitor.classify_meow_command("./target/release/meow host"),
            "meow-host",
        )
        self.assertEqual(
            monitor.classify_meow_command("./target/release/meow overlay-ui --position top-right"),
            "meow-overlay-ui",
        )
        self.assertIsNone(monitor.classify_meow_command("python3 scripts/soak/monitor.py --discover-meow"))
        self.assertIsNone(monitor.classify_meow_command("cargo test"))

    def test_parse_top_output(self) -> None:
        sample = """Processes: 500 total
PID    %CPU MEM   #TH #PORTS
1234   1.5  42M+  6/1 128-
5678   0.0  1904K 2   22
"""
        parsed = monitor.parse_top_output(sample)
        self.assertEqual(parsed[1234].cpu_pct, 1.5)
        self.assertEqual(parsed[1234].phys_footprint_kb, 42 * 1024)
        self.assertEqual(parsed[1234].threads, 6)
        self.assertEqual(parsed[1234].mach_ports, 128)
        self.assertEqual(parsed[5678].phys_footprint_kb, 1904)


class AnalyzeTests(unittest.TestCase):
    def test_linear_slope_per_hour(self) -> None:
        xs = [0.0, 1800.0, 3600.0]
        ys = [10.0, 15.0, 20.0]
        self.assertAlmostEqual(analyze.linear_slope_per_hour(xs, ys), 10.0, places=3)

    def test_analyze_csv_and_slo_breach_and_compare(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            run_dir = Path(tmp) / "run1"
            run_dir.mkdir()
            (run_dir / "snapshots").mkdir()
            (run_dir / "metrics.csv").write_text(
                "\n".join(
                    [
                        "timestamp_iso,elapsed_secs,pid,ppid,role,rss_kb,vsz_kb,phys_footprint_kb,cpu_pct,threads,mach_ports,open_fds,load_avg_1m",
                        "2026-12-14T00:00:00Z,0.0,100,1,MeowApp,20480,100000,20480,0.5,4,100,12,1.0",
                        "2026-12-14T00:00:30Z,30.0,100,1,MeowApp,30720,100000,30720,0.5,4,250,15,1.0",
                        "2026-12-14T00:01:00Z,60.0,100,1,MeowApp,51200,100000,51200,0.5,4,420,20,1.0",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            # Observe mode returns 0
            rc_observe = analyze.main(["--run-dir", str(run_dir), "--profile", "fast"])
            self.assertEqual(rc_observe, 0)
            summary = json.loads((run_dir / "summary.json").read_text(encoding="utf-8"))
            self.assertGreaterEqual(len(summary["slo_breaches"]), 2)

            # Strict mode returns 1 on breaches
            rc_strict = analyze.main(
                ["--run-dir", str(run_dir), "--profile", "fast", "--strict"]
            )
            self.assertEqual(rc_strict, 1)

            # Compare mode renders diff table
            rc_cmp = analyze.main(
                [
                    "--run-dir",
                    str(run_dir),
                    "--profile",
                    "fast",
                    "--compare",
                    str(run_dir / "summary.json"),
                ]
            )
            self.assertEqual(rc_cmp, 0)
            md = (run_dir / "summary.md").read_text(encoding="utf-8")
            self.assertIn("## Comparison vs. Baseline", md)


if __name__ == "__main__":
    unittest.main()
