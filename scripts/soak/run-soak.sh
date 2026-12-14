#!/bin/sh
set -eu

# Generic 1-machine end-to-end soak runner for Meow (host <-> attach + overlay-ui + MeowApp).
# Safe by design: always runs with isolated temporary MEOW_STATE_DIR and --no-inject.

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
PRESET="quick"
ATTACH_SECS=""
CHURN_CYCLES=""
CHURN_HOLD_SECS=""
OVERLAY_SECS=""
SWIFT_TICKS=""
INTERVAL_SECS=""
COMPARE_PATH=""
STRICT_FLAG=""
SKIP_SWIFT=0
SKIP_OVERLAY=0
CHECK_LEAKS=1

while [ "$#" -gt 0 ]; do
    case "$1" in
        --preset)
            PRESET="$2"
            shift 2
            ;;
        --attach-secs)
            ATTACH_SECS="$2"
            shift 2
            ;;
        --churn-cycles)
            CHURN_CYCLES="$2"
            shift 2
            ;;
        --churn-hold-secs)
            CHURN_HOLD_SECS="$2"
            shift 2
            ;;
        --overlay-secs)
            OVERLAY_SECS="$2"
            shift 2
            ;;
        --swift-ticks)
            SWIFT_TICKS="$2"
            shift 2
            ;;
        --interval-secs)
            INTERVAL_SECS="$2"
            shift 2
            ;;
        --compare)
            COMPARE_PATH="$2"
            shift 2
            ;;
        --strict)
            STRICT_FLAG="--strict"
            shift
            ;;
        --skip-swift)
            SKIP_SWIFT=1
            shift
            ;;
        --skip-overlay)
            SKIP_OVERLAY=1
            shift
            ;;
        --no-leaks)
            CHECK_LEAKS=0
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: run-soak.sh [options]

Options:
  --preset quick|long       Preset durations (default: quick)
  --attach-secs N           Active host<->attach soak duration in seconds
  --churn-cycles N          Number of intermittent host drop/reconnect cycles
  --churn-hold-secs N       Hold duration per churn cycle in seconds
  --overlay-secs N          overlay-ui active/idle soak duration in seconds
  --swift-ticks N           MeowApp Swift lifecycle iteration count
  --interval-secs N         Resource sampling interval in seconds
  --compare PATH            Baseline summary.json to compare against
  --strict                  Exit non-zero if any SLO breaches
  --skip-swift              Skip Swift MeowApp lifecycle soak phase
  --skip-overlay            Skip overlay-ui soak phase
  --no-leaks                Skip `leaks` check at snapshot teardown
EOF
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

case "$PRESET" in
    quick)
        ATTACH_SECS="${ATTACH_SECS:-45}"
        CHURN_CYCLES="${CHURN_CYCLES:-3}"
        CHURN_HOLD_SECS="${CHURN_HOLD_SECS:-6}"
        OVERLAY_SECS="${OVERLAY_SECS:-25}"
        SWIFT_TICKS="${SWIFT_TICKS:-3000}"
        INTERVAL_SECS="${INTERVAL_SECS:-2}"
        ;;
    long)
        ATTACH_SECS="${ATTACH_SECS:-1200}"
        CHURN_CYCLES="${CHURN_CYCLES:-12}"
        CHURN_HOLD_SECS="${CHURN_HOLD_SECS:-30}"
        OVERLAY_SECS="${OVERLAY_SECS:-300}"
        SWIFT_TICKS="${SWIFT_TICKS:-30000}"
        INTERVAL_SECS="${INTERVAL_SECS:-10}"
        ;;
    *)
        echo "error: unsupported preset '$PRESET' (expected quick or long)" >&2
        exit 2
        ;;
esac

TS="$(date +%Y%m%d_%H%M%S)"
OUT_DIR="${SOAK_OUT_DIR:-$ROOT_DIR/local/soak/soak-${PRESET}-${TS}}"
mkdir -p "$OUT_DIR"

# Resolve or build meow CLI binary
if [ -n "${MEOW_BIN:-}" ] && [ -x "$MEOW_BIN" ]; then
    BIN="$MEOW_BIN"
elif [ -x "$ROOT_DIR/target/release/meow" ]; then
    BIN="$ROOT_DIR/target/release/meow"
elif [ -x "$ROOT_DIR/target/debug/meow" ]; then
    BIN="$ROOT_DIR/target/debug/meow"
else
    echo "[soak] building meow binary..."
    (cd "$ROOT_DIR" && cargo build)
    BIN="$ROOT_DIR/target/debug/meow"
fi

ACTIVE_PIDS=""
TEMP_DIRS=""

cleanup() {
    for p in $ACTIVE_PIDS; do
        if kill -0 "$p" 2>/dev/null; then
            kill "$p" 2>/dev/null || true
            sleep 0.2
            kill -9 "$p" 2>/dev/null || true
        fi
    done
    for d in $TEMP_DIRS; do
        [ -d "$d" ] && rm -rf "$d" || true
    done
}
trap cleanup EXIT INT TERM

wait_for_host_ready() {
    log_file="$1"
    deadline=$(( $(date +%s) + 15 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if grep -q "^Host endpoint id: " "$log_file" 2>/dev/null \
           && grep -q "^Session secret: " "$log_file" 2>/dev/null; then
            return 0
        fi
        sleep 0.2
    done
    return 1
}

stop_isolated_host() {
    state_dir="$1"
    host_pid="$2"
    MEOW_STATE_DIR="$state_dir" "$BIN" stop >/dev/null 2>&1 || true
    deadline=$(( $(date +%s) + 5 ))
    while kill -0 "$host_pid" 2>/dev/null && [ "$(date +%s)" -lt "$deadline" ]; do
        sleep 0.2
    done
    if kill -0 "$host_pid" 2>/dev/null; then
        kill "$host_pid" 2>/dev/null || true
        sleep 0.3
        kill -9 "$host_pid" 2>/dev/null || true
    fi
    wait "$host_pid" 2>/dev/null || true
}

LEAKS_ARG=""
if [ "$CHECK_LEAKS" -eq 1 ]; then
    LEAKS_ARG="--check-leaks"
fi

echo "================================================================"
echo "[soak] preset=$PRESET out_dir=$OUT_DIR"
echo "[soak] binary=$BIN"
echo "[soak] attach=${ATTACH_SECS}s churn=${CHURN_CYCLES}x${CHURN_HOLD_SECS}s overlay=${OVERLAY_SECS}s swift_ticks=${SWIFT_TICKS}"
echo "================================================================"

# -----------------------------------------------------------------
# Phase 1: Active host <-> attach forwarding soak (--no-inject)
# -----------------------------------------------------------------
echo ""
echo "[soak] Phase 1/4: Active host <-> attach forwarding (${ATTACH_SECS}s)..."
P1_STATE="$(mktemp -d "${TMPDIR:-/tmp}/meow-soak-p1.XXXXXX")"
TEMP_DIRS="$TEMP_DIRS $P1_STATE"
P1_HOST_LOG="$OUT_DIR/phase1_host.log"
P1_ATTACH_LOG="$OUT_DIR/phase1_attach_probe.log"

MEOW_STATE_DIR="$P1_STATE" MEOW_DEV_SMOKE=1 MEOW_DEV_SIDE=right \
    "$BIN" host >"$P1_HOST_LOG" 2>&1 &
P1_HOST_PID=$!
ACTIVE_PIDS="$ACTIVE_PIDS $P1_HOST_PID"

if ! wait_for_host_ready "$P1_HOST_LOG"; then
    echo "error: phase 1 host failed to become ready (see $P1_HOST_LOG)" >&2
    exit 1
fi

P1_HOST_ID="$(awk -F': ' '/^Host endpoint id: / {print $2; exit}' "$P1_HOST_LOG")"
P1_SECRET="$(awk -F': ' '/^Session secret: / {print $2; exit}' "$P1_HOST_LOG")"

MEOW_STATE_DIR="$P1_STATE" \
    "$BIN" attach "$P1_HOST_ID" "$P1_SECRET" \
    --side right \
    --no-inject \
    --probe-received \
    --probe-summary-only \
    --probe-duration-secs "$ATTACH_SECS" \
    >"$P1_ATTACH_LOG" 2>&1 &
P1_ATTACH_PID=$!
ACTIVE_PIDS="$ACTIVE_PIDS $P1_ATTACH_PID"

# Monitor both host and attach until attach finishes its probe duration
python3 "$ROOT_DIR/scripts/soak/monitor.py" \
    --out-dir "$OUT_DIR" \
    --pid "$P1_HOST_PID:meow-host" \
    --pid "$P1_ATTACH_PID:meow-attach" \
    --interval-secs "$INTERVAL_SECS" \
    --duration-secs "$((ATTACH_SECS + 15))" \
    --baseline-after-secs 3 \
    $LEAKS_ARG \
    --exit-when-gone &
P1_MON_PID=$!
ACTIVE_PIDS="$ACTIVE_PIDS $P1_MON_PID"

ATTACH_RC=0
wait "$P1_ATTACH_PID" || ATTACH_RC=$?
# Stop monitor gracefully so it takes final snapshots while host is still alive
kill -INT "$P1_MON_PID" 2>/dev/null || true
wait "$P1_MON_PID" 2>/dev/null || true

stop_isolated_host "$P1_STATE" "$P1_HOST_PID"

if [ "$ATTACH_RC" -ne 0 ]; then
    echo "[soak] warning: phase 1 attach exited with status $ATTACH_RC (see $P1_ATTACH_LOG)" >&2
fi

# -----------------------------------------------------------------
# Phase 2: Intermittent host drop / reconnect churn (models host sleep/wake)
# -----------------------------------------------------------------
echo ""
echo "[soak] Phase 2/4: Intermittent host drop / reconnect churn (${CHURN_CYCLES} cycles)..."
CHURN_JSON="$OUT_DIR/churn_summary.json"
python3 - "$BIN" "$CHURN_CYCLES" "$CHURN_HOLD_SECS" "$CHURN_JSON" "$OUT_DIR" <<'PYEOF'
import json, os, shutil, signal, subprocess, sys, tempfile, time
from pathlib import Path

bin_path = sys.argv[1]
cycles = int(sys.argv[2])
hold_secs = float(sys.argv[3])
out_json = Path(sys.argv[4])
out_dir = Path(sys.argv[5])

state_dir = Path(tempfile.mkdtemp(prefix="meow-soak-churn-"))
connected = 0
clean_disconnects = 0
stuck_after_drop = 0
connect_latencies_ms = []
disconnect_latencies_ms = []

try:
    for idx in range(1, cycles + 1):
        host_log = out_dir / f"phase2_churn_host_{idx}.log"
        attach_log = out_dir / f"phase2_churn_attach_{idx}.log"
        env = os.environ.copy()
        env["MEOW_STATE_DIR"] = str(state_dir)
        host_env = env.copy()
        host_env["MEOW_DEV_SMOKE"] = "1"
        host_env["MEOW_DEV_SIDE"] = "right"

        with host_log.open("w") as hf:
            host_proc = subprocess.Popen([bin_path, "host"], env=host_env, stdout=hf, stderr=subprocess.STDOUT)

        host_id = secret = None
        deadline = time.monotonic() + 15.0
        while time.monotonic() < deadline:
            text = host_log.read_text(errors="replace")
            for line in text.splitlines():
                if line.startswith("Host endpoint id: "):
                    host_id = line.split(": ", 1)[1].strip()
                elif line.startswith("Session secret: "):
                    secret = line.split(": ", 1)[1].strip()
            if host_id and secret:
                break
            time.sleep(0.15)

        if not host_id or not secret:
            host_proc.kill()
            host_proc.wait()
            print(f"[soak] churn cycle {idx}/{cycles}: host failed to start", flush=True)
            continue

        t0 = time.monotonic()
        with attach_log.open("w") as af:
            attach_proc = subprocess.Popen(
                [bin_path, "attach", host_id, secret, "--side", "right", "--no-inject"],
                env=env,
                stdout=af,
                stderr=subprocess.STDOUT,
            )

        attached = False
        conn_deadline = time.monotonic() + 15.0
        while time.monotonic() < conn_deadline:
            if "Attached to host as" in attach_log.read_text(errors="replace"):
                attached = True
                connected += 1
                connect_latencies_ms.append(round((time.monotonic() - t0) * 1000.0, 1))
                break
            if attach_proc.poll() is not None:
                break
            time.sleep(0.1)

        if attached:
            time.sleep(hold_secs)

        # Alternate graceful stop and abrupt SIGTERM (simulating sleep/network drop)
        drop_t0 = time.monotonic()
        if idx % 2 == 1:
            subprocess.run([bin_path, "stop"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
        else:
            host_proc.send_signal(signal.SIGTERM)
        try:
            host_proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            host_proc.kill()
            host_proc.wait()

        # Verify attach detects the host drop cleanly
        try:
            attach_proc.wait(timeout=10)
            clean_disconnects += 1
            disconnect_latencies_ms.append(round((time.monotonic() - drop_t0) * 1000.0, 1))
            status = f"clean_exit(rc={attach_proc.returncode})"
        except subprocess.TimeoutExpired:
            stuck_after_drop += 1
            attach_proc.kill()
            attach_proc.wait()
            status = "stuck_killed"

        print(f"[soak] churn cycle {idx}/{cycles}: attached={attached} drop={status}", flush=True)
finally:
    shutil.rmtree(state_dir, ignore_errors=True)

summary = {
    "cycles_attempted": cycles,
    "cycles_connected": connected,
    "clean_disconnects": clean_disconnects,
    "stuck_after_drop": stuck_after_drop,
    "connect_latency_ms_max": max(connect_latencies_ms) if connect_latencies_ms else 0.0,
    "disconnect_latency_ms_max": max(disconnect_latencies_ms) if disconnect_latencies_ms else 0.0,
}
out_json.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
PYEOF

# -----------------------------------------------------------------
# Phase 3: overlay-ui active/idle lifecycle soak
# -----------------------------------------------------------------
if [ "$SKIP_OVERLAY" -eq 0 ] && [ "$OVERLAY_SECS" -gt 0 ]; then
    echo ""
    echo "[soak] Phase 3/4: overlay-ui active/idle lifecycle (${OVERLAY_SECS}s)..."
    python3 - "$BIN" "$OVERLAY_SECS" "$INTERVAL_SECS" "$OUT_DIR" "$ROOT_DIR/scripts/soak/monitor.py" "$CHECK_LEAKS" <<'PYEOF'
import signal, subprocess, sys, time

bin_path = sys.argv[1]
duration = float(sys.argv[2])
interval = sys.argv[3]
out_dir = sys.argv[4]
monitor_py = sys.argv[5]
check_leaks = sys.argv[6] == "1"

proc = subprocess.Popen(
    [bin_path, "overlay-ui", "--position", "top-right", "--idle-ms", "500"],
    stdin=subprocess.PIPE,
    stdout=subprocess.DEVNULL,
    stderr=subprocess.PIPE,
    text=True,
)
time.sleep(0.5)
if proc.poll() is not None:
    err = proc.stderr.read() if proc.stderr else ""
    print(f"[soak] overlay-ui unavailable in this session (rc={proc.returncode}): {err.strip()}", flush=True)
    sys.exit(0)

mon_cmd = [
    sys.executable,
    monitor_py,
    "--out-dir",
    out_dir,
    "--pid",
    f"{proc.pid}:meow-overlay-ui",
    "--interval-secs",
    interval,
    "--duration-secs",
    str(duration + 10),
    "--baseline-after-secs",
    "2",
    "--exit-when-gone",
]
if check_leaks:
    mon_cmd.append("--check-leaks")

mon = subprocess.Popen(mon_cmd)
start = time.monotonic()
step = 0
try:
    while time.monotonic() - start < duration and proc.poll() is None:
        assert proc.stdin is not None
        if step % 15 == 14:
            proc.stdin.write("HIDE\n")
        else:
            key = chr(ord("A") + (step % 26))
            proc.stdin.write(f"Mouse  [LMB]  RMB   MMB  | Mods   [CMD]  CTRL   ALT   SHIFT  | Keys   [{key}]\n")
        proc.stdin.flush()
        step += 1
        time.sleep(0.1)
finally:
    mon.send_signal(signal.SIGINT)
    try:
        mon.wait(timeout=35)
    except subprocess.TimeoutExpired:
        mon.kill()
        mon.wait()
    if proc.stdin:
        try:
            proc.stdin.close()
        except OSError:
            pass
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
PYEOF
else
    echo ""
    echo "[soak] Phase 3/4: overlay-ui skipped."
fi

# -----------------------------------------------------------------
# Phase 4: Generic MeowApp Swift lifecycle soak
# -----------------------------------------------------------------
SWIFT_JSON="$OUT_DIR/swift_soak.json"
if [ "$SKIP_SWIFT" -eq 0 ]; then
    echo ""
    echo "[soak] Phase 4/4: Generic MeowApp Swift lifecycle soak (ticks=${SWIFT_TICKS})..."
    MEOW_RUN_SOAK=1 \
    MEOW_SOAK_TICKS="$SWIFT_TICKS" \
    MEOW_SOAK_OUT_JSON="$SWIFT_JSON" \
        swift test --package-path "$ROOT_DIR/macos" --filter SoakTests
else
    echo ""
    echo "[soak] Phase 4/4: Swift lifecycle soak skipped."
fi

# -----------------------------------------------------------------
# Aggregate analysis & summary report
# -----------------------------------------------------------------
echo ""
echo "[soak] Generating aggregate report..."
COMPARE_ARG=""
if [ -n "$COMPARE_PATH" ]; then
    COMPARE_ARG="--compare $COMPARE_PATH"
fi

# shellcheck disable=SC2086
python3 "$ROOT_DIR/scripts/soak/analyze.py" \
    --run-dir "$OUT_DIR" \
    --profile fast \
    --swift-json "$SWIFT_JSON" \
    --probe-log "$P1_ATTACH_LOG" \
    --churn-json "$CHURN_JSON" \
    $COMPARE_ARG \
    $STRICT_FLAG

echo ""
echo "[soak] Report saved to: $OUT_DIR/summary.md"
