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
cat > "$d/VT.java" <<'EOF'
public class VT {
    static final Object LOCK = new Object();
    public static void main(String[] args) throws Exception {
        Thread t = Thread.ofVirtual().start(() -> {
            synchronized (LOCK) {
                try { Thread.sleep(20); } catch (InterruptedException ignored) {}
                System.out.println("isVirtual=" + Thread.currentThread().isVirtual() + " thread=" + Thread.currentThread());
            }
        });
        t.join();
    }
}
EOF
"$JAVA" -Djdk.tracePinnedThreads=short "$d/VT.java" 2>&1
