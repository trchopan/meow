# Soak Testing & Forensic Evidence Runbook

This runbook describes how to run generic long-running soak tests for `meow` and `Meow.app`, collect forensic evidence when sluggishness or resource growth occurs, and compare before/after fix runs.

All soak outputs are written under `local/soak/<run-id>/` (gitignored).

---

## Modes Overview

| Mode | Command | Typical Duration | Purpose |
| :--- | :--- | :--- | :--- |
| **1-Machine Quick Soak** | `make soak-quick` | ~2–3 min | Fast local/dev end-to-end soak covering `host <-> attach` forwarding, intermittent host drop/reconnect churn, `overlay-ui`, and `MeowApp` Swift lifecycle (`--no-inject`, isolated `MEOW_STATE_DIR`). |
| **1-Machine Long Soak** | `make soak-long` | ~30–40 min | Extended 1-machine soak for deeper trend/slope measurement without needing two awake machines. |
| **Real-Device Live Watcher** | `make soak-watch` | 8h–48h+ | Non-invasive monitor for a live `Meow.app` + child `meow` process tree on your Attach Mac (or Host Mac), resilient to intermittent host sleep/wake and disconnects. |

---

## 1. Running the 24h–48h Real-Device Live Watcher (Attach Mac)

Use this on your remote/attach Mac when your personal Host MacBook sleeps and wakes intermittently:

1. Build/install and open `Meow.app` in Attach mode as usual.
2. In Terminal, start the watcher before leaving the machine unattended:
   ```sh
   make soak-watch
   ```
   Or pass explicit duration/interval flags (e.g., 48 hours at 30s sampling, with final `leaks` check):
   ```sh
   sh ./scripts/soak/run-watch.sh --duration-secs 172800 --interval-secs 30 --check-leaks
   ```
   *(Tip: if you plan to inspect live soak files remotely over SSH on macOS, pass `--out-dir /tmp/meow-soak` to avoid macOS TCC `~/Documents` restrictions for `sshd`.)*
3. When you return (before restarting `Meow.app`):
   - Click the menu bar icon and note whether the popover or controls feel sluggish.
   - Press `Ctrl+C` in the watcher terminal **while `Meow.app` is still open** so `monitor.py` captures final `sample`, `vmmap`, `lsof`, and optional `leaks` snapshots before generating `summary.md`.

---

## 2. Running the 1-Machine End-to-End Soak (`host <-> attach` + `MeowApp`)

Safe on a single Mac (no real input injection, isolated temp state directory, automatic cleanup):

```sh
# Quick preset (~2-3 min)
make soak-quick

# Extended preset (~30-40 min)
make soak-long

# Custom durations or strict SLO gating (exits 1 on any SLO breach)
sh ./scripts/soak/run-soak.sh \
  --preset quick \
  --attach-secs 90 \
  --churn-cycles 5 \
  --overlay-secs 45 \
  --swift-ticks 5000 \
  --strict
```

The 1-machine runner executes four generic phases:
1. **Active `host <-> attach` forwarding**: isolated synthetic host + `meow attach --no-inject --probe-received`, monitored continuously.
2. **Intermittent host drop/reconnect churn**: alternates graceful `meow stop` and abrupt `SIGTERM` host drops to model a sleeping/waking Host MacBook and checks that `meow attach` disconnects cleanly.
3. **`overlay-ui` active/idle lifecycle**: drives synthetic status updates and idle transitions into `meow overlay-ui` while monitoring resource growth and leaks.
4. **Generic `MeowApp` Swift lifecycle soak**: runs `MEOW_RUN_SOAK=1 swift test --package-path macos --filter SoakTests` (skipped by default during `make test-app`).

---

## 3. Evidence Bundle Layout

Every run writes to `local/soak/<run-id>/`:

- `summary.md` & `summary.json`: post-warmup resource medians/p95/max/deltas, OLS growth slopes (`MB/hr`, `ports/hr`, `fds/hr`, `threads/hr`), forensic diffs, and SLO findings.
- `metrics.csv`: full time-series per PID (`rss_kb`, `phys_footprint_kb`, `cpu_pct`, `threads`, `mach_ports`, `open_fds`, `load_avg_1m`).
- `events.jsonl`: process discovery, exits, and anomaly triggers.
- `system_context_start.txt` & `system_context_end.txt`: macOS version, `memory_pressure`, and `pmset -g log` sleep/wake timeline.
- `snapshots/`:
  - `baseline_*`, `anomaly_*` (auto-captured if CPU, RSS, Mach ports, or FDs spike), and `final_*`:
  - `*.sample.txt`: live main-thread and worker call stacks (key evidence for UI sluggishness).
  - `*.vmmap.txt`: memory region breakdown (`MALLOC`, CoreAnimation/CG, ObjC/Swift, Mach).
  - `*.heap.txt`: `heap -s` top retained object classes (catches live retained growth that `leaks` does not flag).
  - `*.lsof.txt`: open sockets, pipes, and files (automatically diffed in `summary.md`).
  - `*.leaks.txt`: object leak report (when `--check-leaks` is enabled).

---

## 4. Comparing Before vs. After Fixes

Save the path to a baseline `summary.json`, apply fixes, re-run the soak, and pass `--compare`:

```sh
sh ./scripts/soak/run-soak.sh \
  --preset quick \
  --compare local/soak/soak-quick-BASELINE/summary.json \
  --strict
```

Or re-analyze an existing run directory directly:

```sh
python3 scripts/soak/analyze.py \
  --run-dir local/soak/<current-run> \
  --profile realtime \
  --compare local/soak/<baseline-run>/summary.json
```
