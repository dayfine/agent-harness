#!/bin/sh
# Tests for dev/lib/heavy-run-hook.sh. It only reads a command; none is run.
# Run with: sh bin/test-heavy-run-hook.sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HOOK="$SCRIPT_DIR/../dev/lib/heavy-run-hook.sh"
SH=${TEST_SH:-sh}
PASS=0
FAIL=0
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
ok() { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }
CONF=$T/none

hook() { # command [, tool name]; sets RC, stderr in $T/err
  python3 -c 'import json, sys; print(json.dumps({"tool_name": sys.argv[2], "tool_input": {"command": sys.argv[1]}}))' \
    "$1" "${2:-Bash}" > "$T/in"
  raw
}
raw() {
  RC=0
  env -u HEAVY_RAW_PATTERNS HEAVY_RUN_CONF="$CONF" "$SH" "$HOOK" < "$T/in" > "$T/out" 2> "$T/err" || RC=$?
}
refused() { hook "$1"; if [ "$RC" -eq 2 ] && grep -q "heavy-run.sh run --name" "$T/err"; then ok "refused: $1"; else bad "refused: $1 (rc $RC)"; fi; }
passes() { hook "$1"; if [ "$RC" -eq 0 ] && [ ! -s "$T/out" ] && [ ! -s "$T/err" ]; then ok "passes: $1"; else bad "passes: $1 (rc $RC)"; fi; }

echo "heavy-run-hook: refused"
refused "stress-ng --cpu 12"
refused "make -j"
refused "cd build && make -j all"
refused "make -j12 test 2>&1 | tail -5"
refused "make -C build --jobs=16"
refused "ninja -C out -j 8"
refused "cmake --build build --parallel"
refused "find . -name '*.png' | xargs -P 12 -n 1 convert"
refused "ls | xargs -P0 gzip"
refused "python3 -m pytest -n auto tests"
refused "FOO=1 nohup nice -n 19 make -j &"
refused "env FOO=1 make -j"

echo "heavy-run-hook: passes"
passes "make -j4"
passes "make -j 2 all"
passes "make test"
passes "ninja -C out"
passes "xargs -P 4 -n 1 echo"
passes "pytest -n 2"
passes "sh dev/lib/heavy-run.sh run --name build --cores 8 -- make -j8"
passes "git commit -m 'make -j is refused; make -j12 too'"
passes "grep -rn 'xargs -P 12' docs"
passes "$(printf 'cat > notes.md <<EOF\nmake -j\nstress\nEOF\nls')"
passes "HEAVY_RUN_HUMAN=1 make -j12"
passes "python3 fit.py --workers 12"

echo "heavy-run-hook: fails open"
hook "make -j" Write
if [ "$RC" -eq 0 ]; then ok "another tool"; else bad "another tool"; fi
for text in '' 'not json' '{}' '{"tool_input": {"command": 3}}' '[]'; do
  printf '%s' "$text" > "$T/in"
  raw
  if [ "$RC" -eq 0 ] && [ ! -s "$T/err" ]; then ok "input: $text"; else bad "input: $text"; fi
done
CONF=$T/conf
printf 'HEAVY_RAW_PATTERNS="\n# ours\n^bench( |$)\n"\n' > "$CONF"
refused "bench all"
passes "make -j"
printf 'HEAVY_RAW_PATTERNS="("\n' > "$CONF"
passes "make -j"
printf 'if then\n' > "$CONF"
passes "make -j"

echo ""
echo "heavy-run-hook: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
