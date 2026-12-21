#!/bin/sh
# Tests for dev/lib/lane-run.sh. The runs log, the slots and the output logs live in a temp
# dir, and the human is reached through a fake notify that writes its arguments to a file; the
# real state directory is never touched. No real agent CLI is run: the commands are sh stand-ins.
# Every process a test starts is stopped when the test file exits.
# Run with: sh bin/test-lane-run.sh    (TEST_SH=dash to run the script under dash)
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LR="$SCRIPT_DIR/../dev/lib/lane-run.sh"
SH=${TEST_SH:-sh}
PASS=0
FAIL=0
T="$(mktemp -d)"
STARTED=""
# Whatever a failing test leaves behind: its launchers, and every group the log names.
cleanup() {
  for p in $STARTED; do kill -KILL "$p" 2>/dev/null || true; done
  for log in "$T"/*/runs.tsv; do
    [ -f "$log" ] || continue
    for g in $(awk -F'\t' '$2 == "open" && $6 > 1 { print $6 }' "$log"); do kill -s KILL -- "-$g" 2>/dev/null || true; done
  done
  rm -rf "$T"
}
trap cleanup EXIT

ok() { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1 [$2]"; fi; }

# The fake notify: one line per call, the arguments joined by "|".
cat > "$T/notify.sh" <<'FAKE'
out=$1; shift
printf '%s' "$1" >> "$out"; shift
for a in "$@"; do printf '|%s' "$a" >> "$out"; done
echo >> "$out"
FAKE
echo "the brief" > "$T/task-brief.md"

# A fresh state folder; extra arguments are environment for the calls that follow.
new() {
  S="$T/$1"; shift
  mkdir -p "$S"
  ENVV="LANE_RUN_STATE=$S NOTICES_DIR=$S/notices LANE_WAIT=0 LANE_STALL=0 LANE_TIMEOUT=0 $*"
  N="$S/notified"
  export LANE_RUN_NOTIFY="sh $T/notify.sh $N"
}
lr() { # lane-run.sh arguments; sets RC, stdout in $S/out, stderr in $S/err
  RC=0
  # shellcheck disable=SC2086  # ENVV is a list of assignments
  env $ENVV "$SH" "$LR" "$@" > "$S/out" 2> "$S/err" || RC=$?
}
lr_bg() { # the same in the background; sets BG to the launcher's pid
  # shellcheck disable=SC2086
  env $ENVV "$SH" "$LR" "$@" > "$S/out.bg" 2> "$S/err.bg" &
  BG=$!
  STARTED="$STARTED $BG"
}
wait_for() { # a shell condition, at most 20 s
  i=0
  until eval "$1"; do i=$((i + 1)); [ "$i" -le 40 ] || return 1; sleep 0.5 2>/dev/null || sleep 1; done
}
events() { awk -F'\t' -v e="$1" '$2 == e' "$S/runs.tsv" 2>/dev/null | wc -l | tr -d ' '; }
col() { awk -F'\t' -v e="$1" -v c="$2" '$2 == e { v = $c } END { print v }' "$S/runs.tsv"; }
note() { col "$1" 9; }
group() { col open 6; }
alive() { kill -0 "$1" 2>/dev/null; }
group_alive() { kill -s 0 -- "-$1" 2>/dev/null; }
calls() { if [ -f "$N" ]; then grep -c -- "$1" "$N" || true; else echo 0; fi; }
kids() { cat "$S/kids" 2>/dev/null | wc -l | tr -d ' '; }
TASK="$T/task-brief.md"
# A command that leaves two sleepers behind it and writes their pids to $K.
KIDS='sleep 300 & echo $! > "$K"; sleep 300 & echo $! >> "$K"; wait'
# A command that prints a line, then waits for the release file (at most 60 s).
cat > "$T/hold.sh" <<'HOLD'
echo started
i=0
while [ ! -e "$1" ] && [ "$i" -lt 60 ]; do i=$((i + 1)); sleep 1; done
HOLD
LANE_HERE="$(git rev-parse --show-toplevel)@$(git rev-parse --abbrev-ref HEAD)"

echo "lane-run: one run"
new one
lr run --cli codex --task "$TASK" -- sh -c 'echo to-out; echo to-err >&2; exit 7'
check "the command's exit code is the launcher's" '[ "$RC" -eq 7 ]'
check "stdout passes through to stdout, stderr to stderr" '[ "$(cat "$S/out")" = to-out ] && [ "$(cat "$S/err")" = to-err ]'
ID=$(col open 3)
check "both are kept in the run's log" 'grep -qx to-out "$S/logs/$ID.log" && grep -qx to-err "$S/logs/$ID.log"'
check "an open and a close line" '[ "$(events open)" -eq 1 ] && [ "$(events close)" -eq 1 ]'
check "the open line has the CLI, the lane, the task and the command" '[ "$(col open 4)" = codex ] && [ "$(col open 7)" = "$LANE_HERE" ] && [ "$(col open 8)" = "$TASK" ] && note open | grep -q "^sh -c echo to-out"'
check "the close note has the exit code and the duration" 'note close | grep -Eq "^exit=7 dur=[0-9]+s$"'
check "the run had a process group of its own" '[ "$(group)" -gt 1 ]'
check "the slot is free again" '[ -z "$(ls "$S/slots")" ] && [ ! -e "$S/logs/$ID.pipes" ]'
check "a failed run tells the human: needs-you, with CLI, lane, task, exit code" 'grep -q "^send|--kind|needs-you|--key|lane-run:$ID|codex run failed: .*@.* · task task-brief.md · [0-9]*s · exit 7$" "$N"'
lr run --cli codex --task "$TASK" -- sh -c 'echo working; echo "tokens used: 1,234"; echo bye'
check "a run that ends well tells the human: done" '[ "$RC" -eq 0 ] && grep -q "^send|--kind|done|.*codex run done: .*exit 0 · tokens used: 1,234$" "$N"'
check "the usage summary is kept in the close note" 'note close | grep -Eq "^exit=0 dur=[0-9]+s usage: tokens used: 1,234$"'
LANE_RUN_USAGE_RE='^spent' lr run --cli codex --task "$TASK" -- sh -c 'echo "spent 5 credits"; echo "usage: none"'
check "the usage regex can be set" 'note close | grep -q "usage: spent 5 credits$"'
lr run --cli codex --task "$TASK" -- sh -c 'echo plain'
check "no usage line, none in the note" 'note close | grep -Eq "^exit=0 dur=[0-9]+s$"'

echo "lane-run: usage errors"
for args in "run" "run --cli codex --task $TASK" "run --task $TASK -- true" "run --cli codex -- true" \
  "run --cli codex --task $T/missing.md -- true" "run --cli ../x --task $TASK -- true" \
  "run --cli codex --task $TASK --timeout soon -- true" "run --frob -- true" "frob"; do
  # shellcheck disable=SC2086  # the arguments are words
  lr $args
  check "exit 4: $args" '[ "$RC" -eq 4 ] && [ -s "$S/err" ]'
done
lr list
check "list: nothing open" '[ "$RC" -eq 0 ] && [ ! -s "$S/out" ]'

echo "lane-run: nothing outlives the launcher"
new kids
lr run --cli codex --task "$TASK" -- env K="$S/kids" sh -c 'sleep 300 & echo $! > "$K"; exit 0'
check "a process the command left in the background is stopped when the command ends" '[ "$RC" -eq 0 ] && ! alive "$(cat "$S/kids")"'
lr run --cli codex --task "$TASK" --timeout 2 -- env K="$S/kids" sh -c "$KIDS"
check "the time limit: exit 124, noted in the log" '[ "$RC" -eq 124 ] && note close | grep -Eq "^exit=124 dur=[0-9]+s timeout=2s$"'
check "the time limit stops the whole group" '! alive "$(sed -n 1p "$S/kids")" && ! alive "$(sed -n 2p "$S/kids")"'
check "and tells the human" 'grep -q "codex run failed (timeout=2s)" "$N"'
rm -f "$S/kids"
lr_bg run --cli codex --task "$TASK" -- env K="$S/kids" sh -c "$KIDS"
wait_for '[ "$(kids)" = 2 ]' || true
kill -TERM "$BG"
RC=0; wait "$BG" || RC=$?
check "TERM to the launcher: exit 143, the group stopped, the run closed" '[ "$RC" -eq 143 ] && ! alive "$(sed -n 1p "$S/kids")" && ! alive "$(sed -n 2p "$S/kids")" && note close | grep -q "^exit=143 .*signal=15$"'

echo "lane-run: one run per plan"
new slots
lr_bg run --cli codex --task "$TASK" -- sh "$T/hold.sh" "$S/release"
wait_for '[ "$(events open)" -eq 1 ]' || true
lr run --cli codex --task "$TASK" -- true
check "the plan's run is going and no wait: refused, exit 3, with the fix" '[ "$RC" -eq 3 ] && grep -q "REFUSED: the codex plan .*launcher $BG.*lane-run.sh list" "$S/err"'
check "a refused run is not in the log and tells no one" '[ "$(events open)" -eq 1 ] && [ "$(calls "")" -eq 0 ]'
lr run --cli agy --task "$TASK" -- true
check "another plan's slot is its own" '[ "$RC" -eq 0 ]'
lr list
check "list shows the open run, launcher and group alive" 'grep -q "	codex	launcher $BG alive	group [0-9]* alive	$LANE_HERE	$TASK$" "$S/out"'
FIRST=$BG
lr_bg run --cli codex --task "$TASK" --wait 30 -- sh -c 'echo second'
sleep 2
check "a run with --wait has not started while the slot is held" '[ "$(awk -F"\t" "\$2 == \"open\" && \$4 == \"codex\"" "$S/runs.tsv" | wc -l | tr -d " ")" -eq 1 ]'
: > "$S/release"
RC=0; wait "$FIRST" || RC=$?
check "the first run ends" '[ "$RC" -eq 0 ]'
RC=0; wait "$BG" || RC=$?
check "the waiting run starts when the slot comes free" '[ "$RC" -eq 0 ] && grep -qx second "$S/out.bg"'
mkdir -p "$S/slots/codex"; echo 999999 > "$S/slots/codex/pid"
lr run --cli codex --task "$TASK" -- true
check "a slot whose launcher is gone is taken over" '[ "$RC" -eq 0 ]'

echo "lane-run: stall"
new stall
lr_bg run --cli codex --task "$TASK" --stall 1 -- sh "$T/hold.sh" "$S/release"
wait_for '[ "$(calls stall)" -ge 1 ]' || true
check "quiet for --stall seconds: the human is told, needs-you" 'grep -q "^send|--kind|needs-you|--key|lane-run:.*:stall|codex run quiet for 1s: .* · task task-brief.md" "$N"'
check "the run goes on" 'alive "$BG" && grep -q "no output from the codex run" "$S/err.bg"'
sleep 3
check "told once only" '[ "$(calls stall)" -eq 1 ]'
: > "$S/release"
RC=0; wait "$BG" || RC=$?
check "it ends with its own code, noted as stalled, and the stall item is resolved" '[ "$RC" -eq 0 ] && note close | grep -q " stalled$" && grep -q "^resolve|--key|lane-run:.*:stall" "$N"'

echo "lane-run: reap"
new reap
lr_bg run --cli codex --task "$TASK" -- env K="$S/kids" sh -c "$KIDS"
wait_for '[ "$(kids)" = 2 ]' || true
kill -KILL "$BG"
wait "$BG" 2>/dev/null || true
G=$(group)
check "a killed launcher leaves its group running" 'group_alive "$G"'
lr list
check "list: launcher gone, group alive" 'grep -q "	codex	launcher $BG gone	group $G alive	" "$S/out"'
lr reap
check "reap stops the group and says so" '[ "$RC" -eq 0 ] && grep -q "reaped .*(codex, group $G" "$S/out" && ! group_alive "$G"'
check "reap closes the run in the log" '[ "$(events close)" -eq 1 ] && [ "$(note close)" = "reaped: launcher gone, group stopped" ]'
check "reap tells the human" 'grep -q "^send|--kind|needs-you|.*codex run lost its launcher; reaped (group stopped)" "$N"'
lr run --cli codex --task "$TASK" -- true
check "reap frees the slot" '[ "$RC" -eq 0 ]'
lr reap
check "reap with nothing to do prints nothing" '[ "$RC" -eq 0 ] && [ ! -s "$S/out" ]'

echo ""
echo "lane-run: notices for the command"
new notices
lr run --cli codex --task "$T/task-brief.md" -- sh -c 'echo "notices=${LANE_RUN_NOTICES:-none}"'
check "with no notice the variable is unset" 'grep -q "^notices=none$" "$S/out"'
NOTICES_DIR="$S/notices" "$SH" "$(dirname "$LR")/session-notices.sh" post --project all "Queue runs go through the gate" > /dev/null
lr run --cli codex --task "$T/task-brief.md" -- sh -c 'cat "$LANE_RUN_NOTICES"'
check "a notice reaches the command as a file" 'grep -q "Queue runs go through the gate" "$S/out"'
lr run --cli codex --task "$T/task-brief.md" -- sh -c 'echo "notices=${LANE_RUN_NOTICES:-none}"'
check "and is not given to the same CLI and lane twice" 'grep -q "^notices=none$" "$S/out"'

echo "lane-run: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
