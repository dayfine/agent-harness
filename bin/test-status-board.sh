#!/bin/sh
# Tests for dev/lib/status-board.sh. Offline: made-up transcripts, a made-up session registry,
# ledger and quota log, a fake gh and a fake notify.sh that record their arguments. HOME and
# the XDG folders point into a temp dir, and the clock is fixed, so ages are exact.
# Run with: sh bin/test-status-board.sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
B="$SCRIPT_DIR/../dev/lib/status-board.sh"
N="$SCRIPT_DIR/../dev/lib/notify.sh"
PASS=0
FAIL=0

for tool in python3 git; do
  command -v "$tool" >/dev/null 2>&1 || { echo "status-board: SKIP, $tool not installed"; exit 0; }
done

T="$(mktemp -d)"
WATCH_PID=""
trap '[ -z "$WATCH_PID" ] || kill -KILL "$WATCH_PID" 2>/dev/null; rm -rf "$T"' EXIT

ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1 -- $2"; FAIL=$((FAIL + 1)); }
has() { if printf '%s\n' "$2" | grep -q -F -- "$3"; then ok "$1"; else bad "$1" "expected '$3' in: $2"; fi; }
hasnt() { if printf '%s\n' "$2" | grep -q -F -- "$3"; then bad "$1" "unexpected '$3' in: $2"; else ok "$1"; fi; }
is() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got '$2', expected '$3'"; fi; }

unset BOARD_PROJECTS BOARD_SESSION_WINDOW_MIN BOARD_CONTEXT_BUDGET BOARD_TRANSCRIPTS_DIR BOARD_SESSIONS_DIR \
  BOARD_ATTENTION_FILE BOARD_PR_AUTHOR BOARD_GH_CACHE_SEC BOARD_HANDOFF_GLOB STATUS_BOARD_CONF STATUS_BOARD_NOW \
  BOARD_QUOTA_LOG BOARD_QUOTA_CRITICAL_HOURS BOARD_QUOTA_CRITICAL_PCT STATUS_BOARD_NOTIFY \
  BOARD_QUOTA_RUNAWAY_X BOARD_QUOTA_RUNAWAY_HOURS BOARD_QUOTA_ALERT_FAST \
  NOTIFY_ATTENTION_FILE NOTIFY_DISCORD_WEBHOOK_URL NOTIFY_DISCORD_WEBHOOK_FILE NOTIFY_DISCORD_MENTION \
  SCARCE_RUN_CONF SCARCE_LEDGER GH HANDOFF_TZ NO_COLOR CLAUDE_CONFIG_DIR FAKE_GH_FAIL \
  BOARD_CLIS BOARD_CODEX_DIR BOARD_CONTEXT_BUDGET_CODEX CODEX_HOME
mkdir -p "$T/home" "$T/config" "$T/state/agent-harness/beta" "$T/bin" "$T/fake" "$T/sessions"
export HOME="$T/home" XDG_CONFIG_HOME="$T/config" XDG_STATE_HOME="$T/state" FAKE="$T/fake"
export NOTIFY_DESKTOP=0
# The made-up week of the runaway tests runs at 4%/h over its last 3 hours, which is runaway by default (4 times the
# even 0.6%/h); the tests of the other states set the bar out of reach, and the runaway tests
# set it back.
export BOARD_QUOTA_RUNAWAY_X=100

NOW=$(python3 -c 'import calendar; print(calendar.timegm((2026, 1, 12, 12, 0, 0)))')
# iso <seconds before NOW> -> that moment as 2026-01-12T11:59:00Z
iso() { python3 -c 'import sys, time
print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(int(sys.argv[1]) - int(sys.argv[2]))))' "$NOW" "$1"; }
# written <seconds before NOW> <file>: set the file's last write time
written() { python3 -c 'import os, sys
t = int(sys.argv[1]) - int(sys.argv[2]); os.utime(sys.argv[3], (t, t))' "$NOW" "$1" "$2"; }

# run [VAR=value ...] command...: sets OUT, ERR, RC
run() {
  RC=0
  OUT=$(env "$@" 2>"$T/err") || RC=$?
  ERR=$(cat "$T/err")
}
board() { run STATUS_BOARD_NOW="$NOW" GH="$T/bin/gh" sh "$B" --config "$T/board.conf" "$@"; }
# line <text>: the first output line with that text; row <text>: its line number (0 if none)
line() { printf '%s\n' "$OUT" | grep -F -- "$1" | head -1; }
row() { printf '%s\n' "$OUT" | grep -n -F -- "$1" | head -1 | cut -d: -f1 | grep . || echo 0; }
calls() { if [ -f "$FAKE/gh.calls" ]; then wc -l < "$FAKE/gh.calls" | tr -d ' '; else echo 0; fi; }

# ---- fixtures: two projects ----
G="git -c user.name=test -c user.email=test@example.invalid"
mkdir -p "$T/alpha/dev/notes" "$T/alpha/dev/lib" "$T/beta"
git init -q "$T/alpha"
git -C "$T/alpha" checkout -q -b feature/login
$G -C "$T/alpha" commit -q --allow-empty -m init
git -C "$T/alpha" remote add origin git@github.com:example-org/alpha.git
git -C "$T/alpha" worktree add -q "$T/alpha-side" -b side
printf 'newer\n' > "$T/alpha/dev/notes/next-session-priorities-2026-01-10.md"
written 600 "$T/alpha/dev/notes/next-session-priorities-2026-01-10.md"
printf 'older by name, written later\n' > "$T/alpha/dev/notes/next-session-priorities-2026-01-08.md"

cat > "$T/board.conf" <<EOF
BOARD_PROJECTS="
$T/alpha
$T/beta
$T/gone
"
BOARD_TRANSCRIPTS_DIR="$T/tr"
BOARD_SESSIONS_DIR="$T/sessions"
BOARD_CONTEXT_BUDGET=150000
EOF

# ---- fixtures: transcripts and the session registry ----
# transcript <file> <cwd> <branch> <context tokens> [more JSON lines...]; a line given as
# FILLER becomes one 300 KB line (too long to pass as an argument on Linux).
transcript() {
  mkdir -p "$(dirname "$1")"
  python3 - "$@" <<'EOF'
import json, sys
out, cwd, branch, context = sys.argv[1:5]
usage = {"input_tokens": 1000, "cache_read_input_tokens": int(context) - 3000,
         "cache_creation_input_tokens": 2000, "output_tokens": 50}
with open(out, "w") as f:
    f.write(json.dumps({"type": "user", "cwd": cwd, "gitBranch": branch,
                        "message": {"role": "user", "content": "a made-up prompt"}}) + "\n")
    f.write(json.dumps({"type": "assistant", "cwd": cwd, "gitBranch": branch,
                        "message": {"role": "assistant", "usage": usage}}) + "\n")
    for more in sys.argv[5:]:
        if more == "FILLER":
            more = json.dumps({"type": "user", "message": {"content": "x" * 300000}})
        f.write(more + "\n")
EOF
}

transcript "$T/tr/-p-alpha/alpha001-aaaa.jsonl" "$T/alpha" feature/login 171000 \
  '{"type": "ai-title", "aiTitle": "Title the registry name beats"}' \
  '{"type": "pr-link", "prRepository": "example-org/alpha", "prNumber": 7}' \
  '{"type": "system", "subtype": "turn_duration", "pendingBackgroundAgentCount": 2}' \
  "{\"type\": \"system\", \"subtype\": \"away_summary\", \"timestamp\": \"$(iso 300)\", \"content\": \"Made-up recap: the form validates, two tests are left.\"}"
written 12 "$T/tr/-p-alpha/alpha001-aaaa.jsonl"
transcript "$T/tr/-p-alpha/alpha001-aaaa/subagents/agent-a1.jsonl" "$T/alpha" feature/login 42000
printf '{"agentType": "Explore", "description": "find the validators"}\n' > "$T/tr/-p-alpha/alpha001-aaaa/subagents/agent-a1.meta.json"
written 3 "$T/tr/-p-alpha/alpha001-aaaa/subagents/agent-a1.jsonl"

transcript "$T/tr/-p-beta/beta0001-bbbb.jsonl" "$T/beta" "" 42000 '{"type": "ai-title", "aiTitle": "Beta cleanup"}'
written 240 "$T/tr/-p-beta/beta0001-bbbb.jsonl"
transcript "$T/tr/-p-beta/old00001-cccc.jsonl" "$T/beta" "" 50000 '{"type": "ai-title", "aiTitle": "Old made-up session"}'
written 7200 "$T/tr/-p-beta/old00001-cccc.jsonl"
transcript "$T/tr/-p-beta/stale001-dddd.jsonl" "$T/beta" "" 60000
written 7200 "$T/tr/-p-beta/stale001-dddd.jsonl"
transcript "$T/tr/-p-beta/dead0001-eeee.jsonl" "$T/beta" "" 70000 '{"type": "ai-title", "aiTitle": "Dead made-up session"}'
written 7200 "$T/tr/-p-beta/dead0001-eeee.jsonl"
# Only the tail is read: a 999k line lies more than 256 KB before the end of both files.
transcript "$T/tr/-p-beta/big00001-ffff.jsonl" "$T/beta" "" 999000 FILLER
written 30 "$T/tr/-p-beta/big00001-ffff.jsonl"
transcript "$T/tr/-p-beta/big00002-ffff.jsonl" "$T/beta" "" 999000 FILLER \
  '{"type": "assistant", "cwd": "/made/up/gamma", "message": {"usage": {"input_tokens": 64000}}}'
written 30 "$T/tr/-p-beta/big00002-ffff.jsonl"

sh -c 'exit 0' &
DEAD_PID=$!
wait "$DEAD_PID" || true
cat > "$T/sessions/$$.json" <<EOF
{"pid": $$, "sessionId": "alpha001-aaaa", "cwd": "$T/alpha", "name": "login form", "kind": "interactive",
 "status": "busy", "statusUpdatedAt": $(( (NOW - 180) * 1000 )), "startedAt": $(( (NOW - 9000) * 1000 ))}
EOF
cat > "$T/sessions/second.json" <<EOF
{"pid": $$, "sessionId": "stale001-dddd", "cwd": "$T/beta", "kind": "bg", "status": "busy",
 "statusUpdatedAt": $(( (NOW - 8000) * 1000 ))}
EOF
cat > "$T/sessions/$DEAD_PID.json" <<EOF
{"pid": $DEAD_PID, "sessionId": "dead0001-eeee", "cwd": "$T/beta", "name": "Dead made-up session", "status": "busy"}
EOF
printf 'not json\n' > "$T/sessions/broken.json"

# ---- fixtures: ledgers, the scarce-run script, PRs ----
HEADER=$(printf 'time\tevent\tid\tresource\ttarget\tkind\tresult\tat\tmeasure\tcwd\tsession\tquestion\tprediction\tchange\tnote')
# ledger_row <file> <seconds before NOW> <event> <id> <resource> <target> <kind> <note>, as
# dev/lib/scarce-run.sh writes them: one open line per target, park and unpark with no id.
ledger_row() { printf '%s\t%s\t%s\t%s\t%s\t%s\t\t\t\t\t\t\t\t\t%s\n' "$(iso "$2")" "$3" "$4" "$5" "$6" "$7" "$8" >> "$1"; }
printf 'SCARCE_LEDGER="%s"\n' "$T/ledger-alpha.tsv" > "$T/alpha/dev/scarce-run.conf"
printf '%s\n' "$HEADER" > "$T/ledger-alpha.tsv"
ledger_row "$T/ledger-alpha.tsv" 11520 park "" "" target-b "" "second streak stop"
ledger_row "$T/ledger-alpha.tsv" 900 open L0 bench target-c baseline ""
ledger_row "$T/ledger-alpha.tsv" 800 close L0 bench target-c baseline ""
ledger_row "$T/ledger-alpha.tsv" 720 open L1 bench target-a probe ""
ledger_row "$T/ledger-alpha.tsv" 720 open L1 bench target-d probe ""
# beta has no config: its ledger is at the default path
printf '%s\n' "$HEADER" > "$T/state/agent-harness/beta/scarce-runs.tsv"
ledger_row "$T/state/agent-harness/beta/scarce-runs.tsv" 90000 park "" "" target-z "" ""
# shellcheck disable=SC2016  # the two fake scripts below are written out as they are
printf '#!/bin/sh\n[ "$1" = status ] && echo "target target-a: open (made up: 2 pass, 1 fail)"\n' > "$T/alpha/dev/lib/scarce-run.sh"

cat > "$T/bin/gh" <<'EOF'
#!/bin/sh
# Fake gh: records the call, then prints the PR list of the repo, or fails when told to.
echo call >> "$FAKE/gh.calls"
printf '%s\n' "$*" >> "$FAKE/gh.args"
if [ "${FAKE_GH_FAIL:-}" = 1 ]; then echo "HTTP 502: Bad Gateway (made up)" >&2; exit 1; fi
repo=""
while [ $# -gt 0 ]; do [ "$1" = --repo ] && repo=$2; shift; done
cat "$FAKE/prs-$(printf '%s' "$repo" | tr / _).json"
EOF
chmod +x "$T/bin/gh"
LONG_TITLE=$(awk 'BEGIN { while (i++ < 30) printf "a long title " }')
cat > "$FAKE/prs-example-org_alpha.json" <<EOF
[{"number": 7, "title": "Login form: validate the email field", "isDraft": false, "updatedAt": "$(iso 2460)",
  "headRefName": "feature/login", "reviewDecision": "APPROVED",
  "statusCheckRollup": [{"__typename": "CheckRun", "status": "COMPLETED", "conclusion": "SUCCESS"},
                        {"__typename": "StatusContext", "state": "SUCCESS"}]},
 {"number": 8, "title": "$LONG_TITLE", "isDraft": true, "updatedAt": "$(iso 90000)", "reviewDecision": "",
  "statusCheckRollup": [{"status": "COMPLETED", "conclusion": "SUCCESS"}, {"status": "COMPLETED", "conclusion": "FAILURE"}]},
 {"number": 9, "title": "Rate limit the API", "isDraft": false, "updatedAt": "$(iso 30)", "reviewDecision": "",
  "statusCheckRollup": [{"status": "IN_PROGRESS", "conclusion": ""}]},
 {"number": 10, "title": "Notes only", "isDraft": true, "updatedAt": "$(iso 30)", "statusCheckRollup": []}]
EOF

run NOTIFY_NOW=$((NOW - 2700)) sh "$N" send --kind needs-you --project beta --key ask1 "pick a split point for target-z"

echo "status-board: needs you"
board
is "exit 0" "$RC" 0
is "nothing on stderr" "$ERR" ""
has "counts every source" "$OUT" "NEEDS YOU (4)"
has "a parked target is listed with its age" "$(line 'target-b')" "3h12m  parked alpha"
has "and its note" "$(line 'target-b')" "target-b: second streak stop"
has "a ledger at the default path is read" "$(line 'target-z')" "1d01h  parked beta"
has "an open attention item is listed with its key" "$(line 'pick a split point')" "[ask1]"
has "and its age" "$(line 'pick a split point')" "45m  ask    beta"
has "a ready PR with green checks is listed" "$(line 'ready, checks green')" "41m  pr     alpha"
hasnt "a ready PR still running is not" "$OUT" "#9 ready, checks green"
if [ "$(row 'parked beta')" -lt "$(row 'parked alpha')" ] && [ "$(row 'parked alpha')" -lt "$(row 'pick a split point')" ] \
  && [ "$(row 'pick a split point')" -lt "$(row 'ready, checks green')" ]; then ok "oldest first"; else bad "order" "$OUT"; fi

echo "status-board: running"
has "an open launch is listed" "$(line 'target-a')" "12m  alpha"
has "with its resource and every target" "$(line 'target-a')" "bench            target-a target-d "
has "and its kind" "$(line 'target-a')" " probe"
hasnt "a closed launch is not" "$OUT" "target-c"
has "session counts" "$OUT" "sessions: 5 main (alive or written in the last 15 min), 1 sub, 1 OVER 150k, 1 STALE"
has "a session over budget is marked" "$(line 'login form')" "171k OVER"
has "with the time since its last write" "$(line 'login form')" "12s  busy 3m"
hasnt "the registry name beats the transcript title" "$OUT" "Title the registry name beats"
has "a session's label has its project in front" "$(line 'login form')" "busy 3m     alpha · login form"
printf '# made-up names\nalpha001\tthe form work\n' > "$T/names.tsv"
run STATUS_BOARD_NOW="$NOW" GH="$T/bin/gh" REPORT_NAMES_FILE="$T/names.tsv" sh "$B" --config "$T/board.conf"
has "a label from the names file replaces the title" "$(line 'the form work')" "busy 3m     alpha · the form work"
hasnt "and the title is gone" "$OUT" "login form"
board
has "project, branch, PR and pending agents" "$OUT" "alpha  feature/login  main  PR#7  agents:2"
has "the recap is shown with its age" "$OUT" "recap 5m ago: Made-up recap: the form validates"
has "a subagent shows its type and description" "$(line 'find the validators')" "- sub Explore: find the validators"
has "and its context and age" "$(line 'find the validators')" "42k          3s"
if [ "$(row 'login form')" -lt "$(row 'find the validators')" ] && [ "$(row 'find the validators')" -lt "$(row 'Beta cleanup')" ]; then
  ok "subagents sit under their main session"; else bad "grouping" "$OUT"; fi
has "a session with no registry entry takes the transcript title" "$(line 'Beta cleanup')" "42k          4m  -"
hasnt "under budget is not marked" "$(line 'Beta cleanup')" "OVER"
hasnt "a session outside the window is not listed" "$OUT" "Old made-up session"
has "a live session is listed however old its transcript" "$(line 'stale001')" "60k       2h00m  busy STALE"
has "a background session is marked" "$OUT" "beta  -  main(bg)"
hasnt "a registry entry whose process is gone is not listed" "$OUT" "Dead made-up session"
hasnt "only the tail of a transcript is read" "$OUT" "999k"
has "what is not in the tail is a question mark" "$(line 'big00001')" "    ?         "
has "the latest usage line wins" "$(line 'big00002')" "64k"

echo "status-board: projects, PRs, scarce targets"
has "branch, newest handoff by name, worktrees" "$(line 'handoff 2026-01-10')" "feature/login"
has "handoff age in days" "$(line 'handoff 2026-01-10')" "(2d)"
has "linked worktrees" "$(line 'handoff 2026-01-10')" "worktrees 1"
has "a project that is no repo" "$(line 'handoff none')" "not a git repo"
has "a missing project is one skipped line" "$(line 'gone')" "skipped (no such directory)"
has "PR line: ready, green, age, review, title" "$(line '#7   ')" "#7     ready ci:ok      41m  [approved] Login form: validate the email field"
has "draft with a failed check" "$(line '#8 ')" "#8     draft ci:fail"
has "checks still running" "$(line '#9 ')" "#9     ready ci:run"
has "no checks" "$(line '#10 ')" "#10    draft ci:none"
has "a project with no remote is one skipped line" "$OUT" "beta: skipped (no origin remote)"
has "gh is asked for the author's open PRs" "$(cat "$FAKE/gh.args")" \
  "pr list --repo example-org/alpha --author @me --state open --json number,title,isDraft,statusCheckRollup,updatedAt,headRefName,reviewDecision --limit 50"
has "scarce-run status is shown under its project" "$OUT" "    target target-a: open (made up: 2 pass, 1 fail)"
is "no line is wider than 100 columns" "$(printf '%s\n' "$OUT" | awk 'length($0) > 100' | wc -l | tr -d ' ')" 0
has "a long title is cut, not wrapped" "$(line '#8 ')x" "a long title ..x"
is "no colour when the output is not a terminal" "$(printf '%s\n' "$OUT" | grep -c "$(printf '\033')" || true)" 0

echo "status-board: gh"
is "one gh call for one repo" "$(calls)" 1
board
is "the answer is cached between runs" "$(calls)" 1
run STATUS_BOARD_NOW="$NOW" GH="$T/bin/gh" BOARD_GH_CACHE_SEC=0 BOARD_PR_AUTHOR=someone sh "$B" --config "$T/board.conf"
is "no cache with BOARD_GH_CACHE_SEC=0" "$(calls)" 2
has "BOARD_PR_AUTHOR is passed on" "$(tail -1 "$FAKE/gh.args")" "--author someone"
run STATUS_BOARD_NOW="$NOW" GH="$T/bin/gh" BOARD_GH_CACHE_SEC=0 FAKE_GH_FAIL=1 sh "$B" --config "$T/board.conf"
is "a failing gh is not a failure" "$RC" 0
has "it is one skipped line with the reason" "$OUT" "alpha: skipped (gh error: HTTP 502"
has "and the rest is drawn" "$OUT" "NEEDS YOU (3)"
run STATUS_BOARD_NOW="$NOW" GH=no-such-gh sh "$B" --config "$T/board.conf"
is "a missing gh is not a failure" "$RC" 0
has "it is one skipped line" "$OUT" "PRS: skipped (gh not found)"
has "and NEEDS YOU says what was not checked" "$OUT" "ready PRs not checked: gh not found"
before=$(calls)
board --no-gh
has "--no-gh skips the section" "$OUT" "PRS: skipped (--no-gh)"
is "and calls nothing" "$(calls)" "$before"

echo "status-board: things clear"
run STATUS_BOARD_NOW="$NOW" BOARD_PROJECTS="$T/alpha-side" sh "$B" --config "$T/board.conf" --no-gh
has "a linked worktree reads the main worktree's config and ledger" "$(line 'target-b')" "parked alpha-side"
ledger_row "$T/ledger-alpha.tsv" 60 unpark "" "" target-b "" "split in two"
ledger_row "$T/ledger-alpha.tsv" 30 close L1 "" "" "" "exit=0"
run NOTIFY_NOW=$((NOW - 20)) sh "$N" resolve --key ask1
board --no-gh
hasnt "an unparked target is gone" "$OUT" "target-b"
hasnt "a closed launch is gone" "$OUT" "probe"
has "no launch is left" "$OUT" "launches: none open"
hasnt "a resolved item is gone" "$OUT" "pick a split point"
has "what is left" "$OUT" "NEEDS YOU (1)"

echo "status-board: config"
run STATUS_BOARD_NOW="$NOW" BOARD_CONTEXT_BUDGET=500000 sh "$B" --config="$T/board.conf" --no-gh
hasnt "the environment wins over the config file" "$OUT" "OVER"
run STATUS_BOARD_NOW="$NOW" STATUS_BOARD_CONF="$T/board.conf" sh "$B" --no-gh
has "STATUS_BOARD_CONF names the config" "$OUT" "3 project(s)"
run STATUS_BOARD_NOW="$NOW" XDG_STATE_HOME="$T/empty-state" sh "$B" --no-gh
is "no config: exit 0" "$RC" 0
has "no config: only the repo the script lives in" "$OUT" "1 project(s)"
has "named by its directory" "$(line 'worktrees')" "$(basename "$(cd "$SCRIPT_DIR/.." && pwd)" | cut -c1-20)"
has "no transcripts and no registry: one skipped line" "$OUT" "sessions: skipped"
has "no ledger: one skipped line" "$OUT" "launches: skipped"
has "no attention file is said" "$OUT" "no attention file yet"
has "no scarce-run script: one skipped line" "$OUT" "SCARCE TARGETS: skipped"

echo "status-board: usage"
board --bogus; is "unknown option" "$RC" 4
board --watch 0; is "--watch 0" "$RC" 4
board --watch soon; is "--watch needs a number" "$RC" 4
board --watch 5 --digest; is "--watch with --digest" "$RC" 4
run sh "$B" --config "$T/no-such.conf"; is "a named config that does not exist" "$RC" 4
run BOARD_CONTEXT_BUDGET=lots sh "$B" --config "$T/board.conf" --no-gh; is "a setting that is not a number" "$RC" 4
board --help; is "--help exits 0" "$RC" 0
has "and prints the usage" "$OUT" "--watch SECONDS"

echo "status-board: digest"
i=0
while [ "$i" -lt 40 ]; do
  i=$((i + 1))
  env NOTIFY_NOW=$((NOW - 100 - i)) sh "$N" send --kind needs-you --project beta --key "many$i" \
    "made-up need number $i, written long enough that forty of them cannot fit in one digest" >/dev/null 2>&1
done
board --digest
is "digest exits 0" "$RC" 0
has "digest counts the needs" "$OUT" "NEEDS YOU (42)"
has "digest lists them" "$OUT" "parked beta: target-z"
has "digest says what it left out" "$OUT" "more on the board"
has "digest: running" "$OUT" "RUNNING: 0 open launch(es), 5 session(s), 1 subagent(s), 1 over budget, 1 stale"
has "digest: projects" "$OUT" "PROJECTS: 2, oldest handoff 2d (alpha)"
has "digest: PRs" "$OUT" "PRS: 4 open, 2 ready, 1 failing"
has "digest: scarce targets" "$OUT" "SCARCE TARGETS: 1 parked in 2 ledger(s)"
chars=$(printf '%s' "$OUT" | wc -m | tr -d ' ')
if [ "$chars" -le 1500 ] && [ "$chars" -gt 1000 ]; then ok "digest is at most 1,500 characters ($chars)"; else bad "digest length" "$chars"; fi
hasnt "digest has no session names" "$OUT" "login form"
# shellcheck disable=SC2016
printf '#!/bin/sh\ncat > /dev/null\nfor a in "$@"; do case $a in @*) cp "${a#@}" "$FAKE/posted.json" ;; esac; done\nprintf 204\n' > "$T/bin/curl"
chmod +x "$T/bin/curl"
env STATUS_BOARD_NOW="$NOW" GH="$T/bin/gh" sh "$B" --config "$T/board.conf" --digest \
  | env NOTIFY_NOW="$NOW" NOTIFY_CURL="$T/bin/curl" NOTIFY_DISCORD_WEBHOOK_URL=https://hooks.invalid/w/made-up \
    sh "$N" send --kind info --project boards --key board-digest - >/dev/null 2>&1
has "the digest posts through notify.sh, lines kept" \
  "$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["content"])' "$FAKE/posted.json" | sed -n 2p)" "NEEDS YOU (42)"

echo "status-board: watch"
env STATUS_BOARD_NOW="$NOW" sh "$B" --config "$T/board.conf" --no-gh --watch 1 > "$T/watch.out" 2>&1 &
WATCH_PID=$!
i=0
until [ "$(grep -c "STATUS BOARD" "$T/watch.out" || true)" -ge 2 ] || [ "$i" -ge 20 ]; do sleep 1; i=$((i + 1)); done
kill -TERM "$WATCH_PID"
i=0
while kill -0 "$WATCH_PID" 2>/dev/null && [ "$i" -lt 5 ]; do sleep 1; i=$((i + 1)); done
if kill -0 "$WATCH_PID" 2>/dev/null; then
  bad "watch stops on TERM" "still running after 5 s"
else
  rc=0
  wait "$WATCH_PID" || rc=$?
  WATCH_PID=""
  is "watch stops on TERM with exit 0" "$rc" 0
fi
frames=$(grep -c "STATUS BOARD" "$T/watch.out" || true)
if [ "$frames" -ge 2 ]; then ok "watch redraws"; else bad "watch frames" "$frames in 20 s"; fi
has "watch says how to leave" "$(head -1 "$T/watch.out")" "every 1s, Ctrl-C to leave"

echo "status-board: on a terminal"
# on_terminal <frames> [VAR=value ...] command...: run the command on a pseudo-terminal, send
# it INT once it has drawn <frames> frames (or after 20 s), and print what came out as counts.
on_terminal() {
  python3 - "$@" <<'EOF'
import os, pty, re, select, signal, sys, time
frames, cmd = int(sys.argv[1]), ["env"] + sys.argv[2:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(cmd[0], cmd)
out, interrupted, started = b"", False, time.time()
while True:
    if not interrupted and (out.count(b"\x1b[H") >= frames or time.time() - started > 20):
        os.kill(pid, signal.SIGINT)
        interrupted = True
    if time.time() - started > 30:
        os.kill(pid, signal.SIGKILL)
    if select.select([fd], [], [], 0.2)[0]:
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            chunk = b""
        if not chunk:
            break
        out += chunk
status = os.waitpid(pid, 0)[1]
text = out.decode("utf-8", "replace")
lines = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", text).replace("\r", "").split("\n")
print("exit=%s clear=%d home=%d erase_line=%d erase_below=%d colour=%d widest=%d cut=%d" % (
    os.WEXITSTATUS(status) if os.WIFEXITED(status) else "signal", text.count("\x1b[2J"), text.count("\x1b[H"),
    min(1, text.count("\x1b[K")), min(1, text.count("\x1b[J")), min(1, len(re.findall(r"\x1b\[[0-9;]*m", text))),
    max(len(line) for line in lines), min(1, text.count("more lines: make the window taller"))))
EOF
}
facts=$(on_terminal 2 STATUS_BOARD_NOW="$NOW" COLUMNS=140 LINES=200 sh "$B" --config "$T/board.conf" --no-gh --watch 1)
has "watch stops on INT with exit 0" "$facts" "exit=0 "
has "watch clears the screen once" "$facts" " clear=1 "
if [ "$(printf '%s' "$facts" | sed 's/.* home=\([0-9]*\) .*/\1/')" -ge 2 ]; then ok "each frame starts at the top-left"; else bad "home" "$facts"; fi
has "each line is erased to its end, and the rest of the screen below" "$facts" " erase_line=1 erase_below=1 "
has "colour on a terminal" "$facts" " colour=1 "
has "100 columns at most on a wider terminal" "$facts" " widest=100 "
facts=$(on_terminal 1 STATUS_BOARD_NOW="$NOW" COLUMNS=80 LINES=12 NO_COLOR=1 sh "$B" --config "$T/board.conf" --no-gh --watch 1)
has "NO_COLOR turns colour off" "$facts" " colour=0 "
has "a narrow terminal gets narrower lines" "$facts" " widest=79 "
has "a short terminal gets a cut frame that says so" "$facts" " cut=1"
facts=$(on_terminal 1 STATUS_BOARD_NOW="$NOW" COLUMNS=140 LINES=200 sh "$B" --config "$T/board.conf" --no-gh --plain)
has "--plain turns colour off, and a single frame exits 0" "$facts" "exit=0 clear=0 home=0 erase_line=0 erase_below=0 colour=0 "

echo "status-board: plan quota"
# quota_log ROW...: write the quota log. A row is "AGO 5H_PCT 5H_RESETS WEEK_PCT WEEK_RESETS":
# seconds before NOW, then each window's percentage and its reset time in seconds after NOW.
# "-" is an empty field.
quota_log() {
  printf 'epoch\tfive_hour_pct\tfive_hour_resets\tseven_day_pct\tseven_day_resets\n' > "$T/quota.tsv"
  printf '%s\n' "$@" | awk -v now="$NOW" '
    function at(x) { return x == "-" ? "" : sprintf("%d", now + x) }
    function pct(x) { return x == "-" ? "" : x }
    { printf "%d\t%s\t%s\t%s\t%s\n", now - $1, pct($2), at($3), pct($4), at($5) }' >> "$T/quota.tsv"
}
cat > "$T/bin/notify" <<'EOF'
#!/bin/sh
# Fake notify.sh: keeps the arguments of each call, and answers as the real one does.
printf '%s\n' "$*" >> "$FAKE/notify.calls"
echo "notify: sent by a made-up sink"
EOF
chmod +x "$T/bin/notify"
# quota [VAR=value ...]: the board with the made-up log, the fake notify.sh and the options
# in QUOTA_OPTS
quota() {
  # shellcheck disable=SC2086  # QUOTA_OPTS is zero or more options
  run TZ=UTC STATUS_BOARD_NOW="$NOW" BOARD_QUOTA_LOG="$T/quota.tsv" STATUS_BOARD_NOTIFY="$T/bin/notify" \
    "$@" sh "$B" --config "$T/board.conf" --no-gh $QUOTA_OPTS
}
QUOTA_OPTS=""
second() { printf '%s\n' "$OUT" | sed -n 2p; }
sent() { if [ -f "$FAKE/notify.calls" ]; then wc -l < "$FAKE/notify.calls" | tr -d ' '; else echo 0; fi; }

# By hand. The week (604,800 s) started 30,240 s = 8.4 h ago, which is 5% of it, and resets in
# 574,560 s. 21% is used: 21 / 8.4 = 2.5%/h over the window. An hour ago it was 17%: 4.0%/h
# over the last hour. The other 79% take 79 / 2.5 = 31.6 h = 113,760 s at the window's pace,
# and that is 574,560 - 113,760 = 460,800 s = 5.33 days before the reset. 31.6 h is more than
# the 12 of CRITICAL, and so is the 19.75 h of the last hour's pace: FAST.
BY_HAND="QUOTA week 21% used, 5% elapsed, pace 2.5%/h (last hour 4.0%/h): out in ~32h, 5d before reset  FAST"
quota_log "3600 - - 17 574560" "1800 - - 19 574560" "0 - - 21 574560"
quota
is "exit 0" "$RC" 0
is "fast: used, elapsed, both paces, the projected end and its distance from the reset" "$(second)" "$BY_HAND"
hasnt "a window whose fields are empty has no line" "$OUT" "QUOTA 5h"
# Several sessions write the log, each the reading of its own last call: an idle one writes an
# old, lower percentage between fresh rows. Inside one window the highest reading so far stands,
# so these rows read as the ones above: 17% an hour ago, 21% now.
quota_log "3600 - - 17 574560" "2700 - - 12 574560" "1800 - - 21 574560" "900 - - 16 574560" "0 - - 19 574560"
quota
is "a lower reading between fresh rows is an old one: the window's highest stands" "$(second)" "$BY_HAND"
quota_log "3600 - - 17 574560" "1800 - - 19 574560" "0 - - 21 574560"
quota
has "a fast window is under NEEDS YOU" "$(line 'quota  plan')" "week FAST: 21% used, out in ~32h, 5d before reset"
quota BOARD_QUOTA_CRITICAL_HOURS=24
# 79 / 4.0 = 19.75 h at the last hour's pace: the sooner of the two ends is the one that counts.
has "BOARD_QUOTA_CRITICAL_HOURS moves the line between fast and critical" "$(second)" "last hour 4.0%/h: out in ~20h, 6d before reset  CRITICAL"
printf 'not a number\tx\ty\tz\tw\n\n%s\t\t\t99\t%s\n' "$((NOW + 60))" "$((NOW + 574560))" >> "$T/quota.tsv"
quota
is "a row that is no reading and a row later than now are passed over" "$(second)" "$BY_HAND"

# Half of each window has passed. Week: 40.5% in 84 h is 0.48%/h, the rest would take 123 h and
# the reset is in 84 h. 5-hour window: 20% in 2.5 h is 8%/h, the rest 10 h, the reset in 2.5 h.
quota_log "1200 18 9000 39.5 302400" "0 20 9000 40.5 302400"
quota
is "ok: the pace lasts to the reset" "$(second)" \
  "QUOTA week 40.5% used, 50% elapsed, pace 0.5%/h (last hour 3.0%/h): lasts to the reset in 4d  ok"
is "the 5-hour window is the next line" "$(printf '%s\n' "$OUT" | sed -n 3p)" \
  "QUOTA 5h 20% used, 50% elapsed, pace 8.0%/h (last hour 6.0%/h): lasts to the reset in 2h30m  ok"
hasnt "an ok window is not under NEEDS YOU" "$OUT" "quota  plan"

# The window's pace lasts, but 3% in the last half hour is 6%/h: the other 60% in 10 h.
quota_log "1800 - - 37 302400" "0 - - 40 302400"
quota
is "critical: out within 12 h at the last hour's pace, which the line then leads with" "$(second)" \
  "QUOTA week 40% used, 50% elapsed, last hour 6.0%/h: out in ~10h, 3d before reset  CRITICAL"
has "a critical window is under NEEDS YOU" "$(line 'quota  plan')" "week CRITICAL: 40% used, out in ~10h, 3d before reset"
is "no quota line is wider than 100 columns" "$(printf '%s\n' "$OUT" | grep '^QUOTA' | awk 'length($0) > 100' | wc -l | tr -d ' ')" 0
QUOTA_OPTS=--digest
quota
is "where there is room, the other pace is in the line too" "$(second)" \
  "quota week 40% used, 50% elapsed, last hour 6.0%/h (window 0.5%/h): out in ~10h, 3d before reset  CRITICAL"
QUOTA_OPTS=""
quota_log "0 - - 92 30240"
quota
is "critical: 90% used, whatever the pace" "$(second)" "QUOTA week 92% used, 95% elapsed, pace 0.6%/h: lasts to the reset in 8h24m  CRITICAL"
quota BOARD_QUOTA_CRITICAL_PCT=95
has "BOARD_QUOTA_CRITICAL_PCT moves that" "$(second)" "lasts to the reset in 8h24m  ok"
quota BOARD_QUOTA_CRITICAL_PCT=most
is "a threshold that is no number is a usage error" "$RC" 4

quota_log "2700 - - 21 574560"
quota
is "stale: the last reading and its age, no projection" "$(second)" "QUOTA week 21% used 45m ago, no newer reading  STALE"
hasnt "a stale window is not under NEEDS YOU" "$OUT" "quota  plan"
quota_log "1800 - - 21 574560"
quota
has "a reading of 30 minutes ago is still projected" "$(second)" "FAST"

quota_log "600 85 -300 - -"
quota
is "a window whose reset time has passed is shown as reset" "$(second)" \
  "QUOTA 5h 0% used: the window reset 5m ago, no reading since (last 85%, 10m ago)"
# The week reset 20 minutes ago: the row at 96% belongs to the window before, and the last
# hour's pace is the 1% of the 15 minutes between the two rows of this one.
quota_log "2400 - - 96 -1200" "900 - - 0 603600" "0 - - 1 603600"
quota
is "a reset between rows: only the rows of this window count" "$(second)" \
  "QUOTA week 1% used, 0% elapsed, pace 3.0%/h (last hour 4.0%/h): out in ~33h, 6d before reset  FAST"
quota_log "0 - - 1 604500"
quota
is "a window under 10 minutes old has no pace and is ok" "$(second)" "QUOTA week 1% used, 0% elapsed: no pace yet, resets in 7d  ok"

quota_log
quota
hasnt "a log with no reading: no line" "$OUT" "QUOTA"
rm -f "$T/quota.tsv"
quota
is "no log: exit 0" "$RC" 0
hasnt "and no line" "$OUT" "QUOTA"
is "the title is followed by the empty line" "$(second)" ""

quota_log "3600 - - 17 574560" "1800 - - 19 574560" "0 - - 21 574560"
QUOTA_OPTS=--digest
quota
is "the digest has the line under its title" "$(second)" "quota week 21% used, 5% elapsed, pace 2.5%/h (last hour 4.0%/h): out in ~32h, 5d before reset  FAST"
needs() { printf '%s\n' "$OUT" | sed -n 's/^NEEDS YOU (\([0-9]*\))$/\1/p'; }
with_fast=$(needs)
quota_log "0 - - 40 302400"
quota
is "and counts the window among the needs" "$with_fast" "$(($(needs) + 1))"
quota_log "3600 - - 17 574560" "1800 - - 19 574560" "0 - - 21 574560"

echo "status-board: --quota-alert"
QUOTA_OPTS=--quota-alert
quota
is "fast: no push unless asked" "$OUT$(sent)" "0"
quota BOARD_QUOTA_ALERT_FAST=1
is "fast: exit 0" "$RC" 0
is "fast: one push, keyed by the window, its reset time and the state" "$(cat "$FAKE/notify.calls")" \
  "send --kind needs-you --project quota --key quota-week-$((NOW + 574560))-fast week FAST: 21% used, out in ~32h, 5d before reset; pace 2.5%/h, last hour 4.0%/h; out 2026-01-13 19:36 UTC, resets 2026-01-19 03:36 UTC"
is "what notify.sh answered is printed" "$OUT" "notify: sent by a made-up sink"
rm -f "$FAKE/notify.calls"
quota_log "1800 - - 37 302400" "0 - - 40 302400"
quota
is "critical: one push with its own key" "$(cat "$FAKE/notify.calls")" \
  "send --kind needs-you --project quota --key quota-week-$((NOW + 302400))-critical week CRITICAL: 40% used, out in ~10h, 3d before reset; last hour 6.0%/h, window 0.5%/h; out 2026-01-12 22:00 UTC, resets 2026-01-16 00:00 UTC"
rm -f "$FAKE/notify.calls"
# The 5-hour window: 60% in 8,990 s is 24%/h, so the other 40% take 1 h 39 m and the reset is in
# 2 h 30 m. Its reset time is 10 s past a minute, and the key has it to the minute.
quota_log "0 60 9010 21 574560"
quota BOARD_QUOTA_ALERT_FAST=1
is "two windows, two pushes" "$(sent)" 2
has "the week first" "$(sed -n 1p "$FAKE/notify.calls")" "--key quota-week-$((NOW + 574560))-fast week FAST"
has "the 5-hour window has its key" "$(sed -n 2p "$FAKE/notify.calls")" "--key quota-5h-$((NOW + 9000))-critical 5h CRITICAL: 60% used, out in ~1h39m, 50m before reset"
rm -f "$FAKE/notify.calls"
# No runaway on one fast hour: 17% three hours ago and one hour ago, 21% now is 4.0%/h over the
# last hour but 4 / 3 = 1.3%/h over the last three, under 4 times the even 0.6%/h.
quota_log "10800 - - 17 574560" "3600 - - 17 574560" "0 - - 21 574560"
quota BOARD_QUOTA_RUNAWAY_X=4
is "one fast hour after two flat ones is no runaway" "$(sent)" 0
# Nor when the log does not reach back most of the three hours.
quota_log "3600 - - 17 574560" "1800 - - 19 574560" "0 - - 21 574560"
quota BOARD_QUOTA_RUNAWAY_X=4
is "an hour of log is too short to call a runaway" "$(sent)" 0
quota BOARD_QUOTA_RUNAWAY_X=4 BOARD_QUOTA_RUNAWAY_HOURS=1
is "BOARD_QUOTA_RUNAWAY_HOURS=1 judges by the last hour" "$(sent)" 1
rm -f "$FAKE/notify.calls"
# RUNAWAY: the week's last three hours ran at (21 - 9) / 3 = 4.0%/h, 6.7 times the even
# 100% / 168 h = 0.6%/h, and at the last hour's 4.0%/h it is out in ~20h, before the reset.
quota_log "10800 - - 9 574560" "3600 - - 17 574560" "1800 - - 19 574560" "0 - - 21 574560"
quota BOARD_QUOTA_RUNAWAY_X=4
is "runaway: one push, keyed by the window, its reset, the state and the day" "$(cat "$FAKE/notify.calls")" \
  "send --kind needs-you --project quota --key quota-week-$((NOW + 574560))-runaway-20260112 week RUNAWAY: 21% used, out in ~20h, 6d before reset; last hour 4.0%/h, window 2.5%/h, last 3h 4.0%/h; out 2026-01-13 07:45 UTC, resets 2026-01-19 03:36 UTC"
rm -f "$FAKE/notify.calls"
quota BOARD_QUOTA_RUNAWAY_X=7
is "under BOARD_QUOTA_RUNAWAY_X times the even pace it is not" "$(sent)" 0
QUOTA_OPTS=""
quota BOARD_QUOTA_RUNAWAY_X=4
has "the board's line says RUNAWAY" "$(second)" "out in ~20h, 6d before reset  RUNAWAY"
quota BOARD_QUOTA_RUNAWAY_X=4 BOARD_QUOTA_CRITICAL_HOURS=24
has "critical ranks above it" "$(second)" "CRITICAL"
# A window that runs fast in its last hour but lasts to the reset is no runaway: 5h at 40% after
# 4 of its 5 hours, 30%/h in the last hour, is out in 2h, after the reset in 1h.
quota_log "3600 - - - -" "3600 10 3600 - -" "0 40 3600 - -"
quota BOARD_QUOTA_RUNAWAY_X=1
has "fast in the last hour, but lasts to the reset: ok" "$(printf '%s\n' "$OUT" | grep 'QUOTA 5h')" "  ok"
QUOTA_OPTS=--quota-alert
quota_log "1200 18 9000 39.5 302400" "0 20 9000 40.5 302400"
quota
is "ok: nothing printed" "$OUT$ERR" ""
is "ok: exit 0" "$RC" 0
quota_log "2700 - - 21 574560"
quota
is "stale: nothing printed" "$OUT$ERR" ""
rm -f "$T/quota.tsv"
quota
is "no log: nothing printed" "$OUT$ERR" ""
is "no log: exit 0" "$RC" 0
is "and nothing was sent in the three" "$(sent)" 0
quota_log "0 - - 21 574560"
quota BOARD_QUOTA_ALERT_FAST=1 STATUS_BOARD_NOTIFY="$T/no-such-notify"
is "a missing notify.sh is said, and is not a failure" "$RC: $OUT" "0: status-board: not sent, no notify.sh beside this script"
QUOTA_OPTS="--quota-alert --digest"
quota
is "--quota-alert with --digest" "$RC" 4
# Through the real notify.sh: the item it opens stops a second push, and the board shows the
# window's own line in place of that item.
QUOTA_OPTS=--quota-alert
quota BOARD_QUOTA_ALERT_FAST=1 STATUS_BOARD_NOTIFY="$N" NOTIFY_NOW="$NOW"
has "the real notify.sh records the push" "$(grep -c "quota-week-$((NOW + 574560))-fast" "$T/state/agent-harness/attention.tsv")" 2
quota BOARD_QUOTA_ALERT_FAST=1 STATUS_BOARD_NOTIFY="$N" NOTIFY_NOW="$((NOW + 600))"
has "a second run is suppressed by the key" "$OUT" "suppressed, this key already has an open item (quota-week-$((NOW + 574560))-fast)"
QUOTA_OPTS=""
quota
hasnt "the board does not list the alert's item" "$OUT" "[quota-week-"
is "and has the window once under NEEDS YOU" "$(printf '%s\n' "$OUT" | grep -c 'week FAST: 21% used')" 1

echo "status-board: another CLI (BOARD_CLIS=\"claude codex\")"
# codex_session <file> <id> <parent> <cwd>: a made-up Codex session file, busy since 5 minutes
# ago, with one token count (180k context) whose 5-hour window is at 95% and week at 10%.
codex_session() {
  mkdir -p "$(dirname "$1")"
  python3 - "$NOW" "$@" <<'EOF'
import json, sys, time
now, out, ident, parent, cwd = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
iso = lambda ago: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now - ago))
usage = lambda total: {"input_tokens": total - 100, "cached_input_tokens": total // 2, "output_tokens": 100,
                       "total_tokens": total}
lines = [{"timestamp": iso(600), "type": "session_meta",
          "payload": {"id": ident, "cwd": cwd, "timestamp": iso(600), "git": {"branch": "feature/login"},
                      "parent_thread_id": parent or None}},
         {"timestamp": iso(300), "type": "event_msg", "payload": {"type": "task_started"}},
         {"timestamp": iso(200), "type": "event_msg",
          "payload": {"type": "token_count",
                      "info": {"total_token_usage": usage(250000), "last_token_usage": usage(180100),
                               "model_context_window": 258400},
                      "rate_limits": {"limit_id": "codex",
                                      "primary": {"used_percent": 95.0, "window_minutes": 300, "resets_at": now + 3600},
                                      "secondary": {"used_percent": 10.0, "window_minutes": 10080,
                                                    "resets_at": now + 500000}}}}]
with open(out, "w") as f:
    f.write("".join(json.dumps(line) + "\n" for line in lines))
EOF
}
CX="$T/codex/sessions/2026/01/12"
codex_session "$CX/rollout-2026-01-12T11-50-00-cx000001.jsonl" cx000001-made-up "" "$T/alpha"
codex_session "$CX/rollout-2026-01-12T11-50-00-cx000002.jsonl" cx000002-made-up cx000001-made-up "$T/alpha"
written 100 "$CX/rollout-2026-01-12T11-50-00-cx000001.jsonl"
written 90 "$CX/rollout-2026-01-12T11-50-00-cx000002.jsonl"
QUOTA_OPTS=""
quota BOARD_CODEX_DIR="$T/codex"
hasnt "without BOARD_CLIS no Codex session or plan is read" "$OUT" "codex"
quota BOARD_CODEX_DIR="$T/codex" BOARD_CLIS="claude codex"
has "a line per plan, each named" "$(second)" "QUOTA claude week 21% used"
has "Codex's 5-hour window, by the same rule" "$OUT" "QUOTA codex 5h 95% used"
has "and its week" "$OUT" "QUOTA codex week 10% used"
has "a critical Codex window is under NEEDS YOU" "$(line 'quota  plan')" "codex 5h CRITICAL: 95% used"
has "a sessions line per CLI" "$OUT" "sessions: codex 1 (written in the last 15 min), 1 sub, 2 OVER 150k"
has "Claude's line is still there" "$OUT" "sessions: claude 5 main (alive or written in the last 15 min), 1 sub"
has "the Codex session is listed with its CLI in the label" "$(line 'codex · alpha')" "180k OVER"
has "busy, with the age of its task" "$(line 'codex · alpha')" "busy 5m"
has "its project, branch and CLI under it" "$OUT" "alpha  feature/login  codex"
has "its subagent under it" "$OUT" "- sub: cx000002"
quota BOARD_CODEX_DIR="$T/codex" BOARD_CLIS="claude codex" BOARD_CONTEXT_BUDGET_CODEX=200000
hasnt "BOARD_CONTEXT_BUDGET_CODEX is Codex's budget" "$(line 'codex · alpha')" "OVER"
QUOTA_OPTS=--digest
quota BOARD_CODEX_DIR="$T/codex" BOARD_CLIS="claude codex"
has "the digest counts each CLI's sessions" "$OUT" "1 stale; codex 1 session(s), 1 subagent(s), 2 over budget"
QUOTA_OPTS=--quota-alert
rm -f "$FAKE/notify.calls"
quota BOARD_CODEX_DIR="$T/codex" BOARD_CLIS="claude codex"
has "--quota-alert pushes a Codex window with a key that names the plan" "$(cat "$FAKE/notify.calls")" \
  "--key quota-codex-5h-$((NOW + 3600))-critical codex 5h CRITICAL: 95% used"
QUOTA_OPTS=""
quota BOARD_CODEX_DIR="$T/no-codex" BOARD_CLIS="claude codex"
has "no Codex folder: no session, exit 0" "$RC: $(line 'sessions: codex')" "0:   sessions: codex none written in the last 15 min"
quota BOARD_CLIS="claude antigravity"
has "a CLI with no adapter is a note" "$OUT" "no adapter for antigravity"
quota BOARD_CODEX_DIR="$T/codex" BOARD_CLIS="codex"
hasnt "BOARD_CLIS without claude reads no Claude plan" "$OUT" "QUOTA claude"
hasnt "nor Claude's sessions" "$OUT" "sessions: claude"

echo "status-board: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
