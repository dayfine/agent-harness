#!/bin/sh
# Tests for dev/lib/heavy-run.sh. The jobs log and the slots live in a temp
# dir; the real state directory is never touched. Every process a test starts
# is stopped when the test file exits.
# Run with: sh bin/test-heavy-run.sh    (TEST_SH=dash to run the script under dash)
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HR="$SCRIPT_DIR/../dev/lib/heavy-run.sh"
SH=${TEST_SH:-sh}
PASS=0
FAIL=0
T="$(mktemp -d)"
STARTED=""
# Whatever a failing test leaves behind: its launchers, and every group the log names.
cleanup() {
  for p in $STARTED; do kill -KILL "$p" 2>/dev/null || true; done
  for log in "$T"/*/jobs.tsv; do
    [ -f "$log" ] || continue
    for g in $(awk -F'\t' '$2 == "open" && $5 > 1 { print $5 }' "$log"); do kill -s KILL -- "-$g" 2>/dev/null || true; done
  done
  rm -rf "$T"
}
trap cleanup EXIT

ok() { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1 [$2]"; fi; }

# A fresh state folder; extra arguments are environment for the calls that follow.
new() {
  S="$T/$1"; shift
  mkdir -p "$S"
  ENVV="HEAVY_STATE=$S HEAVY_RUN_CONF=$T/none HEAVY_SLOTS=2 HEAVY_WAIT=0 $*"
}
hr() { # heavy-run.sh arguments; sets RC, stdout in $S/out, stderr in $S/err
  RC=0
  # shellcheck disable=SC2086  # ENVV is a list of assignments
  env $ENVV "$SH" "$HR" "$@" > "$S/out" 2> "$S/err" || RC=$?
}
hr_bg() { # the same in the background; sets BG to the launcher's pid
  # shellcheck disable=SC2086
  env $ENVV "$SH" "$HR" "$@" > "$S/out.bg" 2> "$S/err.bg" &
  BG=$!
  STARTED="$STARTED $BG"
}
wait_for() { # a shell condition, at most 20 s
  i=0
  until eval "$1"; do i=$((i + 1)); [ "$i" -le 40 ] || return 1; sleep 0.5 2>/dev/null || sleep 1; done
}
events() { awk -F'\t' -v e="$1" '$2 == e' "$S/jobs.tsv" 2>/dev/null | wc -l | tr -d ' '; }
note() { awk -F'\t' -v e="$1" '$2 == e { n = $9 } END { print n }' "$S/jobs.tsv"; }
group() { awk -F'\t' '$2 == "open" { g = $5 } END { print g }' "$S/jobs.tsv"; }
alive() { kill -0 "$1" 2>/dev/null; }
group_alive() { kill -s 0 -- "-$1" 2>/dev/null; }
# A command that leaves two sleepers behind it and writes their pids to $S/kids.
KIDS='sleep 300 & echo $! > "$K"; sleep 300 & echo $! >> "$K"; wait'

echo "heavy-run: one job"
new one
hr run --name seven -- sh -c 'exit 7'
check "the command's exit code is the launcher's" '[ "$RC" -eq 7 ]'
check "an open and a close line, the close with the exit code" '[ "$(events open)" -eq 1 ] && [ "$(events close)" -eq 1 ] && [ "$(note close)" = "exit=7" ]'
check "the open line has the name, the folder and the command" 'awk -F"\t" "\$2 == \"open\"" "$S/jobs.tsv" | grep -q "seven	$PWD	.*sh -c exit 7"'
check "the job ran in a process group of its own" '[ "$(group)" -gt 1 ]'
check "the slot is free again" '[ -z "$(ls "$S/slots")" ]'
hr run
check "no command: usage error, exit 4" '[ "$RC" -eq 4 ]'
hr run --frob -- true
check "unknown option: exit 4" '[ "$RC" -eq 4 ]'
hr frob
check "unknown command: exit 4" '[ "$RC" -eq 4 ]'
hr list
check "list: nothing open" '[ "$RC" -eq 0 ] && [ ! -s "$S/out" ]'

echo "heavy-run: nothing outlives the launcher"
new kids
K="$S/kids" hr run -- env K="$S/kids" sh -c 'sleep 300 & echo $! > "$K"; exit 0'
check "a process the command left in the background is stopped when the command ends" '[ "$RC" -eq 0 ] && ! alive "$(cat "$S/kids")"'
hr run --timeout 2 -- env K="$S/kids" sh -c "$KIDS"
check "the time limit: exit 124, noted in the log" '[ "$RC" -eq 124 ] && [ "$(note close)" = "exit=124 timeout=2s" ]'
check "the time limit stops the whole group" '! alive "$(sed -n 1p "$S/kids")" && ! alive "$(sed -n 2p "$S/kids")"'
rm -f "$S/kids"
hr_bg run -- env K="$S/kids" sh -c "$KIDS"
wait_for '[ "$(wc -l < "$S/kids" 2>/dev/null | tr -d " ")" = 2 ]' || true
kill -TERM "$BG"
RC=0; wait "$BG" || RC=$?
check "TERM to the launcher: exit 143, the group stopped, the job closed" '[ "$RC" -eq 143 ] && ! alive "$(sed -n 1p "$S/kids")" && ! alive "$(sed -n 2p "$S/kids")" && [ "$(note close)" = "exit=143 signal=15" ]'

echo "heavy-run: slots"
new slots HEAVY_SLOTS=1
cat > "$S/hold.sh" <<HOLD
i=0
while [ ! -e "$S/release" ] && [ "\$i" -lt 60 ]; do i=\$((i + 1)); sleep 1; done
HOLD
hr_bg run --name holder -- sh "$S/hold.sh"
wait_for '[ "$(events open)" -eq 1 ]' || true
hr run -- true
check "no slot free and no wait: refused, exit 3, with the fix" '[ "$RC" -eq 3 ] && grep -q "REFUSED.*heavy-run.sh list" "$S/err"'
check "a refused job is not in the log" '[ "$(events open)" -eq 1 ]'
hr list
check "list shows the open job, launcher and group alive" 'grep -q "launcher $BG alive	group [0-9]* alive	holder" "$S/out"'
: > "$S/release"
wait "$BG" || true
hr run --wait 5 -- true
check "after it ends the slot is free" '[ "$RC" -eq 0 ]'
mkdir -p "$S/slots/1"; echo 999999 > "$S/slots/1/pid"
hr run -- true
check "a slot whose launcher is gone is taken over" '[ "$RC" -eq 0 ]'

echo "heavy-run: reap"
new reap HEAVY_SLOTS=1
hr_bg run --name lost -- env K="$S/kids" sh -c "$KIDS"
wait_for '[ "$(wc -l < "$S/kids" 2>/dev/null | tr -d " ")" = 2 ]' || true
kill -KILL "$BG"
wait "$BG" 2>/dev/null || true
G=$(group)
check "a killed launcher leaves its group running" 'group_alive "$G"'
hr list
check "list: launcher gone, group alive" 'grep -q "launcher $BG gone	group $G alive	lost" "$S/out"'
hr reap
check "reap stops the group and says so" '[ "$RC" -eq 0 ] && grep -q "reaped .*lost, group $G" "$S/out" && ! group_alive "$G"'
check "reap closes the job in the log" '[ "$(events close)" -eq 1 ] && [ "$(note close)" = "reaped: launcher gone, group stopped" ]'
hr run -- true
check "reap frees the slot" '[ "$RC" -eq 0 ]'
hr reap
check "reap with nothing to do prints nothing" '[ "$RC" -eq 0 ] && [ ! -s "$S/out" ]'

echo "heavy-run: priority"
new nice HEAVY_NICE=7
BASE=$(ps -o ni= -p $$ | tr -d ' ')
hr run -- sh -c 'ps -o ni= -p $$ | tr -d " "'
check "the job runs HEAVY_NICE below its launcher" '[ "$(cat "$S/out")" -eq "$((BASE + 7))" ]'
new yield HEAVY_NICE=7 HEAVY_YIELD_CMD=true
hr run -- sh -c 'ps -o ni= -p $$ | tr -d " "'
check "while HEAVY_YIELD_CMD holds it runs at the lowest priority, and says so" '[ "$(cat "$S/out")" -ge 19 ] && grep -q "priority 19" "$S/err"'
new noyield HEAVY_NICE=7 HEAVY_YIELD_CMD=false
hr run -- sh -c 'ps -o ni= -p $$ | tr -d " "'
check "when it does not hold, the usual priority" '[ "$(cat "$S/out")" -eq "$((BASE + 7))" ]'

echo ""
echo "heavy-run: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
