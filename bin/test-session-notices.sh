#!/bin/sh
# Tests for dev/lib/session-notices.sh. Notices and marks live in a temp dir; the real state
# directory is never touched.
# Run with: sh bin/test-session-notices.sh    (TEST_SH=dash to run the script under dash)
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SN="$SCRIPT_DIR/../dev/lib/session-notices.sh"
SH=${TEST_SH:-sh}
PASS=0
FAIL=0
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

ok() { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1 -- got: $2"; }
is() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2"; fi; }
has() { case $2 in *"$3"*) ok "$1" ;; *) bad "$1" "$2" ;; esac; }

NOW=1800000000
export NOTICES_DIR="$T/notices"
sn() { NOTICES_NOW=$NOW "$SH" "$SN" "$@"; }
# hook <session> <cwd> [event]: the hook's output for that session
hook() { printf '{"session_id": "%s", "cwd": "%s", "hook_event_name": "%s", "tool_name": "Bash"}' "$1" "$2" "${3:-PostToolUse}" | sn hook; }
context() { python3 -c 'import json, sys
text = sys.stdin.read()
print(json.loads(text)["hookSpecificOutput"]["additionalContext"] if text.strip() else "")'; }
# The mark's time is compared with the files': put the notice files clearly after it.
later() { touch -t 203001010000 "$NOTICES_DIR"/*.tsv; }

mkdir -p "$T/alpha" "$T/beta" "$T/plain"
for r in alpha beta; do git -C "$T/$r" init -q; done
git -C "$T/alpha" -c user.email=t@example.invalid -c user.name=t commit -q --allow-empty -m first
git -C "$T/alpha" worktree add -q "$T/alpha-side" -b side

echo "session-notices: nothing posted"
is "the hook prints nothing" "$(hook s1 "$T/alpha")" ""
is "and makes no folder" "$(ls "$T" | grep -c notices || true)" "0"

echo "session-notices: post and list"
OUT=$(cd "$T/alpha" && sn post 'Queue runs go through the "gate" now; see .agents/rules/scarce-runs.md')
is "post names the project of the current folder" "$OUT" "session-notices: posted for alpha"
sn post --project all "Disk is over budget: remove merged worktrees" >/dev/null
sn post --project beta "Only for beta" >/dev/null
is "list shows the project's notices and those for all" "$(cd "$T/alpha" && sn list | wc -l | tr -d ' ')" "2"
OUT=$(cd "$T/plain" && sn post "no repo here" 2>&1) && RC=0 || RC=$?
is "post outside a repo with no --project is a usage error" "$RC" 4
sn post --project alpha "$(printf 'two\tparts\nand a line')" >/dev/null
has "tabs and newlines become spaces" "$(sn list --project alpha)" "two parts and a line"
sn bogus >/dev/null 2>&1 && RC=0 || RC=$?
is "an unknown command is a usage error" "$RC" 4

echo "session-notices: the hook"
OUT=$(hook s1 "$T/alpha")
has "a session gets its project's notices as context" "$(printf '%s' "$OUT" | context)" 'Queue runs go through the "gate" now'
has "and those for all" "$(printf '%s' "$OUT" | context)" "Disk is over budget"
case $(printf '%s' "$OUT" | context) in *"Only for beta"*) bad "another project's notice" "given" ;; *) ok "another project's notice is not given" ;; esac
has "the event is named back" "$OUT" '"hookEventName": "PostToolUse"'
is "the same session is given nothing the second time" "$(hook s1 "$T/alpha")" ""
has "a worktree is its main clone's project" "$(hook s2 "$T/alpha-side" | context)" "Queue runs go through"
has "a session start gets them too" "$(hook s3 "$T/beta" SessionStart)" '"hookEventName": "SessionStart"'
is "another event gets nothing" "$(hook s4 "$T/alpha" Stop)" ""
is "bad input gets nothing" "$(printf 'not json' | sn hook)" ""
has "outside a repo, the notices for all" "$(hook s5 "$T/plain" | context)" "Disk is over budget"
OUT=$(printf '{"session_id": "s6", "cwd": "%s", "hook_event_name": "PostToolUse"}' "$T/plain" | CLAUDE_PROJECT_DIR="$T/alpha" NOTICES_NOW=$NOW "$SH" "$SN" hook | context)
has "a session that moved outside its repo is still its project's" "$OUT" "Queue runs go through"

echo "session-notices: show, for an agent of any CLI"
OUT=$(cd "$T/alpha-side" && sn show --as lane-one)
has "show prints the project's notices as plain lines" "$OUT" '- 2027-01-1'
has "with their text" "$OUT" 'Queue runs go through the "gate" now'
is "and nothing the second time for the same key" "$(cd "$T/alpha-side" && sn show --as lane-one)" ""
has "another key gets them" "$(sn show --as lane-two --project alpha)" "Queue runs"
sn show >/dev/null 2>&1 && RC=0 || RC=$?
is "show without --as is a usage error" "$RC" 4

echo "session-notices: the hook, Antigravity dialect"
agy() { printf '{"conversationId": "%s", "cwd": "%s", "hookEventName": "%s", "workspacePaths": []}' "$1" "$2" "${3:-PreInvocation}" | sn hook --cli agy; }
OUT=$(agy c1 "$T/alpha")
has "notices go out as an injected system message" \
  "$(printf '%s' "$OUT" | python3 -c 'import json, sys; print(json.load(sys.stdin)["injectSteps"][0]["systemMessage"]["systemMessage"])')" 'Queue runs go through the "gate" now'
is "the same conversation then gets an empty object" "$(agy c1 "$T/alpha")" "{}"
is "an event that cannot carry context gets an empty object" "$(agy c2 "$T/alpha" PostToolUse)" "{}"
is "Claude Code input in this dialect gets an empty object" "$(hook c3 "$T/alpha" | sn hook --cli agy)" "{}"
sn hook --cli other </dev/null >/dev/null 2>&1 && RC=0 || RC=$?
is "an unknown --cli is a usage error" "$RC" 4

echo "session-notices: later notices and age"
NOW=$((NOW + 600))
sn post --project alpha "A second change" >/dev/null
later
OUT=$(hook s1 "$T/alpha" | context)
has "a later notice reaches a session that saw the first" "$OUT" "A second change"
case $OUT in *"Queue runs"*) bad "an old notice" "given again" ;; *) ok "without the ones it had" ;; esac
NOW=$((NOW + 8 * 86400))
is "a notice older than NOTICES_MAX_DAYS is not given to a new session" "$(hook s9 "$T/alpha")" ""
is "nor listed" "$(sn list --project alpha)" ""
NOW=$((NOW - 8 * 86400))
OUT=$(NOTICES_MAX_LINES=1 NOTICES_NOW=$NOW "$SH" "$SN" hook <<EOF2 | context
{"session_id": "s10", "cwd": "$T/alpha", "hook_event_name": "PostToolUse"}
EOF2
)
is "NOTICES_MAX_LINES keeps the newest" "$(printf '%s\n' "$OUT" | grep -c '^- ')" "1"
has "which is the latest one" "$OUT" "A second change"

echo "session-notices: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
