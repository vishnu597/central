#!/usr/bin/env bash
# Performance benchmark against the brief's targets (section 4).
#   scripts/bench.sh                      # 100k messages, 50 iterations, 10 app launches
#   scripts/bench.sh --messages 20000 --iterations 20 --launches 3
# Builds Central.app (release) and CentralBench, seeds a synthetic store in a temp dir,
# launches the app on it with -CentralBenchmarkLaunch YES and prints p50/p95 + PASS/FAIL.
# Exit status is non-zero if any row fails. Extra arguments go to CentralBench.
set -euo pipefail
cd "$(dirname "$0")/.."

scripts/build-app.sh release >/dev/null
swift build -c release --product CentralBench >/dev/null
BIN_DIR="$(swift build -c release --show-bin-path)"
exec "$BIN_DIR/CentralBench" --app build/Central.app "$@"
