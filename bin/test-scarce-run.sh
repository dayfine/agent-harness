#!/bin/sh
# Tests for dev/lib/scarce-run.sh and dev/lib/scarce-run-hook.sh. The ledger,
# the logs and every config live in a temp dir; the real state directory is
# never touched. Needs git and python3 (the hook reads JSON with it, and
# brief-check.sh, which gate rule G6 asks, is written in it).
# Run with: sh bin/test-scarce-run.sh    (TEST_SH=dash to run the scripts under dash)
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SR="$SCRIPT_DIR/../dev/lib/scarce-run.sh"
HOOK="$SCRIPT_DIR/../dev/lib/scarce-run-hook.sh"
BC="$SCRIPT_DIR/../dev/lib/brief-check.sh"
SH=${TEST_SH:-sh}
PASS=0
FAIL=0
T="$(mktemp -d)"
# Every process a test starts in the background is listed in $T/pids and
# stopped here, also when the run is cut short.
cleanup() {
  if [ -f "$T/pids" ]; then
    while read -r p; do kill -s KILL "$p" 2> /dev/null || true; done < "$T/pids"
  fi
  rm -rf "$T"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
HEADER=$(printf 'time\tevent\tid\tresource\ttarget\tkind\tresult\tat\tmeasure\tcwd\tsession\tquestion\tprediction\tchange\tnote')

ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { # label, shell condition
  if eval "$2"; then ok "$1"; else bad "$1 [$2]"; fi
}

# A fresh scenario: its own ledger and config. Extra arguments are config
# lines. The result command replays $D/results, which sr empties after each
# call, so what a test writes there counts for one launch.
new() {
  D="$T/$1"
  shift
  mkdir -p "$D/repo"
  : > "$D/results"
  CONF="$D/conf"
  LEDGER="$D/state/ledger.tsv"
  {
    echo "SCARCE_LEDGER='$LEDGER'"
    echo "SCARCE_RESULT_CMD='cat \"$D/results\"'"
    printf '%s\n' "$@"
  } > "$CONF"
}

sr() { # scarce-run.sh arguments; sets RC, both streams in $D/out. Env for one call: RUN_ENV="X=1 Y=2"
  RC=0
  # shellcheck disable=SC2086
  (cd "$D/repo" && env HOME="$T/home" XDG_STATE_HOME="$T/xdg" SCARCE_SESSION= CLAUDE_CODE_SESSION_ID= \
    SCARCE_RUN_ID= SCARCE_RUN_HUMAN= SCARCE_RUN_CONF="$CONF" ${RUN_ENV:-} "$SH" "$SR" "$@") > "$D/out" 2>&1 || RC=$?
  RUN_ENV=
  : > "$D/results"
}

fails() { # target, step [, times]: launches whose one trial fails at the step
  left=${3:-1}
  while [ "$left" -gt 0 ]; do
    printf '%s\tfail\t%s\t\tmissed\n' "$1" "$2" > "$D/results"
    sr run --target "$1" --kind verification -- false
    left=$((left - 1))
  done
}

passes() { # target [, times]
  left=${2:-1}
  while [ "$left" -gt 0 ]; do
    sr run --target "$1" --kind verification -- true
    left=$((left - 1))
  done
}

allowed() { # target: the gate alone
  sr check --target "$1" --kind verification
  [ "$RC" -eq 0 ]
}

replan() { sr replan --target "$1" --approach split --note "split the walk at the door and verify each half"; }
out_has() { grep -q -- "$1" "$D/out"; }
events() { awk -F '\t' -v e="$1" '$2 == e { n++ } END { print n + 0 }' "$LEDGER"; }
field() { # event, field number: that field of the last such event
  awk -F '\t' -v e="$1" -v f="$2" '$2 == e { v = $f } END { print v }' "$LEDGER"
}
log_has() { grep -q -- "$1" "$(sed -n 's/^log: //p' "$D/out")"; }
fields_ok() { awk -F '\t' 'NF != 15 { bad = 1 } END { exit bad }' "$LEDGER"; }

echo "scarce-run: usage"
new usage
sr
check "no command: exit 4" '[ "$RC" -eq 4 ]'
sr --help
check "--help prints the usage" '[ "$RC" -eq 0 ] && out_has "scarce-run.sh run "'
helps=0
for c in run check open trial close amend replan unpark status verify shims; do
  sr "$c" --help
  if [ "$RC" -eq 0 ] && out_has "scarce-run.sh run "; then helps=$((helps + 1)); fi
done
check "--help on every command" '[ "$helps" -eq 11 ]'
sr run --target a --kind verification
check "run without a command: exit 4" '[ "$RC" -eq 4 ]'
sr run --kind verification -- true
check "no target: exit 4" '[ "$RC" -eq 4 ]'
sr run --target a --kind sometimes -- true
check "unknown kind: exit 4" '[ "$RC" -eq 4 ]'
sr run --target "a b" --kind verification -- true
check "a target with a blank: exit 4" '[ "$RC" -eq 4 ]'
sr run --target a --kind baseline --measure high -- true
check "a measure that is not a number: exit 4" '[ "$RC" -eq 4 ]'
check "usage errors record nothing" '[ ! -e "$LEDGER" ]'

echo "scarce-run: run"
new run
RUN_ENV="SCARCE_SESSION=sess-1"
sr run --target cp-1 --kind verification --resource dev-a -- sh -c 'echo RAW-OUT; echo RAW-ERR >&2'
check "passing run: exit 0" '[ "$RC" -eq 0 ]'
check "prints the verdict, not the raw output" 'out_has "^scarce-run .*: kind=verification exit=0 trials=1" && out_has "trial cp-1  pass" && ! out_has RAW-'
check "verdict gives the target state" 'out_has "^target cp-1: open (streak 0/3"'
log=$(sed -n 's/^log: //p' "$D/out")
check "raw output went to the log the verdict names" '[ "$log" = "$D/state/logs/$(field open 3).log" ] && grep -q RAW-OUT "$log" && grep -q RAW-ERR "$log"'
check "verdict is at most 12 lines" '[ "$(wc -l < "$D/out")" -le 12 ]'
check "ledger: the header, then open, trial, close" '[ "$(sed -n 1p "$LEDGER")" = "$HEADER" ] && [ "$(awk -F "\t" "NR > 1 { printf \"%s \", \$2 }" "$LEDGER")" = "open trial close " ]'
check "open line: id, resource, kind, cwd, session" 'field open 3 | grep -E -q "^[0-9]{8}T[0-9]{6}Z-[0-9]+$" && [ "$(field open 4)" = dev-a ] && [ "$(field open 6)" = verification ] && [ "$(field open 10)" = "$D/repo" ] && [ "$(field open 11)" = sess-1 ]'
check "times are UTC stamps" 'field close 1 | grep -E -q "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"'
RUN_ENV="CLAUDE_CODE_SESSION_ID=cc-1"
sr run --target cp-2 --kind verification -- sh -c 'exit 7'
check "failing run: exit 10, one fail at step exit, close says exit=7" '[ "$RC" -eq 10 ] && [ "$(field trial 7)" = fail ] && [ "$(field trial 8)" = exit ] && [ "$(field close 15)" = "exit=7" ]'
check "session falls back to the Claude Code session id" '[ "$(field open 11)" = cc-1 ]'
sr run --target cp-3 --kind verification -- no-such-command-xyz
check "a command that cannot start is aborted, not failed: exit 1" '[ "$RC" -eq 1 ] && [ "$(field trial 7)" = aborted ]'
sr run --target cp-4 --kind probe --question "$(printf 'one\ttwo\nthree')" --prediction p --change c --measure 1 -- true
check "tabs and newlines in text become spaces" '[ "$(field open 12)" = "one two three" ]'
check "every line has 15 fields" 'fields_ok'

echo "scarce-run: G1 probe"
new g1
sr run --target cp-1 --kind probe --question "does the door open" -- true
check "probe without prediction and change: refused, exit 3" '[ "$RC" -eq 3 ] && out_has "refused \[G1\] a probe needs --prediction, --change"'
check "a refused launch is not recorded" '[ "$(events open)" -eq 0 ]'
sr check --target cp-1 --kind probe
check "check is the gate alone: exit 3" '[ "$RC" -eq 3 ] && out_has "\[G1\]"'
sr check --target cp-1 --kind verification
check "other kinds need no question: exit 0" '[ "$RC" -eq 0 ] && out_has "^allowed"'
sr run --target cp-1 --kind probe --question "does the door open" --prediction "yes, within 2 s" --change "wait 2 s first" --measure 0.5 -- true
check "a full probe runs and records its question" '[ "$RC" -eq 0 ] && [ "$(field open 12)" = "does the door open" ] && [ "$(field open 13)" = "yes, within 2 s" ] && [ "$(field open 14)" = "wait 2 s first" ]'

echo "scarce-run: G2 streak stop"
new streak
fails cp-1 walk 2
check "two same-step fails: still allowed" 'allowed cp-1'
fails cp-1 walk
check "the third verdict says STOPPED and gives the replan command" 'out_has "^target cp-1: STOPPED (streak 3/3 at walk" && out_has "scarce-run.sh replan --target cp-1 --approach"'
sr run --target cp-1 --kind verification -- true
check "three same-step fails stop the target: exit 3, G2" '[ "$RC" -eq 3 ] && out_has "refused \[G2\] cp-1 is STOPPED"'
check "the refused launch did not run" '[ "$(events open)" -eq 3 ]'
check "another target is not stopped" 'allowed cp-2'
new reset
fails cp-1 walk 2
passes cp-1
fails cp-1 walk 2
check "a pass resets the streak" 'allowed cp-1'
new steps
fails cp-1 walk
fails cp-1 door
fails cp-1 walk
fails cp-1 door
check "different steps do not form a streak" 'allowed cp-1'
new aborted
fails cp-1 walk 2
printf 'cp-1\taborted\t\t\tdevice busy\n' > "$D/results"
sr run --target cp-1 --kind verification -- false
check "an aborted trial alone: exit 1" '[ "$RC" -eq 1 ]'
check "aborted trials are skipped: the streak holds at 2" 'allowed cp-1 && out_has "streak 2/3 at walk"'
fails cp-1 walk
check "and the next same-step fail stops the target" '! allowed cp-1'
new pinned "SCARCE_STREAK_LIMIT=2"
fails cp-1 walk 2
RUN_ENV="SCARCE_STREAK_LIMIT=99"
sr check --target cp-1 --kind verification
check "the config file wins over the environment" '[ "$RC" -eq 3 ] && out_has "streak 2/2"'

echo "scarce-run: re-plan and G3 parking"
new replan
fails cp-1 walk 3
sr replan --target cp-1 --approach split --note "retry slower"
check "a re-plan note under 20 characters: exit 4" '[ "$RC" -eq 4 ] && [ "$(events replan)" -eq 0 ]'
sr replan --target cp-1 --approach tweak --note "split the walk at the door and verify each half"
check "unknown approach: exit 4" '[ "$RC" -eq 4 ]'
replan cp-1
check "re-plan recorded with its approach and note" '[ "$RC" -eq 0 ] && [ "$(field replan 6)" = split ] && [ "$(field replan 15)" = "split the walk at the door and verify each half" ] && [ -z "$(field replan 3)" ]'
check "a re-plan clears the stop" 'allowed cp-1'
fails cp-1 door 3
check "a second stop after the re-plan parks the target" 'out_has "^target cp-1: PARKED" && [ "$(events park)" -eq 1 ]'
sr run --target cp-1 --kind verification -- true
check "parked: exit 3, G3" '[ "$RC" -eq 3 ] && out_has "refused \[G3\] cp-1 is PARKED"'
replan cp-1
check "a re-plan does not clear parking: exit 3" '[ "$RC" -eq 3 ] && [ "$(events replan)" -eq 1 ]'
sr unpark --target cp-1 --note "watched it by hand; the door timing was off"
check "unpark without SCARCE_RUN_HUMAN=1: exit 3" '[ "$RC" -eq 3 ] && [ "$(events unpark)" -eq 0 ]'
RUN_ENV="SCARCE_RUN_HUMAN=1"
sr unpark --target cp-1 --note "watched it by hand; the door timing was off"
check "the human unparks" '[ "$RC" -eq 0 ] && [ "$(events unpark)" -eq 1 ]'
check "after unpark the target is open" 'allowed cp-1'
check "park was appended once" '[ "$(events park)" -eq 1 ]'
fails cp-1 door 3
sr check --target cp-1 --kind verification
check "unpark resets the re-plan count: the next stop is a stop" '[ "$RC" -eq 3 ] && out_has "\[G2\]" && [ "$(events park)" -eq 1 ]'
new lucky
fails cp-1 walk 3
replan cp-1
passes cp-1
replan cp-1
check "a second re-plan before acceptance is refused" '[ "$RC" -eq 3 ] && [ "$(events replan)" -eq 1 ]'
fails cp-1 walk 3
sr check --target cp-1 --kind verification
check "a single lucky pass does not reset the re-plan count: parked" '[ "$RC" -eq 3 ] && out_has "\[G3\]" && [ "$(events park)" -eq 1 ]'
new accepted
fails cp-1 walk 3
replan cp-1
passes cp-1 3
check "three passes in a row: the verdict says accepted" 'out_has "passes in a row 3/3), accepted"'
fails cp-1 walk 3
sr check --target cp-1 --kind verification
check "acceptance resets the re-plan count: stopped, not parked" '[ "$RC" -eq 3 ] && out_has "\[G2\]" && [ "$(events park)" -eq 0 ]'

echo "scarce-run: G4 graded number"
new measure
sr run --target cp-1 --kind probe --question q --prediction p --change c -- false
id=$(field open 3)
check "a probe with no number: the verdict gives the amend command" 'out_has "scarce-run.sh amend $id --target cp-1 --measure N"'
sr run --target cp-1 --kind verification -- true
check "the next launch is refused: exit 3, G4" '[ "$RC" -eq 3 ] && out_has "refused \[G4\] cp-1: launch $id"'
sr amend "$id" --target cp-2 --measure 3
check "amend for a target the launch did not run: exit 4" '[ "$RC" -eq 4 ]'
sr amend "$id" --target cp-1 --measure 0.4 --note "reached the door: 0.4 of the route"
check "amend recorded" '[ "$RC" -eq 0 ] && [ "$(field amend 3)" = "$id" ] && [ "$(field amend 9)" = 0.4 ]'
check "amend clears it" 'allowed cp-1'
sr run --target cp-1 --kind baseline --measure 7 -- true
check "--measure on run fills a single trial" '[ "$(field trial 9)" = 7 ] && allowed cp-1'
sr run --target cp-1 --kind verification -- true
check "a verification needs no graded number" 'allowed cp-1'

echo "scarce-run: G5 and open / trial / close"
new split
sr open --target cp-1 --kind verification --resource dev-a
id=$(cat "$D/out")
check "open prints the launch id" '[ "$RC" -eq 0 ] && [ "$id" = "$(field open 3)" ]'
sr run --target cp-1 --kind verification --resource dev-b -- true
check "an unclosed launch on the same target refuses: G5 with id and age" '[ "$RC" -eq 3 ] && out_has "refused \[G5\] launch $id is not closed" && out_has "age [0-9]*s"'
sr run --target cp-2 --kind verification --resource dev-a -- true
check "an unclosed launch on the same resource refuses" '[ "$RC" -eq 3 ] && out_has "\[G5\]"'
sr check --target cp-2 --kind verification --resource dev-b
check "another target on another resource is allowed" '[ "$RC" -eq 0 ]'
sr status
check "status lists the open launch" 'out_has "^open launch $id: resource dev-a, targets cp-1"'
sr trial "$id" --target cp-1 --result fail --at walk --measure 2 --note "stopped short"
check "trial recorded under the launch" '[ "$RC" -eq 0 ] && [ "$(field trial 3)" = "$id" ] && [ "$(field trial 6)" = verification ] && [ "$(field trial 8)" = walk ]'
sr close "$id" --exit 1
check "close prints the verdict: exit 10" '[ "$RC" -eq 10 ] && out_has "trial cp-1  fail  at=walk  measure=2" && [ "$(field close 15)" = "exit=1" ]'
sr close "$id"
check "closing twice: exit 4" '[ "$RC" -eq 4 ]'
sr trial "$id" --target cp-1 --result pass
check "a trial on a closed launch: exit 4" '[ "$RC" -eq 4 ]'
sr trial 20000101T000000Z-1 --target cp-1 --result pass
check "a trial on an unknown launch: exit 4" '[ "$RC" -eq 4 ]'
sr check --target cp-2 --kind verification --resource dev-a
check "after close the resource is free" '[ "$RC" -eq 0 ]'
sr open --target cp-2 --kind verification
sr close "$(cat "$D/out")"
check "close with no result records an aborted trial: exit 1, exit=-1" '[ "$RC" -eq 1 ] && [ "$(field trial 7)" = aborted ] && [ "$(field close 15)" = "exit=-1" ]'
sr open --target cp-2 --kind verification
sr close "$(cat "$D/out")" --exit 0
check "close --exit 0 with no trial records a pass: exit 0" '[ "$RC" -eq 0 ] && [ "$(field trial 7)" = pass ]'
check "every line has 15 fields" 'fields_ok'

echo "scarce-run: result command"
new results "SCARCE_RESULT_CMD='sh \"$T/results/result.sh\"'"
cat > "$D/result.sh" << EOF
env | grep '^SCARCE_' > "$D/env"
printf 'cp-1\tpass\tignored\t1\t\n'
printf 'cp-1\tfail\twalk\t0.5\tstopped short of the door\n'
printf 'cp-2\tfail\tdoor\t\tnever opened\n'
printf 'cp-2\tmaybe\t\t\tnot a result\n'
EOF
sr run --target cp-1 --target cp-2 --kind verification -- sh -c 'exit 4'
check "several result lines: one trial each, exit 10 as one failed" '[ "$RC" -eq 10 ] && [ "$(events trial)" -eq 3 ] && [ "$(events open)" -eq 2 ]'
check "verdict lists each trial and each target" 'out_has "trial cp-1  pass  at=-  measure=1" && out_has "trial cp-1  fail  at=walk  measure=0.5" && out_has "trial cp-2  fail  at=door  measure=-" && out_has "^target cp-1: open" && out_has "^target cp-2: open"'
check "a malformed result line is dropped and noted" 'out_has "^note: 1 result line(s) ignored"'
check "the reason is the trial note" '[ "$(field trial 15)" = "never opened" ]'
check "the result command saw the launch" 'grep -q "^SCARCE_RUN_ID=$(field open 3)\$" "$D/env" && grep -q "^SCARCE_TARGETS=cp-1 cp-2\$" "$D/env" && grep -q "^SCARCE_EXIT=4\$" "$D/env" && grep -q "^SCARCE_LOG=.*\.log\$" "$D/env" && grep -q "^SCARCE_STARTED_EPOCH=[0-9]" "$D/env" && grep -q "^SCARCE_ENDED_EPOCH=[0-9]" "$D/env"'
cat > "$D/result.sh" << 'EOF'
for i in 1 2 3 4 5 6 7; do printf 'cp-3\tpass\t\t\t\n'; done
printf 'cp-3\tfail\tdoor\t\tlast one\n'
EOF
sr run --target cp-3 --kind verification -- true
check "a long launch still fits 12 lines and shows the failure" '[ "$(wc -l < "$D/out")" -le 12 ] && out_has "trial cp-3  fail  at=door" && out_has "trials=8 (7 pass, 1 fail, 0 aborted)" && out_has "more trials in the ledger"'

echo "scarce-run: status"
new status "SCARCE_RATE_WINDOW=4"
passes cp-1 3
fails cp-2 walk 3
sr status
check "status: an accepted target and a stopped one" 'out_has "^cp-1  *open  *0/3  *0/1  *100% (3/3)  *yes  *no " && out_has "^cp-2  *stopped  *3/3 at walk  *0/1  *0% (0/3)  *no  *no  *replan"'
fails cp-1 walk
fails cp-1 door
passes cp-1
fails cp-1 walk
sr status --target cp-1
check "status: reopened when the rate over the last window is under the floor" 'out_has "^cp-1  *open  *1/3 at walk  *0/1  *25% (1/4)  *yes  *yes " && ! out_has "^cp-2"'
sr status --target cp-9
check "status of an unknown target: open, nothing on record" '[ "$RC" -eq 0 ] && out_has "^cp-9  *open  *0/3 "'

echo "scarce-run: watching"
new timeout "SCARCE_RUN_TIMEOUT=1"
sr run --target cp-1 --kind verification -- sleep 20
check "time limit: fail at step timeout, exit 10" '[ "$RC" -eq 10 ] && [ "$(field trial 8)" = timeout ] && [ "$(field close 15)" = "exit=124" ]'
new signal
(cd "$D/repo" && exec env HOME="$T/home" SCARCE_RUN_CONF="$CONF" "$SH" "$SR" run --target cp-1 --kind verification -- sleep 30) > "$D/out" 2>&1 &
pid=$!
i=0
until [ -f "$LEDGER" ] && [ "$(events open)" -eq 1 ]; do
  i=$((i + 1)); [ "$i" -le 10 ] || break
  sleep 1
done
sleep 1
kill -TERM "$pid"
RC=0
wait "$pid" || RC=$?
check "TERM: the launch is closed with an aborted trial, exit 1" '[ "$RC" -eq 1 ] && [ "$(field trial 7)" = aborted ] && [ "$(field close 15)" = "exit=143" ] && out_has "^scarce-run "'
new together
for i in 1 2 3 4 5 6; do
  (cd "$D/repo" && env HOME="$T/home" SCARCE_RUN_CONF="$CONF" "$SH" "$SR" run --target "cp-$i" --kind verification --resource "dev-$i" -- true > "$D/out.$i" 2>&1) &
done
wait
# Said, not checked: whether this shell runs the EXIT trap when a subshell
# ends. The lock must hold either way (scarce-run.sh, _unlock).
cat > "$D/trap-probe.sh" <<'PROBE'
trap 'echo ran >> "$1"' EXIT
x=$(true); (exit 0); echo a | cat > /dev/null
[ ! -s "$1" ] && echo "no" || echo "yes"
PROBE
echo "  note: this shell runs the EXIT trap in subshells: $("$SH" "$D/trap-probe.sh" "$D/trap-probe.out")"
check "six launches at once: one header, 18 whole lines" '[ "$(grep -c "^time$(printf "\t")" "$LEDGER")" -eq 1 ] && [ "$(events open)" -eq 6 ] && [ "$(events trial)" -eq 6 ] && [ "$(events close)" -eq 6 ] && fields_ok'
# Several rounds, each straight after six launches on other resources (the
# two failures seen in CI came then): losing the lock is a matter of timing.
for round in 1 2 3; do
  new "same$round"
  for i in 1 2 3 4 5 6; do
    (cd "$D/repo" && env HOME="$T/home" SCARCE_RUN_CONF="$CONF" SCARCE_LOCK_TRACE="$D/lock.trace" "$SH" "$SR" run --target "cp-$i" --kind verification --resource "dev-$i" -- true > "$D/out.$i" 2>&1) &
  done
  wait
  # The launch that wins holds the resource until the other one has been
  # answered, so the result does not depend on how fast the machine is.
  cat > "$D/hold.sh" <<HOLD
i=0
while [ ! -e "$D/release" ] && [ "\$i" -lt 60 ]; do i=\$((i + 1)); sleep 1; done
HOLD
  for i in 1 2; do
    (
      rc=0
      (cd "$D/repo" && env HOME="$T/home" SCARCE_RUN_CONF="$CONF" SCARCE_LOCK_TRACE="$D/lock.trace" "$SH" "$SR" run --target "cp-$i" --kind verification --resource bench -- sh "$D/hold.sh") > "$D/same.$i" 2>&1 || rc=$?
      echo "$rc" > "$D/same.rc.$i"
    ) &
  done
  i=0
  while [ ! -e "$D/same.rc.1" ] && [ ! -e "$D/same.rc.2" ] && [ "$i" -lt 60 ]; do i=$((i + 1)); sleep 1; done
  : > "$D/release"
  wait
  SAME="$(cat "$D/same.rc.1" "$D/same.rc.2" | sort | tr "\n" " ")"
  check "two launches at once on one resource, round $round: one runs, one is refused" '[ "$SAME" = "0 3 " ]'
  if [ "$SAME" != "0 3 " ]; then
    echo "    exit codes: $SAME"
    for i in 1 2; do sed "s/^/    launch $i: /" "$D/same.$i"; done
    sed "s/^/    ledger: /" "$LEDGER"
    sed "s/^/    lock: /" "$D/lock.trace"
  fi
done

# The lock taken away (a copy of the script whose _lock never waits): the
# ledger still lets exactly one of two launches run.
new nolock
sed 's/^  until mkdir "\$SCARCE_LEDGER.lock" 2>\/dev\/null; do$/  mkdir -p "$SCARCE_LEDGER.lock"; until true; do/' "$SR" > "$D/sr-nolock.sh"
NOLOCK_OK=0
for round in 1 2 3 4 5; do
  rm -rf "$D/state"
  for i in 1 2; do
    (
      rc=0
      (cd "$D/repo" && env HOME="$T/home" SCARCE_RUN_CONF="$CONF" "$SH" "$D/sr-nolock.sh" run --target "cp-$i" --kind baseline --resource bench -- sleep 1) > "$D/nolock.$i" 2>&1 || rc=$?
      echo "$rc" > "$D/nolock.rc.$i"
    ) &
  done
  wait
  [ "$(cat "$D/nolock.rc.1" "$D/nolock.rc.2" | sort | tr "\n" " ")" = "0 3 " ] && NOLOCK_OK=$((NOLOCK_OK + 1))
done
check "the copy really has no lock" 'grep -q "until true" "$D/sr-nolock.sh"'
check "no lock at all, five rounds of two launches: one runs, one is refused each time" '[ "$NOLOCK_OK" -eq 5 ]'
echo "scarce-run: what the command started is stopped too"
# The command leaves a child behind and waits on it; the child is listed for
# the cleanup trap. gone FILE: the pid in FILE ends within 10 s.
cat > "$T/spawn.sh" << 'EOF'
sleep 300 &
echo "$!" >> "$2"
echo "$!" > "$1"
wait
EOF
gone() {
  pid=$(cat "$1" 2> /dev/null) || return 1
  [ -n "$pid" ] || return 1
  i=0
  while kill -0 "$pid" 2> /dev/null && [ "$i" -lt 10 ]; do i=$((i + 1)); sleep 1; done
  ! kill -0 "$pid" 2> /dev/null
}
new group-timeout "SCARCE_RUN_TIMEOUT=2"
sr run --target cp-1 --kind verification -- sh "$T/spawn.sh" "$D/grandchild" "$T/pids"
check "time limit: the command's own child is stopped too" '[ "$RC" -eq 10 ] && [ "$(field trial 8)" = timeout ] && gone "$D/grandchild"'
new group-term
(cd "$D/repo" && exec env HOME="$T/home" SCARCE_RUN_CONF="$CONF" "$SH" "$SR" run --target cp-1 --kind verification -- sh "$T/spawn.sh" "$D/grandchild" "$T/pids") > "$D/out" 2>&1 &
pid=$!
echo "$pid" >> "$T/pids"
i=0
until [ -s "$D/grandchild" ] || [ "$i" -ge 30 ]; do i=$((i + 1)); sleep 1; done
kill -TERM "$pid"
RC=0
wait "$pid" || RC=$?
check "TERM: the command's own child is stopped too" '[ "$RC" -eq 1 ] && [ "$(field close 15)" = "exit=143" ] && gone "$D/grandchild"'

echo "scarce-run: verify"
new verify
sr verify --resource dev-a
check "outside a launch: refused, exit 3, with the fix" '[ "$RC" -eq 3 ] && out_has "^scarce-run: refused \[verify\] this command uses resource dev-a, and SCARCE_RUN_ID is not set" && out_has "scarce-run.sh run --target <target> --kind <kind> --resource dev-a -- <command>"'
RUN_ENV="SCARCE_RUN_HUMAN=1"
sr verify --resource dev-a
check "the human's override: exit 0, and nothing printed" '[ "$RC" -eq 0 ] && [ ! -s "$D/out" ]'
sr run --target cp-1 --kind verification --resource dev-a -- "$SH" "$SR" verify --resource dev-a
check "inside a launch on the resource: allowed" '[ "$RC" -eq 0 ]'
id=$(field open 3)
sr run --target cp-2 --kind verification --resource dev-a -- "$SH" "$SR" verify --resource dev-b --command bench-run
check "inside a launch on another resource: refused, so the trial fails" '[ "$RC" -eq 10 ] && log_has "refused \[verify\] bench-run uses resource dev-b, and launch .* is on resource dev-a, not dev-b"'
RUN_ENV="SCARCE_RUN_ID=$id"
sr verify --resource dev-a
check "a closed launch: refused" '[ "$RC" -eq 3 ] && out_has "launch $id is closed"'
RUN_ENV="SCARCE_RUN_ID=20000101T000000Z-1"
sr verify --resource dev-a
check "an id that the ledger does not know: refused" '[ "$RC" -eq 3 ] && out_has "names no launch in the ledger"'
sr open --target cp-3 --kind verification --resource dev-a
id=$(cat "$D/out")
RUN_ENV="SCARCE_RUN_ID=$id"
sr verify --resource dev-a
check "a launch from open, still open: allowed" '[ "$RC" -eq 0 ] && [ ! -s "$D/out" ]'
sr close "$id" --exit 0
sr verify --resource "dev a"
check "verify: a resource with a blank is a usage error" '[ "$RC" -eq 4 ]'
sr verify dev-a
check "verify: a stray argument is a usage error" '[ "$RC" -eq 4 ]'
check "verify records nothing" '[ "$(events open)" -eq 3 ] && fields_ok'

echo "scarce-run: the gate holds the key"
new keys "SCARCE_KEYS='
# resource variable command
bench BENCH_TOKEN printf %s made-up-token-42
broken BENCH_TOKEN false
'" "SCARCE_RESULT_CMD='env > \"$T/keys/result-env\"'"
seen() { sr run --target "$1" --kind verification --resource "$2" -- sh -c 'printf "%s" "${BENCH_TOKEN:-none}" > "$1"' sh "$D/seen.$1"; }
seen cp-1 bench
check "a launch on the resource: its command gets the key" '[ "$RC" -eq 0 ] && [ "$(cat "$D/seen.cp-1")" = made-up-token-42 ]'
check "the key is in no ledger line, log or verdict" '! grep -r -q made-up-token-42 "$D/state" "$D/out" && log_has "^=== keys given: 1"'
check "nor in the result command's environment" '[ -s "$D/result-env" ] && ! grep -q made-up-token-42 "$D/result-env"'
seen cp-2 other
check "a launch on another resource gets no key" '[ "$RC" -eq 0 ] && [ "$(cat "$D/seen.cp-2")" = none ]'
seen cp-3 broken
check "a key that cannot be had: the command does not start, the trial is aborted" '[ "$RC" -eq 1 ] && [ ! -e "$D/seen.cp-3" ] && [ "$(field trial 7)" = aborted ] && out_has "^note: the key BENCH_TOKEN for resource broken could not be had"'
check "and the launch is closed" '[ "$(events open)" -eq "$(events close)" ]'
new keys-bad "SCARCE_KEYS='bench 9TOKEN printf x'"
sr run --target cp-1 --kind verification --resource bench -- true
check "a key line with a bad variable name: exit 4 before a launch opens" '[ "$RC" -eq 4 ] && out_has "not a variable name" && [ ! -e "$LEDGER" ]'

echo "scarce-run: shims"
new shims "SCARCE_GUARD_COMMANDS='
# name resource
bench-run bench
flash-tool bench
old-tool bench
'"
mkdir -p "$D/real" "$D/shims"
printf '#!/bin/sh\necho "REAL bench-run $*"\n' > "$D/real/bench-run"
printf '#!/bin/sh\necho mine\n' > "$D/shims/flash-tool"
chmod 755 "$D/real/bench-run" "$D/shims/flash-tool"
sr shims --dir "$D/shims"
check "one shim per command; a file that is not a shim is left as it is: exit 1" '[ "$RC" -eq 1 ] && [ -x "$D/shims/bench-run" ] && [ -x "$D/shims/old-tool" ] && [ "$(sed -n 2p "$D/shims/flash-tool")" = "echo mine" ] && out_has "left .*/flash-tool as it is"'
# RUN_ENV is split at blanks: PATH goes in it without the folders that have one.
SAFE_PATH=$(printf '%s\n' "$PATH" | tr ':' '\n' | grep -v '[[:space:]]' | paste -s -d : -)
SP="$D/shims:$D/real:$SAFE_PATH"
shim() { # PATH, arguments: the bench-run shim by its path; sets RC, output in $D/out
  RC=0
  p=$1
  shift
  # shellcheck disable=SC2086
  (cd "$D/repo" && env HOME="$T/home" SCARCE_RUN_CONF="$CONF" SCARCE_RUN_ID= SCARCE_RUN_HUMAN= PATH="$p" ${RUN_ENV:-} \
    "$SH" "$D/shims/bench-run" "$@") > "$D/out" 2>&1 || RC=$?
  RUN_ENV=
}
shim "$SP" cp-1
check "outside a launch the shim refuses: exit 3, the real command does not run" '[ "$RC" -eq 3 ] && out_has "refused \[verify\] bench-run uses resource bench" && ! out_has REAL'
RUN_ENV="SCARCE_RUN_HUMAN=1"
shim "$SP" cp-1
check "the human's override runs the real command" '[ "$RC" -eq 0 ] && out_has "^REAL bench-run cp-1$"'
RUN_ENV="PATH=$SP"
sr run --target cp-1 --kind verification --resource bench -- bench-run cp-1 --fast
check "inside a launch on its resource: the real command runs, called by name" '[ "$RC" -eq 0 ] && log_has "^REAL bench-run cp-1 --fast$"'
RUN_ENV="PATH=$SP"
sr run --target cp-2 --kind verification --resource other -- bench-run cp-2
check "inside a launch on another resource: refused, so the trial fails" '[ "$RC" -eq 10 ] && log_has "refused \[verify\] bench-run" && ! log_has "^REAL"'
sr shims --dir "$D/shims2"
ln -s "$D/shims" "$D/shimlink"
RUN_ENV="SCARCE_RUN_HUMAN=1"
shim "$D/shimlink:$D/shims:$D/shims2:$D/real:$PATH" cp-1
check "other shim folders and a link to this one are skipped: no loop" '[ "$RC" -eq 0 ] && out_has "^REAL bench-run cp-1$"'
RUN_ENV="SCARCE_RUN_HUMAN=1"
shim "$D/shims:$D/shims2:/usr/bin:/bin" cp-1
check "no real command on PATH: exit 127" '[ "$RC" -eq 127 ] && out_has "no bench-run on PATH besides the shims"'
echo "SCARCE_GUARD_COMMANDS='bench-run bench-b'" >> "$CONF"
sr shims --dir "$D/shims"
check "run again: a dropped command's shim is removed, a file that is not ours is kept" '[ "$RC" -eq 0 ] && [ ! -e "$D/shims/old-tool" ] && out_has "^removed: .*/old-tool" && [ "$(sed -n 2p "$D/shims/flash-tool")" = "echo mine" ]'
RUN_ENV="PATH=$SP"
sr run --target cp-3 --kind verification --resource bench -- bench-run cp-3
check "and the rewritten shim guards the new resource" '[ "$RC" -eq 10 ] && log_has "uses resource bench-b, and launch .* is on resource bench, not bench-b"'
echo "SCARCE_GUARD_COMMANDS='../bench-run bench'" >> "$CONF"
sr shims --dir "$D/shims3"
check "a name with a slash: exit 4, nothing written" '[ "$RC" -eq 4 ] && [ ! -e "$D/shims3" ]'
echo "SCARCE_GUARD_COMMANDS='bench-run'" >> "$CONF"
sr shims --dir "$D/shims3"
check "a line with no resource: exit 4" '[ "$RC" -eq 4 ] && [ ! -e "$D/shims3" ]'
sr shims
check "shims needs --dir: exit 4" '[ "$RC" -eq 4 ]'

echo "scarce-run: G6 ramp-up brief"
brief() { # class, globs [, status]: the template with every placeholder filled, in $D/briefs
  f="$D/briefs/$1.md"
  rm -f "$f"
  "$SH" "$BC" new "$1" --dir "$D/briefs" --targets "$2" --resource default > /dev/null
  sed -e 's/<higher or lower>/lower/' -e '/^- None:/d' -e 's/<[^<>]*>/9 of 10 on the bench/g' \
    -e "s/^status: draft/status: ${3:-checked}/" "$f" > "$f.tmp"
  mv "$f.tmp" "$f"
}
probe() { sr check --target "$1" --kind probe --question "does it turn at the door" --prediction "yes" --change "turn one step later"; }
new g6-off
sr check --target alpha-walk-1 --kind verification
check "off without SCARCE_BRIEF_DIR: no brief is asked for" '[ "$RC" -eq 0 ] && ! out_has "G6"'
sr status
check "off: status has no brief column" '! out_has "brief"'
new g6 "SCARCE_BRIEF_DIR='$T/g6/briefs'" "SCARCE_BRIEF_EXEMPT='
# kinds that were known before briefs
^legacy-
  ^old-walk-[0-9]+\$
'"
probe alpha-walk-1
check "a probe on a target with no brief: refused, exit 3" '[ "$RC" -eq 3 ] && out_has "refused \[G6\] alpha-walk-1 is covered by no checked ramp-up brief"'
check "the refusal names the command that starts a brief and what is still allowed" 'out_has "sh dev/lib/brief-check.sh new <class> --targets \"alpha-walk-1\" --resource default" && out_has "Baseline and recording runs are allowed meanwhile"'
sr check --target alpha-walk-1 --kind verification
check "a verification with no brief: refused" '[ "$RC" -eq 3 ] && out_has "\[G6\] alpha-walk-1 .* a verification run"'
sr run --target alpha-walk-1 --kind verification -- true
check "run is refused before it opens a launch" '[ "$RC" -eq 3 ] && [ "$(events open)" -eq 0 ]'
sr run --target alpha-walk-1 --kind baseline --measure 4 -- true
check "a baseline run is allowed with no brief" '[ "$RC" -eq 0 ] && [ "$(events open)" -eq 1 ]'
sr check --target alpha-walk-1 --kind recording
check "a recording run is allowed with no brief" '[ "$RC" -eq 0 ]'
brief alpha-walk 'alpha-walk-*' draft
probe alpha-walk-1
check "a draft brief does not count" '[ "$RC" -eq 3 ] && out_has "\[G6\]"'
brief alpha-walk 'alpha-walk-*'
probe alpha-walk-1
check "a checked brief that covers the target: the probe is allowed" '[ "$RC" -eq 0 ] && out_has "^allowed: kind=probe"'
sr check --target alpha-walk-1 --kind verification
check "and so is a verification" '[ "$RC" -eq 0 ]'
sr check --target beta-backtest-1 --kind verification
check "a target that the brief's globs do not match: refused" '[ "$RC" -eq 3 ] && out_has "\[G6\] beta-backtest-1 "'
sr check --target alpha-walk-2 --target beta-backtest-1 --kind verification
check "a launch on two targets: only the one with no brief is named" '[ "$RC" -eq 3 ] && out_has "\[G6\] beta-backtest-1 " && ! out_has "\[G6\] alpha-walk-2 "'
sr check --target legacy-7 --kind verification
check "a target that SCARCE_BRIEF_EXEMPT matches needs no brief" '[ "$RC" -eq 0 ]'
sr check --target old-walk-12 --kind verification
check "an exempt pattern after a comment line, indented" '[ "$RC" -eq 0 ]'
sr check --target old-walk-12b --kind verification
check "an exempt pattern is a regex, anchored as written" '[ "$RC" -eq 3 ] && out_has "\[G6\] old-walk-12b "'
passes legacy-7
sr status
check "status names each target's brief, or that it is exempt" 'out_has " brief  *next$" && out_has "^alpha-walk-1 .* alpha-walk  *-$" && out_has "^legacy-7 .* (exempt)  *-$"'
sr status --target beta-backtest-1
check "status: a target with no brief" 'out_has "^beta-backtest-1 .* none  *-$"'
sed '/^- Demonstration:/d' "$D/briefs/alpha-walk.md" > "$D/briefs/alpha-walk.tmp"
mv "$D/briefs/alpha-walk.tmp" "$D/briefs/alpha-walk.md"
probe alpha-walk-1
check "status: checked on a brief that fails its check does not count" '[ "$RC" -eq 3 ] && out_has "\[G6\]"'
new g6-relative "SCARCE_BRIEF_DIR=dev/briefs"
brief alpha-walk 'alpha-walk-*'
mkdir -p "$D/repo/dev"
mv "$D/briefs" "$D/repo/dev/briefs"
sr check --target alpha-walk-1 --kind verification
check "a relative SCARCE_BRIEF_DIR starts at the worktree's top folder" '[ "$RC" -eq 0 ]'
sr check --target beta-backtest-1 --kind verification
check "and a target outside its briefs is still refused" '[ "$RC" -eq 3 ] && out_has "\[G6\]"'

echo "scarce-run: G7 untrusted tier"
tier() { sr tier --target "$1" --tier "$2" --result "$3" --case "${4:-the door opens from the left}"; }
kind() { # target, kind: the gate alone
  sr check --target "$1" --kind "$2"
  [ "$RC" -eq 0 ]
}
new g7 "SCARCE_STREAK_LIMIT=9"
fails cp-1 door 2
probe cp-1
check "no tier line: scarce fails alone refuse nothing" '[ "$RC" -eq 0 ] && ! out_has "G7"'
sr status
check "no tier line: status says nothing about a tier" '! out_has "tier"'
tier cp-1 sim pass
check "tier: one ledger line, the tier in kind and the case in note" '[ "$RC" -eq 0 ] && out_has "^tier recorded: sim pass on cp-1" && [ "$(events tier)" -eq 1 ] && [ "$(field tier 5)" = cp-1 ] && [ "$(field tier 6)" = sim ] && [ "$(field tier 7)" = pass ] && [ "$(field tier 15)" = "case: the door opens from the left" ]'
check "tier: the header and the 15 fields are kept" 'fields_ok && [ "$(head -1 "$LEDGER")" = "$HEADER" ]'
probe cp-1
check "scarce fails before the tier's pass do not count" '[ "$RC" -eq 0 ]'
fails cp-1 door
probe cp-1
check "a tier pass, then one scarce fail: allowed" '[ "$RC" -eq 0 ] && ! out_has "G7"'
fails cp-1 door
check "the verdict of the second fail says the tier is untrusted" 'out_has "^target cp-1: .*Tier sim UNTRUSTED \[G7\]: baseline and recording runs only"'
probe cp-1
check "a tier pass, then two scarce fails: a probe is refused, exit 3" '[ "$RC" -eq 3 ] && out_has "^refused \[G7\] cp-1: tier sim is UNTRUSTED: it passed cp-1 (case: the door opens from the left), and the scarce verifier then failed cp-1 2 times in a row"'
check "the refusal says what clears it and what is still allowed" 'out_has "tier --target cp-1 --tier sim --result fail" && out_has "Baseline and recording runs are allowed meanwhile" && out_has "SCARCE_RUN_HUMAN=1 sh dev/lib/scarce-run.sh tier --target cp-1 --tier sim --trust"'
check "a verification is refused too" '! kind cp-1 verification && [ "$RC" -eq 3 ] && out_has "\[G7\] cp-1: .* a verification run"'
check "a baseline is allowed" 'kind cp-1 baseline'
check "a recording is allowed" 'kind cp-1 recording'
opened=$(events open)
sr run --target cp-1 --kind verification -- true
check "run is refused as check is, and opens nothing" '[ "$RC" -eq 3 ] && out_has "\[G7\]" && [ "$(events open)" -eq "$opened" ]'
sr run --target cp-1 --kind recording -- true
check "a recording run goes through" '[ "$(events open)" -eq $((opened + 1)) ]'
tier cp-1 sim pass
fails cp-1 door
check "a scarce pass clears it, and the count starts again" 'allowed cp-1'
fails cp-1 door
sr status
check "status: the target's row and one line for the tier" 'out_has "^cp-1 .* baseline or recording only (tier sim untrusted)$" && out_has "^tier sim is UNTRUSTED: it passed cp-1 .* Clear: reproduce the failure in tier sim"'
check "with no brief, another target is not affected" 'allowed cp-2'
tier cp-1 sim pass "the door, once more"
check "one more tier pass does not clear it" '[ "$RC" -eq 0 ] && out_has "Tier sim UNTRUSTED" && ! allowed cp-1 && out_has "(case: the door, once more)"'
RUN_ENV="SCARCE_RUN_HUMAN=1"
sr unpark --target cp-1 --note "the human looked at the bench"
check "unpark does not clear it" '[ "$RC" -eq 0 ] && ! allowed cp-1 && out_has "\[G7\]"'
lines=$(events tier)
sr tier --target cp-1 --tier sim --trust --note "the bench was miswired, not the tier"
check "--trust without SCARCE_RUN_HUMAN=1: exit 3, nothing recorded" '[ "$RC" -eq 3 ] && out_has "the human.s decision" && [ "$(events tier)" -eq "$lines" ]'
check "and the tier stays untrusted" '! allowed cp-1'
RUN_ENV="SCARCE_RUN_HUMAN=1"
sr tier --target cp-1 --tier sim --trust
check "--trust needs --note" '[ "$RC" -eq 4 ] && [ "$(events tier)" -eq "$lines" ]'
RUN_ENV="SCARCE_RUN_HUMAN=1"
sr tier --target cp-1 --tier sim --trust --note "the bench was miswired, not the tier"
check "--trust by the human: recorded in the ledger" '[ "$RC" -eq 0 ] && [ "$(field tier 7)" = trust ] && [ "$(field tier 15)" = "the bench was miswired, not the tier" ] && fields_ok'
check "and it clears the tier" 'allowed cp-1 && ! out_has "UNTRUSTED"'
sr tier --target cp-1 --tier sim --result maybe
check "tier: --result is pass or fail" '[ "$RC" -eq 4 ]'
sr tier --target cp-1 --result pass
check "tier: --tier is required" '[ "$RC" -eq 4 ]'
sr tier --target cp-1 --tier sim --trust --result pass --note "both"
check "tier: --trust does not go with --result" '[ "$RC" -eq 4 ]'
sr tier --help
check "tier: --help" '[ "$RC" -eq 0 ] && out_has "scarce-run.sh tier "'

new g7-clear "SCARCE_STREAK_LIMIT=9"
tier cp-1 sim pass
fails cp-1 door 2
check "untrusted before the tier reproduces the failure" '! allowed cp-1'
tier cp-1 sim fail
check "a tier fail (it reproduces the failure) clears it" '[ "$RC" -eq 0 ] && ! out_has "UNTRUSTED" && allowed cp-1'
tier cp-1 sim pass
check "the tier passes again after the fix: nothing is refused" 'allowed cp-1'
fails cp-1 door
check "then one scarce fail: allowed" 'allowed cp-1'
fails cp-1 door
check "then a second one: untrusted again" '! allowed cp-1 && out_has "\[G7\]"'

new g7-reset "SCARCE_STREAK_LIMIT=9"
tier cp-1 sim pass
fails cp-1 door
passes cp-1
fails cp-1 door
check "a scarce pass in between resets the count" 'allowed cp-1 && ! out_has "G7"'
fails cp-1 door
check "two fails in a row after that pass: refused" '! allowed cp-1 && out_has "\[G7\]"'

new g7-aborted "SCARCE_STREAK_LIMIT=9"
tier cp-1 sim pass
fails cp-1 door
for _ in 1 2; do
  printf 'cp-1\taborted\t\t\tdevice busy\n' > "$D/results"
  sr run --target cp-1 --kind verification -- true
done
check "aborted trials are not counted" '[ "$(events trial)" -eq 3 ] && allowed cp-1'
fails cp-1 door
check "and they do not reset the count" '! allowed cp-1 && out_has "\[G7\]"'

new g7-two "SCARCE_STREAK_LIMIT=9"
tier cp-1 sim pass
fails cp-1 door
tier cp-1 replay pass "the recorded walk replays"
fails cp-1 door
check "two tiers: only the one with two fails after its pass is untrusted" '! allowed cp-1 && out_has "tier sim is UNTRUSTED" && ! out_has "tier replay"'
tier cp-1 sim fail
check "clearing one tier leaves the other its own count" 'allowed cp-1'
fails cp-1 door
check "the other tier is untrusted after its own second fail" '! allowed cp-1 && out_has "tier replay is UNTRUSTED: it passed cp-1 (case: the recorded walk replays)" && ! out_has "tier sim"'
tier cp-2 replay pass
check "a tier is tracked per target" 'allowed cp-2'

new g7-limit "SCARCE_STREAK_LIMIT=9" "SCARCE_TIER_FAILS=1"
tier cp-1 sim pass
fails cp-1 door
check "SCARCE_TIER_FAILS sets the count" '! allowed cp-1 && out_has "failed cp-1 1 times in a row"'
new g7-zero "SCARCE_TIER_FAILS=0"
sr status
check "SCARCE_TIER_FAILS must be 1 or more" '[ "$RC" -eq 4 ]'

new g7-class "SCARCE_STREAK_LIMIT=9" "SCARCE_BRIEF_DIR='$T/g7-class/briefs'" "SCARCE_BRIEF_EXEMPT='
^legacy-
'"
brief alpha-walk 'alpha-walk-*'
brief beta-backtest 'beta-backtest-*'
tier alpha-walk-1 sim pass
fails alpha-walk-1 door 2
probe alpha-walk-2
check "class scope: a sibling target that the same brief covers is refused" '[ "$RC" -eq 3 ] && out_has "^refused \[G7\] alpha-walk-2: tier sim is UNTRUSTED: it passed alpha-walk-1 .* (the same class, alpha-walk)" && ! out_has "G6"'
check "class scope: the sibling's baseline is allowed" 'kind alpha-walk-2 baseline'
probe beta-backtest-1
check "class scope: a target of another brief is not affected" '[ "$RC" -eq 0 ]'
sr status --target alpha-walk-2
check "status: the sibling's row and the tier's line" 'out_has "^alpha-walk-2 .* alpha-walk  *baseline or recording only (tier sim untrusted)$" && out_has "^tier sim is UNTRUSTED: it passed alpha-walk-1 "'
sr status --target beta-backtest-1
check "status: no tier line for a class it does not reach" '! out_has "UNTRUSTED"'
tier legacy-7 sim pass
fails legacy-7 door 2
check "an exempt target has no class: only that target is refused" '! allowed legacy-7 && out_has "\[G7\] legacy-7: " && allowed legacy-8'
tier alpha-walk-1 sim fail
probe alpha-walk-2
check "class scope: the tier's fail clears the whole class" '[ "$RC" -eq 0 ]'

new g7-older "SCARCE_RATE_WINDOW=4"
passes cp-1 2
tier cp-1 sim fail
tier cp-1 sim pass
passes cp-1
sr status --target cp-1
check "tier lines do not touch the pass run, the rate or acceptance" 'out_has "^cp-1  *open  *0/3  *0/1  *100% (3/3)  *yes  *no  *-$"'
fails cp-2 walk 2
tier cp-2 sim fail
fails cp-2 walk
sr check --target cp-2 --kind verification
check "tier lines do not touch the streak: G2 stops as before" '[ "$RC" -eq 3 ] && out_has "\[G2\] cp-2 is STOPPED (streak 3/3 at walk" && ! out_has "G7"'
tier cp-3 sim pass
sr status
check "status lists a target that has only a tier line" '[ "$RC" -eq 0 ] && out_has "^cp-3  *open  *0/3 "'

echo "scarce-run: where the ledger and the config are"
D="$T/default"
mkdir -p "$D"
git init -q "$D/proj"
git -C "$D/proj" -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false commit -q --allow-empty -m init
git -C "$D/proj" worktree add -q "$D/side" > /dev/null 2>&1
(cd "$D/side" && env HOME="$T/home" XDG_STATE_HOME="$D/xdg" SCARCE_RUN_CONF= "$SH" "$SR" run --target cp-1 --kind verification -- true) > "$D/out" 2>&1
LEDGER="$D/xdg/agent-harness/proj/scarce-runs.tsv"
check "default ledger: the state dir, named for the main worktree" '[ -s "$LEDGER" ] && [ -d "$D/xdg/agent-harness/proj/logs" ]'
check "cwd is the worktree the launch came from" 'case "$(field open 10)" in */default/side) true ;; *) false ;; esac'
mkdir -p "$D/proj/dev"
echo "SCARCE_LEDGER='$D/from-main.tsv'" > "$D/proj/dev/scarce-run.conf"
(cd "$D/side" && env HOME="$T/home" XDG_STATE_HOME="$D/xdg" SCARCE_RUN_CONF= "$SH" "$SR" run --target cp-1 --kind verification -- true) > "$D/out" 2>&1
check "a worktree without the config uses the main worktree's" '[ -s "$D/from-main.tsv" ]'
new example
RUN_ENV="SCARCE_RUN_CONF=$T/no-such.conf"
sr status
check "SCARCE_RUN_CONF naming no file: exit 4" '[ "$RC" -eq 4 ]'
CONF="$SCRIPT_DIR/../dev/scarce-run.conf.example"
LEDGER="$T/xdg/agent-harness/repo/scarce-runs.tsv"
sr run --target cp-1 --kind verification -- true
check "the example config loads, and leaves the ledger at its default" '[ "$RC" -eq 0 ] && [ "$(events trial)" -eq 1 ]'

echo "scarce-run-hook:"
H="$T/hook"
mkdir -p "$H/bare" "$H/nopat/dev" "$H/broken/dev"
git init -q "$H/proj"
mkdir -p "$H/proj/dev" "$H/proj/src"
cat > "$H/proj/dev/scarce-run.conf" << 'EOF'
SCARCE_RAW_PATTERNS='
  ^(\./)?bench-run( |$)
  ^make +device-test( |$)
'
EOF
echo "SCARCE_STREAK_LIMIT=3" > "$H/nopat/dev/scarce-run.conf"
printf 'SCARCE_RAW_PATTERNS="never closed\nif then fi (\n' > "$H/broken/dev/scarce-run.conf"

hook_json() { # cwd, command [, tool name]
  python3 -c 'import json, sys
print(json.dumps({"session_id": "s", "hook_event_name": "PreToolUse", "cwd": sys.argv[1],
    "tool_name": sys.argv[3] if len(sys.argv) > 3 else "Bash", "tool_input": {"command": sys.argv[2]}}))' "$@"
}
hook() { # cwd, command [, tool name]; sets RC, stdout in $H/out, stderr in $H/err
  hook_json "$@" > "$H/in"
  hook_raw
}
hook_raw() { # the hook on $H/in
  RC=0
  # shellcheck disable=SC2086
  env HOME="$T/home" SCARCE_RUN_CONF= ${RUN_ENV:-} "$SH" "$HOOK" < "$H/in" > "$H/out" 2> "$H/err" || RC=$?
  RUN_ENV=
}
quiet() { [ "$RC" -eq 0 ] && [ ! -s "$H/out" ] && [ ! -s "$H/err" ]; }

hook "$H/proj" "bench-run cp-1 --trials 3"
check "the raw command is refused: exit 2, reason on stderr only" '[ "$RC" -eq 2 ] && [ ! -s "$H/out" ] && grep -q "bench-run cp-1 --trials 3" "$H/err"'
check "the reason names the gate command and the rule" 'grep -q "sh dev/lib/scarce-run.sh run --target" "$H/err" && grep -q "\.agents/rules/scarce-runs\.md" "$H/err"'
hook "$H/proj/src" "bench-run cp-1"
check "the config is found from a subfolder" '[ "$RC" -eq 2 ]'
hook "$H/proj" "cd src && DEBUG=1 ./bench-run cp-1 2>&1 | tail -n 5"
check "a raw command in a later segment, behind an assignment: refused" '[ "$RC" -eq 2 ]'
hook "$H/proj" "for i in 1 2 3; do make device-test; done"
check "inside a loop, by the second pattern: refused" '[ "$RC" -eq 2 ]'
hook "$H/proj" "$(printf 'cd src\nnohup bench-run cp-1 &')"
check "on a later line, behind nohup: refused" '[ "$RC" -eq 2 ]'
hook "$H/proj" 'sh dev/lib/scarce-run.sh run --target cp-1 --kind probe --question "does it pass; bench-run was flaky (twice)" --prediction p --change c -- bench-run cp-1'
check "the wrapped command is allowed, whatever its question says" 'quiet'
hook "$H/proj" "$(printf 'sh "$CLAUDE_PROJECT_DIR/dev/lib/scarce-run.sh" run --target cp-1 --kind baseline \\\n  -- bench-run cp-1')"
check "the wrapped command on two lines is allowed" 'quiet'
hook "$H/proj" "sh dev/lib/scarce-run.sh status; bench-run cp-1"
check "a raw command after a gate command is still refused" '[ "$RC" -eq 2 ]'
hook "$H/proj" "SCARCE_RUN_HUMAN=1 bench-run cp-1"
check "the human's override is allowed" 'quiet'
hook "$H/proj" "grep -rn 'bench-run' docs && git commit -m 'bench-run: fix a flag'"
check "naming the command is not running it" 'quiet'
hook "$H/proj" "ls -la && make test"
check "other commands are allowed" 'quiet'
hook "$H/proj" "bench-run cp-1" Write
check "another tool is not looked at" 'quiet'
hook "$H/bare" "bench-run cp-1"
check "no config: allowed" 'quiet'
hook "$H/nopat" "bench-run cp-1"
check "a config with no patterns: allowed" 'quiet'
hook "$H/broken" "bench-run cp-1"
check "a config that does not load: allowed" '[ "$RC" -eq 0 ]'
RUN_ENV="SCARCE_RUN_CONF=$H/proj/dev/scarce-run.conf"
hook "$H/bare" "bench-run cp-1"
check "SCARCE_RUN_CONF names the config" '[ "$RC" -eq 2 ]'
RUN_ENV="SCARCE_RUN_CONF=$SCRIPT_DIR/../dev/scarce-run.conf.example"
hook "$H/bare" "tools/bench-run cp-1"
check "the example config refuses nothing until a pattern is uncommented" 'quiet'
printf 'this is not JSON' > "$H/in"
hook_raw
check "input that is not JSON: fails open" 'quiet'
: > "$H/in"
hook_raw
check "empty input: fails open" 'quiet'
printf '{"cwd": 5, "tool_input": "bench-run"}' > "$H/in"
hook_raw
check "JSON of another shape: fails open" 'quiet'
RC=0
"$SH" "$HOOK" --help > "$H/out" 2>&1 < /dev/null || RC=$?
check "--help" '[ "$RC" -eq 0 ] && grep -q "PreToolUse" "$H/out"'

echo "scarce-run-hook --cli agy (Antigravity's field names and JSON refusal):"
agy_json() { # cwd, command [, tool name]
  python3 -c 'import json, sys
print(json.dumps({"conversationId": "c", "hookEventName": "PreToolUse", "cwd": sys.argv[1],
    "toolCall": {"name": sys.argv[3] if len(sys.argv) > 3 else "run_command",
                 "args": {"CommandLine": sys.argv[2], "WaitMsBeforeAsync": 0}}}))' "$@"
}
agy() { # cwd, command [, tool name]; sets RC, stdout in $H/out, stderr in $H/err
  agy_json "$@" > "$H/in"
  RC=0
  env HOME="$T/home" SCARCE_RUN_CONF= "$SH" "$HOOK" --cli agy < "$H/in" > "$H/out" 2> "$H/err" || RC=$?
}
agy_field() { python3 -c 'import json, sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))' "$H/out" "$1"; }
passes() { [ "$RC" -eq 0 ] && [ "$(cat "$H/out")" = "{}" ] && [ ! -s "$H/err" ]; }

agy "$H/proj" "bench-run cp-1 --trials 3"
check "the raw command is refused: exit 0, decision deny in JSON on stdout" '[ "$RC" -eq 0 ] && [ "$(agy_field decision)" = deny ] && [ ! -s "$H/err" ]'
check "the reason names the command, the gate command and the rule" 'agy_field reason | grep -q "bench-run cp-1 --trials 3" && agy_field reason | grep -q "sh dev/lib/scarce-run.sh run --target" && agy_field reason | grep -q "scarce-runs\.md"'
agy "$H/proj" "cd src && DEBUG=1 ./bench-run cp-1 2>&1 | tail -n 5"
check "a raw command in a later segment: refused" '[ "$(agy_field decision)" = deny ]'
agy "$H/proj" "sh dev/lib/scarce-run.sh run --target cp-1 --kind baseline -- bench-run cp-1"
check "the wrapped command passes with {}" 'passes'
agy "$H/proj" "SCARCE_RUN_HUMAN=1 bench-run cp-1"
check "the human override passes" 'passes'
agy "$H/proj" "ls -la"
check "another command passes" 'passes'
agy "$H/proj" "bench-run cp-1" read_file
check "another tool passes" 'passes'
agy "$H/bare" "bench-run cp-1"
check "no config: fails open with {}" 'passes'
hook_json "$H/proj" "bench-run cp-1" > "$H/in"
RC=0
env HOME="$T/home" SCARCE_RUN_CONF= "$SH" "$HOOK" --cli agy < "$H/in" > "$H/out" 2> "$H/err" || RC=$?
check "Claude Code's input under --cli agy: fails open with {}" 'passes'
agy "$H/proj" "bench-run cp-1"
cp "$H/in" "$H/agy-in"
RC=0
env HOME="$T/home" SCARCE_RUN_CONF= "$SH" "$HOOK" < "$H/agy-in" > "$H/out" 2> "$H/err" || RC=$?
check "Antigravity's input without --cli: fails open, quietly" 'quiet'
RC=0
"$SH" "$HOOK" --cli other > "$H/out" 2>&1 < /dev/null || RC=$?
check "--cli with an unknown name is a usage error" '[ "$RC" -eq 4 ]'

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
