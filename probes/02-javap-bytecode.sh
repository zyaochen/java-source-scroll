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
JAVAC="${JAVAC_BIN:-$(find_tool javac)}"
JAVAP="${JAVAP_BIN:-$(find_tool javap)}"
[[ -n "$JAVAC" && -n "$JAVAP" ]] || { echo "SKIP: javac/javap not found"; exit 0; }
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
cat > "$d/Concat.java" <<'EOF'
public class Concat {
    static String greet(String name, int n) {
        return "hi " + name + "#" + n;
    }
}
EOF
"$JAVAC" "$d/Concat.java"
"$JAVAP" -c -p "$d/Concat.class"
