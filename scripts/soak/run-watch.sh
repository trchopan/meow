#!/bin/sh
set -eu

# Generic real-device live soak watcher for Meow.app and child meow processes.
# Designed for unattended 8h-48h runs on an Attach Mac (or Host Mac), tolerating
# intermittent disconnects, process restarts, and macOS sleep/wake cycles.

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
DURATION_SECS="${SOAK_DURATION_SECS:-0}"
INTERVAL_SECS="${SOAK_INTERVAL_SECS:-30}"
OUT_DIR=""
COMPARE_PATH=""
STRICT_FLAG=""
EXTRA_MON_ARGS=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --duration-secs)
            DURATION_SECS="$2"
            shift 2
            ;;
        --interval-secs)
            INTERVAL_SECS="$2"
            shift 2
            ;;
        --out-dir)
            OUT_DIR="$2"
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
        --check-leaks)
            EXTRA_MON_ARGS="$EXTRA_MON_ARGS --check-leaks"
            shift
            ;;
        --no-sample)
            EXTRA_MON_ARGS="$EXTRA_MON_ARGS --no-sample"
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: run-watch.sh [options]

Options:
  --duration-secs N    Duration in seconds (0 = until Ctrl+C; e.g. 172800 for 48h)
  --interval-secs N    Sampling interval in seconds (default: 30)
  --out-dir PATH       Output directory (default: local/soak/watch-<timestamp>)
  --check-leaks        Run `leaks` on live Meow processes during final snapshot
  --no-sample          Disable macOS `sample` stack capture
  --compare PATH       Baseline summary.json to compare against
  --strict             Exit non-zero if any SLO breaches
EOF
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

TS="$(date +%Y%m%d_%H%M%S)"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/local/soak/watch-${TS}}"
mkdir -p "$OUT_DIR"

echo "================================================================"
echo "[soak-watch] Monitoring MeowApp + meow process tree"
echo "[soak-watch] out_dir=$OUT_DIR"
echo "[soak-watch] interval=${INTERVAL_SECS}s duration=${DURATION_SECS}s (0=until Ctrl+C)"
echo "[soak-watch] Press Ctrl+C when finished to capture final snapshots & summary."
echo "================================================================"

# Let monitor.py handle SIGINT gracefully so final snapshots + analyze.py run
trap '' INT

# shellcheck disable=SC2086
python3 "$ROOT_DIR/scripts/soak/monitor.py" \
    --out-dir "$OUT_DIR" \
    --discover-meow \
    --interval-secs "$INTERVAL_SECS" \
    --duration-secs "$DURATION_SECS" \
    --baseline-after-secs 15 \
    $EXTRA_MON_ARGS || true

trap - INT

echo ""
echo "[soak-watch] Generating summary report..."
COMPARE_ARG=""
if [ -n "$COMPARE_PATH" ]; then
    COMPARE_ARG="--compare $COMPARE_PATH"
fi

# shellcheck disable=SC2086
python3 "$ROOT_DIR/scripts/soak/analyze.py" \
    --run-dir "$OUT_DIR" \
    --profile realtime \
    $COMPARE_ARG \
    $STRICT_FLAG

echo ""
echo "[soak-watch] Report saved to: $OUT_DIR/summary.md"
echo "[soak-watch] Snapshots saved to: $OUT_DIR/snapshots/"
