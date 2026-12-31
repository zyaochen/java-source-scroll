#!/usr/bin/env bash
set -Eeuo pipefail
find_tool() {
  local name="$1"
  if command -v "$name" >/dev/null 2>&1 && "$name" -version >/dev/null 2>&1; then
    command -v "$name"
  elif [[ -x "/opt/homebrew/opt/openjdk/bin/$name" ]]; then
    echo "/opt/homebrew/opt/openjdk/bin/$name"
  fi
}
JAVA="${JAVA_BIN:-$(find_tool java)}"
[[ -n "$JAVA" && -x "$JAVA" ]] || { echo "SKIP: java not found"; exit 0; }
"$JAVA" -XX:NativeMemoryTracking=summary -XX:+UnlockDiagnosticVMOptions -XX:+PrintNMTStatistics -version 2>&1 | grep -A 18 "Native Memory Tracking:" | head -n 20
