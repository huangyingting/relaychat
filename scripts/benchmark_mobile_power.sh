#!/usr/bin/env bash
set -euo pipefail

# Quantitative Android Mobile Battery, Memory & UI Frame-Jank Benchmark (#56).
# Uses standard Android platform telemetry (`dumpsys batterystats`, `dumpsys meminfo`,
# `dumpsys gfxinfo framestats`) on any connected real phone or Android emulator.
#
# Usage:
#   scripts/benchmark_mobile_power.sh [--serial emulator-5582] [--idle-secs 30]

SERIAL=""
PKG="io.relaychat.app"
IDLE_SECS=30

while [[ $# -gt 0 ]]; do
  case "$1" in
    --serial) SERIAL="$2"; shift 2 ;;
    --pkg) PKG="$2"; shift 2 ;;
    --idle-secs) IDLE_SECS="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

ADB=(adb)
if [[ -n "$SERIAL" ]]; then
  ADB=(adb -s "$SERIAL")
fi

echo "=== RelayChat Mobile Power, Memory & Rendering Benchmark ==="
echo "Device: $("${ADB[@]}" get-serialno) | Package: ${PKG} | Idle window: ${IDLE_SECS}s"

# 1. Reset telemetry counters and ensure app is running in foreground
"${ADB[@]}" shell dumpsys batterystats --reset >/dev/null
"${ADB[@]}" shell dumpsys gfxinfo "${PKG}" reset >/dev/null || true
"${ADB[@]}" shell monkey -p "${PKG}" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 || true
sleep 3

# 2. Exercise UI rendering with vertical fling gestures
echo "--- Exercising foreground UI scrolling ---"
for _ in 1 2 3 4 5; do
  "${ADB[@]}" shell input swipe 540 1600 540 500 180
  sleep 0.35
  "${ADB[@]}" shell input swipe 540 500 540 1600 180
  sleep 0.35
done
sleep 1

echo "=== 1. FOREGROUND UI RENDERING (dumpsys gfxinfo) ==="
"${ADB[@]}" shell dumpsys gfxinfo "${PKG}" | grep -E "Total frames rendered|Janky frames|50th percentile|90th percentile|95th percentile|99th percentile" || true

echo "=== 2. FOREGROUND MEMORY & THREAD FOOTPRINT (dumpsys meminfo + /proc) ==="
"${ADB[@]}" shell dumpsys meminfo "${PKG}" | grep -E "TOTAL PSS:|TOTAL RSS:|Native Heap|Dalvik Heap|Graphics" | head -n 8 || true
APP_PID=$("${ADB[@]}" shell pidof -s "${PKG}" | tr -d '\r\n' || true)
if [[ -n "${APP_PID}" ]]; then
  FG_THREADS=$("${ADB[@]}" shell "grep '^Threads:' /proc/${APP_PID}/status 2>/dev/null" | tr -d '\r' || true)
  echo "Foreground PID=${APP_PID} ${FG_THREADS}"
fi

# 3. Send app to background and measure standby wakeups & CPU drain
echo "--- Backgrounding ${PKG} and observing ${IDLE_SECS}s standby ---"
"${ADB[@]}" shell dumpsys batterystats --reset >/dev/null
"${ADB[@]}" shell input keyevent KEYCODE_HOME
sleep 2
BG_CPU_BEFORE=""
if [[ -n "${APP_PID}" ]]; then
  BG_CPU_BEFORE=$("${ADB[@]}" shell "awk '{print \$14+\$15}' /proc/${APP_PID}/stat 2>/dev/null" | tr -d '\r\n' || true)
fi
sleep "${IDLE_SECS}"
BG_CPU_AFTER=""
if [[ -n "${APP_PID}" ]]; then
  BG_CPU_AFTER=$("${ADB[@]}" shell "awk '{print \$14+\$15}' /proc/${APP_PID}/stat 2>/dev/null" | tr -d '\r\n' || true)
  BG_THREADS=$("${ADB[@]}" shell "grep '^Threads:' /proc/${APP_PID}/status 2>/dev/null" | tr -d '\r' || true)
  echo "Background PID=${APP_PID} ${BG_THREADS} | CPU jiffies delta (${IDLE_SECS}s): $(( ${BG_CPU_AFTER:-0} - ${BG_CPU_BEFORE:-0} ))"
fi

echo "=== 3. BACKGROUND STANDBY MEMORY (AFTER ASR/TIMELINE/CACHE RECLAIM) ==="
"${ADB[@]}" shell dumpsys meminfo "${PKG}" | grep -E "TOTAL PSS:|TOTAL RSS:|Native Heap|Graphics" | head -n 6 || true

echo "=== 4. BACKGROUND BATTERYSTATS (${IDLE_SECS}s STANDBY) ==="
"${ADB[@]}" shell dumpsys batterystats "${PKG}" | grep -E "Wake lock|Job |Sync |Total cpu time|Foreground activities|Wifi|Bluetooth|Mobile network|Estimated power use" | head -n 30 || true
echo "=== Benchmark Complete ==="
