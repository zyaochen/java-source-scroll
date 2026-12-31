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
cat > "$d/Hot.java" <<'EOF'
public class Hot {
    static long work(int n) {
        long s = 0;
        for (int i = 0; i < n; i++) s += (i * 31L) ^ (i >>> 3);
        return s;
    }
    public static void main(String[] args) {
        long acc = 0;
        for (int r = 0; r < 20000; r++) acc += work(100);
        System.out.println("acc=" + acc);
    }
}
EOF
"$JAVA" -XX:+PrintCompilation "$d/Hot.java" 2>&1 | grep -E 'Hot::work|acc=' | head -n 15
