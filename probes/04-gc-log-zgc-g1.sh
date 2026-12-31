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
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
cat > "$d/Alloc.java" <<'EOF'
public class Alloc {
    static byte[] sink;
    public static void main(String[] args) {
        for (int i = 0; i < 4000; i++) sink = new byte[16 * 1024];
    }
}
EOF
echo "--- G1 ---"
"$JAVA" -Xms32m -Xmx32m -XX:+UseG1GC -Xlog:gc "$d/Alloc.java" 2>&1 | head -n 8
echo "--- ZGC ---"
"$JAVA" -Xms32m -Xmx32m -XX:+UseZGC -Xlog:gc "$d/Alloc.java" 2>&1 | head -n 8
