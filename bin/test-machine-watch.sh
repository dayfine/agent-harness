#!/bin/sh
# Smoke test for dev/lib/machine-watch.sh: the wrapper finds its program, the
# screen has its sections, and --alert pushes through notify. The logic is
# tested in dev/lib/machine_watch_test.py. A made-up process table and a fake
# notify.sh; the real state folder is never touched.
# Run with: sh bin/test-machine-watch.sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MW="$SCRIPT_DIR/../dev/lib/machine-watch.sh"
PASS=0
FAIL=0
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
ok() { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1 [$2]"; fi; }

SNAP="/bin/zsh -c source /home/u/.claude/shell-snapshots/s.sh && while :; do :; done"
cat > "$T/ps" <<PS
    1     0     1   0.0   1000  0 10-00:00:00 /sbin/init
  300     1   300  80.0   2000  0    01:34:38 $SNAP
  301     1   301  70.0   2000  0    01:34:38 $SNAP
  302     1   302   0.5   2000  0    01:34:38 /usr/bin/some-daemon
PS
cat > "$T/notify" <<NOTIFY
#!/bin/sh
echo "\$*" >> "$T/notify.calls"
echo "notify: sent"
NOTIFY
mw() { # options; sets RC, OUT
  RC=0
  OUT=$(env HOME="$T/home" XDG_STATE_HOME="$T/state" HEAVY_RUN_CONF="$T/none" HEAVY_STATE="$T/heavy" \
    BOARD_SESSIONS_DIR="$T/none" MACHINE_WATCH_PS="$T/ps" MACHINE_WATCH_NOTIFY="$T/notify" \
    MACHINE_WATCH_NOW=1768219200 MACHINE_LOAD_X=1000 MACHINE_MEM_FREE_PCT=0 MACHINE_DISK_FREE_GB=0 TZ=UTC \
    "$@" sh "$MW" $OPTS 2>&1) || RC=$?
}
mkdir -p "$T/home"

echo "machine-watch: the screen"
OPTS="--no-du"
mw
check "exit 0, with every section" '[ "$RC" -eq 0 ] && for s in "^machine  load" "^BY SESSION" "^ORPHANS (1)" "^HEAVY JOBS open (0)" "^WRONG (0)"; do printf "%s\n" "$OUT" | grep -q "$s" || exit 1; done'
check "the two loops are one orphan, with the command that stops them" 'printf "%s\n" "$OUT" | grep -q "2 processes, no parent: 150% cpu for 1h34m" && printf "%s\n" "$OUT" | grep -q "fix: kill 300 301"'
check "the daemon is not listed" '! printf "%s\n" "$OUT" | grep -q some-daemon.*fix'
mw MACHINE_ORPHAN_MINUTES=120
check "MACHINE_ORPHAN_MINUTES is read" 'printf "%s\n" "$OUT" | grep -q "^ORPHANS (0)"'
mw MACHINE_DISK_FREE_GB=100000000
check "a limit that is crossed is listed under WRONG" 'printf "%s\n" "$OUT" | grep -q "^WRONG (1)" && printf "%s\n" "$OUT" | grep -q "disk: .* free, under the"'

echo "machine-watch: --alert"
OPTS="--alert"
mw
check "one needs-you push for the orphan, keyed by the day and its first pid" '[ "$RC" -eq 0 ] && [ "$(wc -l < "$T/notify.calls" | tr -d " ")" -eq 1 ] && grep -q "^send --kind needs-you --project machine --key machine-orphan-20260112-300 2 processes, no parent.*Fix: kill 300 301" "$T/notify.calls"'
check "what notify said is printed" '[ "$OUT" = "notify: sent" ]'
rm -f "$T/notify.calls"
mw MACHINE_ORPHAN_MINUTES=120
check "nothing wrong: nothing sent, nothing printed" '[ "$RC" -eq 0 ] && [ ! -e "$T/notify.calls" ] && [ -z "$OUT" ]'

echo "machine-watch: the session budget"
SID=11111111-2222-3333-4444-555555555555
cat > "$T/ps" <<PS
    1     0     1   0.0    1000  0 10-00:00:00 /sbin/init
  300     1   300 700.0 9000000  0    01:34:38 python3 /w/fit.py --key SECRETARG
  301     1   301 300.0    2000  0    01:34:38 /g/gamepilot_daemon --serial x
  302     1   302 900.0    2000  0    01:34:38 python3 /w/of-no-session.py
PS
cat > "$T/environ" <<ENVIRON
  300 python3 /w/fit.py --key SECRETARG TOKEN=SECRETENV CLAUDE_CODE_SESSION_ID=$SID
  301 /g/gamepilot_daemon --serial x TOKEN=SECRETENV CLAUDE_CODE_SESSION_ID=$SID
  302 python3 /w/of-no-session.py TOKEN=SECRETENV
ENVIRON
cat > "$T/notices" <<NOTICES
#!/bin/sh
echo "\$PWD \$*" >> "$T/notices.calls"
NOTICES
mkdir -p "$T/sessions" "$T/proj"
printf '{"pid": %s, "sessionId": "%s", "cwd": "%s", "name": "fits"}' "$$" "$SID" "$T/proj" > "$T/sessions/1.json"
rm -rf "$T/state" "$T/notify.calls"
budget() { # options, seconds; a check at that second with budgets of 400% and 6 GB
  OPTS=$1
  mw BOARD_SESSIONS_DIR="$T/sessions" MACHINE_WATCH_ENVIRON="$T/environ" MACHINE_WATCH_NOTICES="$T/notices" \
    MACHINE_SESSION_CPU=400 MACHINE_SESSION_MEM_GB=6 MACHINE_WATCH_NOW=$((1768219200 + $2))
}
budget --no-du 0
check "the screen marks a session over both budgets, found by its environment" 'printf "%s\n" "$OUT" | grep -q "^  fits  *1000%  *9.2G  *2  OVER cpu  OVER memory"'
budget "--enforce --dry-run" 0
check "--dry-run says at once what it would do, and keeps and sends nothing" 'printf "%s\n" "$OUT" | grep -q "would lower to the lowest priority: 300 python3 fit.py$" && [ ! -e "$T/state/agent-harness/machine-session-over.json" ] && [ ! -e "$T/notify.calls" ] && [ ! -e "$T/notices.calls" ]'
budget --enforce 0
check "the first check over budget does nothing" '[ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ ! -e "$T/notify.calls" ]'
budget --enforce 600
check "the second lowers the busy process, not the daemon and not a process of no session" 'printf "%s\n" "$OUT" | grep -q "session fits (11111111): 700% cpu over its 400% budget; would lower to the lowest priority: 300 python3 fit.py$"'
check "memory is pushed to the human, and the owner is told of both by a notice in its folder" 'grep -q "^send --kind needs-you .*--key machine-session-mem-11111111-20260112 session fits .*holds 9.2G" "$T/notify.calls" && [ "$(wc -l < "$T/notify.calls" | tr -d " ")" -eq 1 ] && [ "$(grep -c "/proj post machine-watch: session fits" "$T/notices.calls")" -eq 2 ]'
check "no environment and no argument is shown, sent or kept" '! printf "%s\n" "$OUT" | grep -q SECRET && ! grep -rq SECRET "$T/state" "$T/notify.calls" "$T/notices.calls"'
budget "--alert --no-du --dry-run" 0
check "--dry-run with --alert or without --enforce: exit 4" '[ "$RC" -eq 4 ]'

echo "machine-watch: the command line"
OPTS="--frob"
mw
check "unknown option: exit 4" '[ "$RC" -eq 4 ]'
OPTS="--help"
mw
check "--help prints the manual" '[ "$RC" -eq 0 ] && printf "%s\n" "$OUT" | grep -q "MACHINE_ORPHAN_CPU"'
ln -s "$MW" "$T/link.sh"
RC=0; OUT=$(env MACHINE_WATCH_PS="$T/ps" HEAVY_STATE="$T/heavy" HEAVY_RUN_CONF="$T/none" sh "$T/link.sh" --no-du 2>&1) || RC=$?
check "run through a symlink, it still finds its program" '[ "$RC" -eq 0 ] && printf "%s\n" "$OUT" | grep -q "^ORPHANS"'

echo ""
echo "machine-watch: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
