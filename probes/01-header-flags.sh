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
"$JAVA" -version 2>&1 | head -n 2
"$JAVA" -XX:+PrintFlagsFinal -version 2>/dev/null | grep -E 'UseCompactObjectHeaders|UseCompressedOops|UseCompressedClassPointers|ObjectAlignmentInBytes' || true
