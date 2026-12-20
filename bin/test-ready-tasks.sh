#!/bin/sh
# Tests for dev/lib/ready-tasks.sh. Synthetic trackers, a fake gh on PATH, and
# every ledger, cache and config in a temp dir: no network, and the real state
# directory is never touched. Needs python3 and git.
# Run with: sh bin/test-ready-tasks.sh    (TEST_SH=dash to run the script under dash)
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
RT="$SCRIPT_DIR/../dev/lib/ready-tasks.sh"
SH=${TEST_SH:-sh}
PASS=0
FAIL=0
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
TAB=$(printf '\t')
FILE_HEADER=$(printf 'id\ttitle\tstate\tneeds\tresource\ttargets\tlane')
LEDGER_HEADER=$(printf 'time\tevent\tid\tresource\ttarget\tkind\tresult\tat\tmeasure\tcwd\tsession\tquestion\tprediction\tchange\tnote')

ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
is() { # label, got, want
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi
}
has() { # label, file, fixed string
  if grep -q -F -- "$3" "$2"; then ok "$1"; else bad "$1 (no '$3' in: $(cat "$2"))"; fi
}
hasnt() { # label, file, fixed string
  if grep -q -F -- "$3" "$2"; then bad "$1 (found '$3' in: $(cat "$2"))"; else ok "$1"; fi
}

# Fake gh: logs its arguments, then prints $FAKE/issues.json, or fails with
# the text of $FAKE/fail.
mkdir -p "$T/bin"
cat > "$T/bin/gh" << 'GH'
#!/bin/sh
echo "$*" >> "$FAKE/calls"
if [ -f "$FAKE/fail" ]; then
  cat "$FAKE/fail" >&2
  exit 1
fi
cat "$FAKE/issues.json"
GH
chmod +x "$T/bin/gh"

# A fresh scenario: its own folder to run in, tracker, ledger and cache.
new() {
  D="$T/$1"
  mkdir -p "$D/repo/dev"
  LEDGER="$D/ledger.tsv"
  : > "$D/calls"
}

# ready-tasks.sh arguments; sets RC, stdout in $D/out, stderr in $D/err. Env
# for one call: RUN_ENV="X=1 Y=2". The cache is off unless a test turns it on.
rt() {
  RC=0
  # shellcheck disable=SC2086
  (cd "$D/repo" && env PATH="$T/bin:$PATH" HOME="$T/home" XDG_STATE_HOME="$D/xdg" FAKE="$D" GH= \
    READY_TASKS_CONF= SCARCE_RUN_CONF= SCARCE_LEDGER="$LEDGER" TASKS_SOURCE= TASKS_FILE= TASKS_LABEL= \
    TASKS_LIMIT= TASKS_REPO=acme/widgets TASKS_CACHE_SEC=0 ${RUN_ENV:-} "$SH" "$RT" "$@") \
    > "$D/out" 2> "$D/err" || RC=$?
  RUN_ENV=
}

tasks() { # the rows of dev/tasks.tsv on stdin
  {
    printf '%s\n' "$FILE_HEADER"
    cat
  } > "$D/repo/dev/tasks.tsv"
}

issues() { # lines "number|STATE|title|labels|body" on stdin; \n in a body is a line break
  python3 -c '
import json, sys
out = []
for line in sys.stdin:
    line = line.rstrip("\n")
    if line:
        number, state, title, labels, body = line.split("|", 4)
        out.append({"number": int(number), "title": title, "state": state,
                    "body": body.replace("\\n", "\n"),
                    "labels": [{"name": name} for name in labels.split(",") if name]})
out.reverse()  # gh lists the newest first
print(json.dumps(out))
' > "$D/issues.json"
}

ledger() { # event, target [, time]: append one event
  [ -f "$LEDGER" ] || printf '%s\n' "$LEDGER_HEADER" > "$LEDGER"
  printf '%s\t%s\t\t\t%s\t\t\t\t\t\t\t\t\t\t%s\n' "${3:-2026-01-02T03:04:05Z}" "$1" "$2" "test" >> "$LEDGER"
}

row() { awk -F '\t' -v id="$1" '$2 == id' "$D/out"; } # the tsv line of one task
calls() { wc -l < "$D/calls" | tr -d ' '; }

echo "ready-tasks:"

# --- the same graph from a file and from issues ---
new same
tasks << EOF
#1${TAB}Bring up the bench${TAB}done
#2${TAB}Second stage${TAB}open${TAB}#1${TAB}device-a${TAB}a.02${TAB}x
#3${TAB}Third stage${TAB}open${TAB}#2${TAB}device-a${TAB}a.03,a.03b
#4${TAB}Fourth stage${TAB}open${TAB}#3,#99${TAB}device-a
#5${TAB}Other bench${TAB}open${TAB}${TAB}device-b${TAB}b.05
#6${TAB}Write the notes${TAB}open${TAB}#1
#7${TAB}Wait for another repository${TAB}open${TAB}other/repo#3${TAB}device-b
#8${TAB}Two benches${TAB}open${TAB}#5, #6${TAB}device-a,device-b
EOF
issues << 'EOF'
1|CLOSED|Bring up the bench||
2|OPEN|Second stage||Needs: #1\nResource: device-a\nTargets: a.02\nLane: x
3|OPEN|Third stage||Some text first.\n\n- needs: #2\n- resource: device-a\n- targets: a.03, a.03b
4|OPEN|Fourth stage||* NEEDS:   #3 ,  #99\n* RESOURCE:device-a
5|OPEN|Other bench||Resource: device-b\nTargets: b.05
6|OPEN|Write the notes||Needs: #1
7|OPEN|Wait for another repository||Needs: other/repo#3\nResource: device-b
8|OPEN|Two benches||Needs: #5, #6\nResource: device-a, device-b
EOF
ledger park a.09
same() { # label, arguments: both sources print the same
  rt "$@" --source file
  cp "$D/out" "$D/from-file"
  rc_file=$RC
  rt "$@" --source issues
  if [ "$rc_file" = "$RC" ] && cmp -s "$D/from-file" "$D/out"; then ok "$1"; else
    bad "$1 (file rc $rc_file: $(cat "$D/from-file") | issues rc $RC: $(cat "$D/out"))"
  fi
}
same "file and issues: same list"
same "file and issues: same tsv" list --format tsv
same "file and issues: same list for one resource" --resource device-b
same "file and issues: same next" next --resource device-a
same "file and issues: same why" why '#4'
ledger park a.02
same "file and issues: same list after a park" list
same "file and issues: same next after a park" next --resource device-a
ledger unpark a.02

rt list --source file
is "list: exit 0" "$RC" 0
is "list: the three groups" "$(grep -c -E '^(READY|PARKED|BLOCKED) \([0-9]+\)$' "$D/out")" 3
has "list: ready count" "$D/out" "READY (3)"
is "list: ready grouped by resource, (any) last" \
  "$(sed -n '2,7p' "$D/out" | tr -s ' ' | tr '\n' '|')" " device-a| #2 [x] Second stage| device-b| #5 Other bench| (any)| #6 Write the notes|"
has "list: blocked shows the unmet needs" "$D/out" "needs #3, unknown:#99"
has "list: a cross-repo need is unknown" "$D/out" "needs unknown:other/repo#3"
rt list --format tsv --source issues
is "tsv: header" "$(sed -n 1p "$D/out")" "state${TAB}id${TAB}resource${TAB}lane${TAB}unmet${TAB}parked_targets${TAB}since${TAB}title"
is "tsv: a need on a closed issue counts as done" "$(row '#2')" "ready${TAB}#2${TAB}device-a${TAB}x${TAB}${TAB}${TAB}${TAB}Second stage"
is "tsv: an open need blocks" "$(row '#3')" "blocked${TAB}#3${TAB}device-a${TAB}${TAB}#2${TAB}${TAB}${TAB}Third stage"
is "tsv: an unknown need blocks" "$(row '#4')" "blocked${TAB}#4${TAB}device-a${TAB}${TAB}#3,unknown:#99${TAB}${TAB}${TAB}Fourth stage"
is "tsv: a cross-repo need blocks" "$(row '#7')" "blocked${TAB}#7${TAB}device-b${TAB}${TAB}unknown:other/repo#3${TAB}${TAB}${TAB}Wait for another repository"
is "tsv: two resources, two open needs" "$(row '#8')" "blocked${TAB}#8${TAB}device-a,device-b${TAB}${TAB}#5,#6${TAB}${TAB}${TAB}Two benches"
has "issues: one gh call for every issue of the slug" "$D/calls" \
  "issue list --repo acme/widgets --state all --limit 500 --json number,title,state,body,labels"
rt list --resource device-b --source file
hasnt "list --resource: leaves out tasks on other resources" "$D/out" "#2"
has "list --resource: keeps a task that uses two" "$D/out" "#8"
rt next --resource device-b --source issues
is "next: prints id and title" "$(cat "$D/out")" "#5${TAB}Other bench"
is "next: exit 0" "$RC" 0

# --- body lines ---
new body
issues << 'EOF'
1|CLOSED|Done one||
2|CLOSED|Done two||
10|OPEN|Lower case||needs: #1\nresource: device-a\ntargets: t.10\nlane: x
11|OPEN|Upper case and spaces||NEEDS :   #1 ,  #2\nRESOURCE:   device-a ,device-b\nTARGETS: t.11a,   t.11b
12|OPEN|Dash list||Intro line.\n\n- Needs: #1, #2\n- Resource: device-a
13|OPEN|Star list||* Needs: #1 #2\n  * Resource: device-a
14|OPEN|Bold keys||**Needs:** #1\n**Resource**: `device-a`
15|OPEN|Several lines||Needs: #1\nNeeds: #2, #40\nResource: device-a
16|OPEN|Not at the start||This task Needs: #40 maybe.\nSee also Resource: device-z
17|OPEN|Code and comments||<!-- template:\nNeeds: #40\n-->\n```\nNeeds: #41\n```\nResource: device-a
18|OPEN|Links||Needs: https://example.com/acme/widgets/issues/2, acme/widgets#1, https://example.com/other/repo/issues/7
19|OPEN|Nothing||Needs: none\nResource: -
40|OPEN|An open one||
EOF
ledger park t.11b
rt list --format tsv
is "body: lower case" "$(row '#10')" "ready${TAB}#10${TAB}device-a${TAB}x${TAB}${TAB}${TAB}${TAB}Lower case"
is "body: upper case, spaces, several values" "$(row '#11')" \
  "parked${TAB}#11${TAB}device-a,device-b${TAB}${TAB}${TAB}t.11b${TAB}2026-01-02T03:04:05Z${TAB}Upper case and spaces"
is "body: after a dash" "$(row '#12')" "ready${TAB}#12${TAB}device-a${TAB}${TAB}${TAB}${TAB}${TAB}Dash list"
is "body: after a star, ids split by a space" "$(row '#13')" "ready${TAB}#13${TAB}device-a${TAB}${TAB}${TAB}${TAB}${TAB}Star list"
is "body: bold keys and code marks" "$(row '#14')" "ready${TAB}#14${TAB}device-a${TAB}${TAB}${TAB}${TAB}${TAB}Bold keys"
is "body: several Needs lines add up" "$(row '#15')" "blocked${TAB}#15${TAB}device-a${TAB}${TAB}#40${TAB}${TAB}${TAB}Several lines"
is "body: a key in the middle of a line is prose" "$(row '#16')" "ready${TAB}#16${TAB}${TAB}${TAB}${TAB}${TAB}${TAB}Not at the start"
is "body: code fences and comments are skipped" "$(row '#17')" "ready${TAB}#17${TAB}device-a${TAB}${TAB}${TAB}${TAB}${TAB}Code and comments"
is "body: links, own repo by name, another repo" "$(row '#18')" "blocked${TAB}#18${TAB}${TAB}${TAB}unknown:other/repo#7${TAB}${TAB}${TAB}Links"
is "body: none and - are empty" "$(row '#19')" "ready${TAB}#19${TAB}${TAB}${TAB}${TAB}${TAB}${TAB}Nothing"

# --- label filter ---
new label
issues << 'EOF'
1|OPEN|A note that is not a task|note|
2|OPEN|First task|task|Needs: #1\nResource: device-a
3|OPEN|Second task|Task,bench|Resource: device-a
EOF
RUN_ENV="TASKS_LABEL=task"
rt list --format tsv
is "label: only labelled issues are listed" "$(sed 1d "$D/out" | cut -f 2 | tr '\n' ' ')" "#3 #2 "
is "label: a need may name an unlabelled issue" "$(row '#2' | cut -f 1,5)" "blocked${TAB}#1"
RUN_ENV="TASKS_LABEL=task"
rt why 1
has "label: why reaches an unlabelled issue" "$D/out" "#1  ready  A note that is not a task"

# --- parked, unparked, parked again ---
new park
tasks << EOF
alpha-1${TAB}Bring up the bench${TAB}done
alpha-2${TAB}Second stage${TAB}open${TAB}alpha-1${TAB}device-a${TAB}a.02,a.02b
alpha-3${TAB}Third stage${TAB}open${TAB}alpha-2${TAB}device-a${TAB}a.03
alpha-4${TAB}Fourth stage${TAB}open${TAB}alpha-3${TAB}device-a${TAB}a.04
EOF
ledger open a.02 2026-01-01T00:00:00Z
ledger trial a.02 2026-01-01T00:01:00Z
rt list --format tsv
is "ledger: runs alone do not park" "$(row alpha-2 | cut -f 1)" "ready"
ledger park a.02b 2026-01-02T10:00:00Z
rt list --format tsv
is "ledger: a park event parks the task" "$(row alpha-2)" \
  "parked${TAB}alpha-2${TAB}device-a${TAB}${TAB}${TAB}a.02b${TAB}2026-01-02T10:00:00Z${TAB}Second stage"
is "ledger: a need that is parked is marked" "$(row alpha-3 | cut -f 1,5)" "blocked${TAB}parked:alpha-2"
rt list
has "list: parked shows since when and the targets" "$D/out" "since 2026-01-02T10:00:00Z; targets a.02b"
has "list: blocked marks the parked need" "$D/out" "needs parked:alpha-2"
rt next --resource device-a
is "next: nothing ready exits 1" "$RC" 1
is "next: one line says why (a chain: the park leaves nothing)" "$(cat "$D/out")" \
  "nothing ready on device-a: 1 parked (alpha-2), 2 blocked behind a parked task; device-a has nothing to run until a human unparks"
rt why alpha-4
is "why: exit 0" "$RC" 0
is "why: the chain down to the parked task" "$(tr -s ' ' < "$D/out" | tr '\n' '|')" \
  "alpha-4 blocked Fourth stage| needs alpha-3 blocked Third stage| needs alpha-2 parked since 2026-01-02T10:00:00Z (targets a.02b) Second stage|"
rt list --no-ledger --format tsv
is "--no-ledger: nothing is parked" "$(row alpha-2 | cut -f 1)" "ready"
is "--no-ledger: nothing on stderr" "$(cat "$D/err")" ""
ledger unpark a.02b 2026-01-02T11:00:00Z
rt next --resource device-a
is "ledger: unpark clears it" "$RC:$(cat "$D/out")" "0:alpha-2${TAB}Second stage"
ledger park a.02 2026-01-02T12:00:00Z
ledger park a.02b 2026-01-02T12:30:00Z
rt list --format tsv
is "ledger: parked again, since the earliest park that holds" "$(row alpha-2 | cut -f 1,6,7)" \
  "parked${TAB}a.02,a.02b${TAB}2026-01-02T12:00:00Z"
ledger park z.99 2026-01-02T13:00:00Z
rt check
is "check: a parked target no task claims is a warning" "$RC" 0
has "check: the warning names the target" "$D/err" "parked target z.99 (since 2026-01-02T13:00:00Z) belongs to no task"

# --- what next says when nothing is ready ---
new next
tasks << EOF
c1${TAB}Chain one${TAB}open${TAB}${TAB}device-a${TAB}t.c1
c2${TAB}Chain two${TAB}open${TAB}c1${TAB}device-a${TAB}t.c2
d1${TAB}Second track${TAB}open${TAB}${TAB}device-a${TAB}t.d1
e1${TAB}Replay test, no device${TAB}open
e2${TAB}After the replay test${TAB}open${TAB}e1${TAB}device-b
f1${TAB}Old bench work${TAB}done${TAB}${TAB}device-c
g1${TAB}Bad need${TAB}open${TAB}zeta-9${TAB}device-d
EOF
ledger park t.c1
rt next --resource device-a
is "next: two tracks, the park leaves the other one" "$RC:$(cat "$D/out")" "0:d1${TAB}Second track"
ledger park t.d1
rt next --resource device-a
is "next: both tracks parked" "$RC:$(cat "$D/out")" \
  "1:nothing ready on device-a: 2 parked (c1, d1), 1 blocked behind a parked task; device-a has nothing to run until a human unparks"
rt next --resource device-b
is "next: waiting for ready work elsewhere" "$RC:$(cat "$D/out")" \
  "1:nothing ready on device-b: 1 waiting for ready tasks that do not use it (e1); do those first"
rt next --resource device-c
is "next: every task on the resource is done" "$RC:$(cat "$D/out")" \
  "1:nothing ready on device-c: every task that uses it is done or dropped"
rt next --resource device-d
is "next: an unknown need" "$RC:$(cat "$D/out")" \
  "1:nothing ready on device-d: 1 blocked by an unknown or dropped need (g1); fix those needs first"
rt next --resource device-z
is "next: a resource no task names" "$RC:$(cat "$D/out")" \
  "1:nothing ready on device-z: no task uses it (the tracker names device-a, device-b, device-c, device-d)"
rt list
has "list: tasks with no resource are under (any)" "$D/out" "  (any)"

# --- dropped, why, width ---
new misc
tasks << EOF
alpha-1${TAB}Given up${TAB}dropped
alpha-2${TAB}Needs the dropped one${TAB}open${TAB}alpha-1
alpha-3${TAB}Nothing in its way${TAB}open
alpha-4${TAB}$(printf '%0150d' 0)${TAB}open${TAB}alpha-2,alpha-3,zeta-1,zeta-2,zeta-3,zeta-4,zeta-5,zeta-6,zeta-7,zeta-8${TAB}a-resource-with-a-long-name
alpha-5${TAB}Shares a need${TAB}open${TAB}alpha-2,alpha-4
EOF
rt list --format tsv
is "dropped: a need on a dropped task blocks" "$(row alpha-2 | cut -f 1,5)" "blocked${TAB}dropped:alpha-1"
rt list
is "list: no line over 100 columns" "$(awk 'length($0) > 100' "$D/out" | wc -l | tr -d ' ')" 0
has "list: a long title is cut" "$D/out" "000..."
rt why alpha-3
has "why: a ready task" "$D/out" "alpha-3  ready  Nothing in its way"
rt why alpha-5
is "why: no line over 100 columns" "$(awk 'length($0) > 100' "$D/out" | wc -l | tr -d ' ')" 0
has "why: a dropped need ends a chain" "$D/out" "    needs dropped:alpha-1"
has "why: an open leaf ends a chain" "$D/out" "    needs alpha-3  ready"
has "why: a chain is printed once" "$D/out" "needs alpha-2  blocked (chain shown above)"
rt why alpha-9
is "why: a task the tracker does not have: exit 4" "$RC" 4
rt check
is "check: unknown needs are warnings, exit 0" "$RC" 0
has "check: counts" "$D/out" "ok: 5 tasks (4 open, 0 done, 1 dropped)"
has "check: warns about an unknown need" "$D/err" "warning: alpha-4 needs unknown:zeta-1"

# --- bounded output ---
new long
{
  echo "c1${TAB}Step 1${TAB}open${TAB}${TAB}device-a${TAB}t.c1"
  i=2
  while [ "$i" -le 45 ]; do
    echo "c$i${TAB}Step $i${TAB}open${TAB}c$((i - 1))${TAB}device-a${TAB}t.c$i"
    i=$((i + 1))
  done
} | tasks
ledger park t.c1
rt why c45
is "why: a long chain is cut at 30 lines" "$(wc -l < "$D/out" | tr -d ' ')" 33
has "why: and says how much is left out" "$D/out" "  ... 14 more lines"
is "why: and still says what the chain ends at" "$(tail -n 1 "$D/out")" "the chain ends at: c1 (parked)"
is "why: no line of a deep chain is over 100 columns" "$(awk 'length($0) > 100' "$D/out" | wc -l | tr -d ' ')" 0
has "why: a deep line still shows its task" "$D/out" "needs c16  blocked  Step 16"
rt list
has "list: a long group is cut at 20 tasks" "$D/out" "  ... 24 more (--format tsv prints every task)"
is "list: lines of a long group" "$(wc -l < "$D/out" | tr -d ' ')" 26
rt list --format tsv
is "tsv: every task is printed" "$(wc -l < "$D/out" | tr -d ' ')" 46

# --- bad tracker data ---
new cycle
tasks << EOF
alpha-1${TAB}One${TAB}open${TAB}alpha-3${TAB}device-a
alpha-2${TAB}Two${TAB}open${TAB}alpha-1${TAB}device-a
alpha-3${TAB}Three${TAB}open${TAB}alpha-2${TAB}device-a
EOF
rt check
is "check: a cycle exits 2" "$RC" 2
has "check: the cycle is named" "$D/err" "cycle in needs: alpha-1 -> alpha-3 -> alpha-2 -> alpha-1"
rt list
is "list: a cycle exits 2" "$RC" 2
rt next --resource device-a
is "next: a cycle exits 2" "$RC:$(cat "$D/out")" "2:"
tasks << EOF
alpha-1${TAB}One${TAB}open${TAB}alpha-1
EOF
rt check
is "check: a task that needs itself exits 2" "$RC" 2
tasks << EOF
alpha-1${TAB}One${TAB}open${TAB}alpha-2
alpha-2${TAB}Two${TAB}done${TAB}alpha-1
EOF
rt check
is "check: a loop through a done task is not a cycle" "$RC" 0
issues << 'EOF'
1|OPEN|One||Needs: #2
2|OPEN|Two||Needs: #1
EOF
rt check --source issues
is "check: a cycle in issues exits 2" "$RC" 2
has "check: the issue cycle is named" "$D/err" "cycle in needs: #1 -> #2 -> #1"

new bad
tasks << EOF
alpha-1${TAB}One${TAB}open
alpha-2${TAB}Two${TAB}open
alpha-1${TAB}One again${TAB}open
EOF
rt check
is "check: a duplicate id exits 2" "$RC" 2
has "check: the duplicate is named with both lines" "$D/err" "tasks.tsv:4: duplicate id alpha-1 (first on line 2)"
tasks << EOF
alpha-1${TAB}One${TAB}wip
EOF
rt check
is "check: an unknown state exits 2" "$RC" 2
has "check: the state is named" "$D/err" "tasks.tsv:2: unknown state 'wip' for alpha-1"
tasks << EOF
alpha-1${TAB}One${TAB}open${TAB}${TAB}${TAB}${TAB}${TAB}extra
EOF
rt check
is "check: a row with too many fields exits 2" "$RC" 2
printf 'id\tname\tstate\nalpha-1\tOne\topen\n' > "$D/repo/dev/tasks.tsv"
rt check
is "check: a malformed header exits 2" "$RC" 2
has "check: the header is spelled out" "$D/err" "tasks.tsv:1: the header must be these tab-separated names: id title state needs resource targets lane"
rt list
is "list: a malformed header exits 2" "$RC" 2
printf 'alpha-1\tOne\topen\n' > "$D/ledger.tsv"
tasks << EOF
alpha-1${TAB}One${TAB}open
EOF
rt list
is "ledger: no header line exits 2" "$RC" 2
has "ledger: the message offers --no-ledger" "$D/err" "pass --no-ledger"

# --- missing things ---
new missing
tasks << EOF
alpha-1${TAB}One${TAB}open${TAB}${TAB}device-a${TAB}a.01
EOF
rt list
is "no ledger: exit 0" "$RC" 0
is "no ledger: one line on stderr" "$(cat "$D/err")" "ready-tasks: no ledger at $LEDGER: nothing is parked"
has "no ledger: nothing is parked" "$D/out" "PARKED (0)"
RUN_ENV="GH=$T/absent/gh"
rt list
is "file source: gh is not needed" "$RC" 0
RUN_ENV="GH=$T/absent/gh"
rt list --source issues
is "no gh: exit 3" "$RC" 3
has "no gh: a clear message" "$D/err" "gh was not found"
has "no gh: the message names the way out" "$D/err" "--source file"
echo "HTTP 502: Bad Gateway" > "$D/fail"
rt next --resource device-a --source issues
is "gh fails: exit 3, not 'nothing ready'" "$RC:$(cat "$D/out")" "3:"
has "gh fails: its message is passed on" "$D/err" "gh issue list failed for acme/widgets (exit 1): HTTP 502: Bad Gateway"
rm -f "$D/repo/dev/tasks.tsv"
rt list --source file
is "no tasks file: exit 3" "$RC" 3
has "no tasks file: a clear message" "$D/err" "no tasks file"
RUN_ENV="TASKS_REPO="
rt list
is "no origin and no TASKS_REPO: exit 3" "$RC" 3
has "no origin: the message names TASKS_REPO" "$D/err" "Set TASKS_REPO=owner/repo"

# --- cache ---
new cache
issues << 'EOF'
1|OPEN|One||Resource: device-a
EOF
RUN_ENV="TASKS_CACHE_SEC="
rt next --resource device-a
is "source: issues when there is no tasks file" "$RC:$(cat "$D/out")" "0:#1${TAB}One"
issues << 'EOF'
1|CLOSED|One||Resource: device-a
2|OPEN|Two||Resource: device-a
EOF
RUN_ENV="TASKS_CACHE_SEC="
rt next --resource device-a
is "cache: a second call inside TASKS_CACHE_SEC does not call gh" "$(calls)" 1
is "cache: and gives the cached answer" "$(cat "$D/out")" "#1${TAB}One"
RUN_ENV="TASKS_CACHE_SEC="
rt next --resource device-a --refresh
is "cache: --refresh calls gh" "$(calls):$(cat "$D/out")" "2:#2${TAB}Two"
rt list
rt list
is "cache: TASKS_CACHE_SEC=0 calls gh every time" "$(calls)" 4
RUN_ENV="TASKS_CACHE_SEC=120 TASKS_LIMIT=7"
rt list
is "cache: another TASKS_LIMIT is another list" "$(calls)" 5
has "issues: TASKS_LIMIT is passed to gh" "$D/calls" "--limit 7 "
RUN_ENV="TASKS_LIMIT=2"
rt list
has "issues: reaching TASKS_LIMIT is said on stderr" "$D/err" "the tracker returned 2 issues (TASKS_LIMIT)"

# --- config and paths ---
new config
tasks << EOF
alpha-1${TAB}One${TAB}open${TAB}${TAB}device-a${TAB}a.01
EOF
printf '%s\n%s\n' "$FILE_HEADER" "beta-1${TAB}From the config${TAB}open${TAB}${TAB}device-a${TAB}b.01" > "$D/other.tsv"
echo "TASKS_FILE='$D/other.tsv'" > "$D/conf"
rt next --resource device-a --config "$D/conf"
is "config: --config is sourced" "$(cat "$D/out")" "beta-1${TAB}From the config"
RUN_ENV="READY_TASKS_CONF=$D/conf"
rt next --resource device-a
is "config: READY_TASKS_CONF" "$(cat "$D/out")" "beta-1${TAB}From the config"
cp "$D/conf" "$D/repo/dev/ready-tasks.conf"
rt next --resource device-a
is "config: dev/ready-tasks.conf by default" "$(cat "$D/out")" "beta-1${TAB}From the config"
rm -f "$D/repo/dev/ready-tasks.conf"
rt list --config "$D/absent.conf"
is "config: a missing --config file exits 4" "$RC" 4
echo "TASKS_LIMIT=many" > "$D/conf"
rt list --config "$D/conf"
is "config: a limit that is no number exits 4" "$RC" 4
echo "TASKS_FILE='unterminated" > "$D/conf"
rt list --config "$D/conf"
is "config: a file that does not load exits 4" "$RC" 4
has "config: the message names the file" "$D/err" "does not load as a shell file"
mkdir -p "$D/xdg/agent-harness/repo"
LEDGER="$D/xdg/agent-harness/repo/scarce-runs.tsv"
ledger park a.01
RUN_ENV="SCARCE_LEDGER="
rt list --format tsv
is "ledger: default path is <state>/agent-harness/<folder>/scarce-runs.tsv" "$(row alpha-1 | cut -f 1)" "parked"
LEDGER="$D/gate.tsv"
ledger open a.01
echo "SCARCE_LEDGER='$D/gate.tsv'" > "$D/repo/dev/scarce-run.conf"
RUN_ENV="SCARCE_LEDGER=$D/xdg/agent-harness/repo/scarce-runs.tsv"
rt list --format tsv
is "ledger: SCARCE_LEDGER in dev/scarce-run.conf wins" "$(row alpha-1 | cut -f 1)" "ready"
RUN_ENV="SCARCE_RUN_CONF=$D/absent.conf"
rt list
is "ledger: a missing SCARCE_RUN_CONF exits 4" "$RC" 4
rm -f "$D/repo/dev/scarce-run.conf" "$D/repo/dev/tasks.tsv"
issues << 'EOF'
1|OPEN|One||
EOF
(cd "$D/repo" && git init -q . > /dev/null 2>&1 && git remote add origin git@example.com:acme/gadgets.git)
RUN_ENV="TASKS_REPO="
rt list
has "TASKS_REPO: default is the slug of origin (ssh form)" "$D/calls" "--repo acme/gadgets "
(cd "$D/repo" && git remote set-url origin https://example.com/acme/gizmos.git)
RUN_ENV="TASKS_REPO="
rt list
has "TASKS_REPO: default is the slug of origin (https form)" "$D/calls" "--repo acme/gizmos "

# --- usage ---
new usage
tasks << EOF
alpha-1${TAB}One${TAB}open
EOF
rt next
is "usage: next without --resource exits 4" "$RC" 4
rt why
is "usage: why without a task exits 4" "$RC" 4
rt list --format json
is "usage: an unknown format exits 4" "$RC" 4
rt list --source wiki
is "usage: an unknown source exits 4" "$RC" 4
rt list --bogus
is "usage: an unknown option exits 4" "$RC" 4
rt frobnicate
is "usage: an unknown command exits 4" "$RC" 4
rt list extra
is "usage: an extra argument exits 4" "$RC" 4
rt --resource
is "usage: an option without its value exits 4" "$RC" 4
rt --help
is "usage: --help exits 0" "$RC" 0
has "usage: --help prints the usage" "$D/out" "ready-tasks.sh next --resource R"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
