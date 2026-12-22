#!/bin/sh
# Tests for dev/lib/team-report.sh. Offline: a made-up session registry, made-up transcripts,
# ledger and quota log, a fake gh and a fake notify.sh that record what they are given. HOME
# and the XDG folders point into a temp dir, the clock is fixed and the zone is UTC, so every
# age is exact.
# Run with: sh bin/test-team-report.sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
R="$SCRIPT_DIR/../dev/lib/team-report.sh"
PASS=0
FAIL=0

for tool in python3 git; do
  command -v "$tool" >/dev/null 2>&1 || { echo "team-report: SKIP, $tool not installed"; exit 0; }
done

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1 -- $2"; FAIL=$((FAIL + 1)); }
has() { if printf '%s\n' "$2" | grep -q -F -- "$3"; then ok "$1"; else bad "$1" "expected '$3' in: $2"; fi; }
hasnt() { if printf '%s\n' "$2" | grep -q -F -- "$3"; then bad "$1" "unexpected '$3' in: $2"; else ok "$1"; fi; }
is() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got '$2', expected '$3'"; fi; }

unset BOARD_PROJECTS BOARD_SESSION_WINDOW_MIN BOARD_CONTEXT_BUDGET BOARD_TRANSCRIPTS_DIR BOARD_SESSIONS_DIR \
  BOARD_ATTENTION_FILE BOARD_PR_AUTHOR BOARD_GH_CACHE_SEC BOARD_HANDOFF_GLOB STATUS_BOARD_CONF \
  BOARD_QUOTA_LOG BOARD_QUOTA_CRITICAL_HOURS BOARD_QUOTA_CRITICAL_PCT BOARD_QUOTA_RUNAWAY_X BOARD_QUOTA_RUNAWAY_HOURS BOARD_QUOTA_ALERT_FAST \
  REPORT_STALE_MIN REPORT_IDLE_WAKES REPORT_IDLE_SHARE REPORT_SPIN_CALLS REPORT_SHORT_REPLY REPORT_TAIL_MB \
  REPORT_WRITE_TOOLS REPORT_CHANGE_COMMANDS TEAM_REPORT_NOTIFY TEAM_REPORT_NOW \
  REPORT_NO_OUTPUT_TOKENS REPORT_MILESTONES REPORT_MILESTONES_TIMEOUT \
  NOTIFY_ATTENTION_FILE NOTIFY_DISCORD_WEBHOOK_URL NOTIFY_DISCORD_WEBHOOK_FILE NOTIFY_DISCORD_MENTION \
  SCARCE_RUN_CONF SCARCE_LEDGER SCARCE_STREAK_LIMIT SCARCE_REPLAN_LIMIT SCARCE_ACCEPT_PASSES \
  GH CLAUDE_CONFIG_DIR FAKE_GH_FAIL BOARD_CLIS BOARD_CODEX_DIR BOARD_CONTEXT_BUDGET_CODEX CODEX_HOME
mkdir -p "$T/home" "$T/config" "$T/state" "$T/bin" "$T/fake" "$T/sessions" "$T/beta"
export HOME="$T/home" XDG_CONFIG_HOME="$T/config" XDG_STATE_HOME="$T/state" FAKE="$T/fake"
export TZ=UTC NOTIFY_DESKTOP=0
# The made-up week below runs at 4%/h in its last hour, which is runaway by default (4 times the
# even 0.6%/h); the tests of the other states set the bar out of reach, and the runaway tests
# set it back.
export BOARD_QUOTA_RUNAWAY_X=100

NOW=$(python3 -c 'import calendar; print(calendar.timegm((2026, 1, 12, 12, 0, 0)))')
# iso <seconds before NOW> -> that moment as 2026-01-12T11:59:00Z
iso() { python3 -c 'import sys, time
print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(int(sys.argv[1]) - int(sys.argv[2]))))' "$NOW" "$1"; }

# run [VAR=value ...] command...: sets OUT, ERR, RC
run() {
  RC=0
  OUT=$(env "$@" 2>"$T/err") || RC=$?
  ERR=$(cat "$T/err")
}
report() { run TEAM_REPORT_NOW="$NOW" GH="$T/bin/gh" TEAM_REPORT_NOTIFY="$T/bin/notify" sh "$R" --config "$T/board.conf" "$@"; }
# block <name>: that session's block, from its verdict line to the next empty line, with each
# wrapped field joined back into one line
block() {
  printf '%s\n' "$OUT" | awk -v name="$1" '
    index($0, name) && /^[A-Z][A-Z +-]*   / { on = 1 }
    on && /^$/ { exit }
    on && /^            / { sub(/^ +/, " "); held = held $0; next }
    on { if (held != "") print held; held = $0 }
    END { if (held != "") print held }'
}
# row <text>: the number of the first output line with that text (0 if none)
row() { printf '%s\n' "$OUT" | grep -n -F -- "$1" | head -1 | cut -d: -f1 | grep . || echo 0; }
TAB=$(printf '\t')
# on_terminal command...: run the command on a pseudo-terminal and print what it wrote
on_terminal() {
  python3 - "$@" <<'EOF'
import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execvp("env", ["env"] + sys.argv[1:])
out = b""
while True:
    try:
        chunk = os.read(fd, 65536)
    except OSError:
        break
    if not chunk:
        break
    out += chunk
os.waitpid(pid, 0)
sys.stdout.buffer.write(out)
EOF
}
# wider <n>: how many lines on stdin have more than n characters
wider() { python3 -c 'import sys
print(sum(1 for line in sys.stdin.buffer.read().decode("utf-8").splitlines() if len(line) > int(sys.argv[1])))' "$1"; }
calls() { if [ -f "$FAKE/gh.calls" ]; then wc -l < "$FAKE/gh.calls" | tr -d ' '; else echo 0; fi; }

# ---- fixtures: a repository with a linked worktree, and a ledger ----
G="git -c user.name=test -c user.email=test@example.invalid"
git init -q "$T/alpha"
git -C "$T/alpha" checkout -q -b feature/login
# Two commits the remote's default branch holds (one of them inside the window), an old one of
# the branch's own, and one of its own inside the window: only the last is the session's.
GIT_AUTHOR_DATE="$(iso 900000)" GIT_COMMITTER_DATE="$(iso 900000)" $G -C "$T/alpha" commit -q --allow-empty -m init
GIT_AUTHOR_DATE="$(iso 7200)" GIT_COMMITTER_DATE="$(iso 7200)" $G -C "$T/alpha" commit -q --allow-empty -m "landed by someone else"
git -C "$T/alpha" update-ref refs/remotes/origin/main HEAD
git -C "$T/alpha" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
GIT_AUTHOR_DATE="$(iso 400000)" GIT_COMMITTER_DATE="$(iso 400000)" $G -C "$T/alpha" commit -q --allow-empty -m "before the window"
GIT_AUTHOR_DATE="$(iso 3600)" GIT_COMMITTER_DATE="$(iso 3600)" $G -C "$T/alpha" commit -q --allow-empty -m "in the window"
git -C "$T/alpha" worktree add -q "$T/alpha-side" -b side
ALPHA=$(cd "$T/alpha" && pwd -P)

mkdir -p "$T/alpha/dev"
printf 'SCARCE_LEDGER="%s"\n' "$T/ledger-alpha.tsv" > "$T/alpha/dev/scarce-run.conf"
# ledger_row <seconds before NOW> <event> <id> <target> <result> <at> <cwd> <session>, as
# dev/lib/scarce-run.sh writes them: open lines carry the worktree and the session, trial lines
# the launch id, park lines the target alone.
printf 'time\tevent\tid\tresource\ttarget\tkind\tresult\tat\tmeasure\tcwd\tsession\tquestion\tprediction\tchange\tnote\n' > "$T/ledger-alpha.tsv"
ledger_row() { printf '%s\t%s\t%s\tbench\t%s\tprobe\t%s\t%s\t\t%s\t%s\t\t\t\t\n' "$(iso "$1")" "$2" "$3" "$4" "$5" "$6" "$7" "$8" >> "$T/ledger-alpha.tsv"; }
ledger_row 10800 open L7 target-t "" "" "$ALPHA" ""
ledger_row 10700 trial L7 target-t pass "" "" ""
ledger_row 10600 trial L7 target-t pass "" "" ""
ledger_row 10500 trial L7 target-t fail boot "" ""
ledger_row 10400 close L7 "" "" "" "" ""
ledger_row 200000 open L1 target-t "" "" "$ALPHA" ""
ledger_row 199000 trial L1 target-t pass "" "" ""
ledger_row 7200 open L5 target-s "" "" "$ALPHA" spin0001-ssss
ledger_row 7100 trial L5 target-s fail boot "" ""
ledger_row 7000 trial L5 target-s fail boot "" ""
ledger_row 6900 trial L5 target-s fail boot "" ""
ledger_row 6800 close L5 "" "" "" "" ""
ledger_row 6000 open L6 target-p "" "" "$ALPHA" spin0001-ssss
ledger_row 5900 trial L6 target-p aborted "" "" ""
ledger_row 5800 close L6 "" "" "" "" ""
ledger_row 5700 park "" target-p "" "" "" ""

cat > "$T/board.conf" <<EOF
BOARD_TRANSCRIPTS_DIR="$T/tr"
BOARD_SESSIONS_DIR="$T/sessions"
BOARD_CONTEXT_BUDGET=150000
REPORT_SPIN_CALLS=20
EOF

# ---- fixtures: transcripts ----
# Each session is written by the small builder below: human() a prompt the human typed, wake()
# a scheduled prompt, call() one model call (a line per content block, as the CLI writes them;
# copies > 1 adds the streamed copies of its first line, with a smaller usage), result() a tool
# result, end() the end of a turn. A call is 40k of context and 1k of output unless it says so.
python3 - "$T" "$NOW" "$HOME" <<'EOF'
import json, os, sys, time
T, NOW, HOME = sys.argv[1], int(sys.argv[2]), sys.argv[3]
ALPHA, SIDE, BETA = T + "/alpha", T + "/alpha-side", T + "/beta"


def iso(ago):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(NOW - ago))


class Transcript(object):
    def __init__(self, session, cwd, branch="", agent=None, bare=False, base="tr"):
        folder = os.path.join(T, base, "-p-" + os.path.basename(cwd))
        self.path = os.path.join(folder, session, "subagents", "agent-%s.jsonl" % agent) if agent \
            else os.path.join(folder, session + ".jsonl")
        self.name, self.cwd, self.branch, self.side, self.bare = session + (agent or ""), cwd, branch, bool(agent), bare
        self.lines, self.calls, self.last = [], 0, 0

    def add(self, kind, ago, **fields):
        entry = {"type": kind, "timestamp": iso(ago)}
        if not self.bare:
            entry.update(cwd=self.cwd, gitBranch=self.branch, isSidechain=self.side)
        entry.update(fields)
        self.lines.append(entry)
        self.last = ago
        return self

    def user(self, ago, text, **marks):
        return self.add("user", ago, message={"role": "user", "content": text}, **marks)

    def human(self, ago, text):
        return self.user(ago, text, origin={"kind": "human"}, turnOrigin="human", promptSource="typed")

    def wake(self, ago, text="Check the queue and report.", marked=True):
        if not marked:      # an older CLI: isMeta alone
            return self.user(ago, text, isMeta=True)
        self.add("system", ago, subtype="scheduled_task_fire", content="a made-up schedule")
        return self.user(ago, text, isMeta=True, turnOrigin="scheduled", promptSource="system", rowSource="recorded")

    def call(self, ago, text="", tools=(), context=40000, out=1000, copies=1, stop=None):
        self.calls += 1
        blocks = ([{"type": "text", "text": text}] if text else []) + [
            {"type": "tool_use", "id": "tool_%s_%d_%d" % (self.name, self.calls, i), "name": name, "input": given}
            for i, (name, given) in enumerate(tools)] or [{"type": "thinking", "thinking": ""}]
        usage = {"input_tokens": 1000, "cache_read_input_tokens": context - 3000, "cache_creation_input_tokens": 2000}
        lines = [(blocks[0], 10 * (i + 1)) for i in range(copies - 1)] + [(block, out) for block in blocks]
        for block, written in lines:
            message = {"role": "assistant", "content": [block], "usage": dict(usage, output_tokens=written)}
            if self.bare:
                self.add("assistant", ago, message=message)
            else:
                message.update(id="msg_%s_%d" % (self.name, self.calls), stop_reason=stop or ("tool_use" if tools else "end_turn"))
                self.add("assistant", ago, requestId="req_%s_%d" % (self.name, self.calls), message=message)
        return self

    def result(self, ago, text="made-up tool output"):
        return self.user(ago, [{"type": "tool_result", "tool_use_id": "tool_x", "content": text}], toolUseResult={"stdout": text})

    def end(self, ago, **fields):
        return self.add("system", ago, subtype="turn_duration", **fields)

    def write(self, written=None):
        os.makedirs(os.path.dirname(self.path), exist_ok=True)
        with open(self.path, "w") as f:
            for entry in self.lines:
                f.write(json.dumps(entry, separators=(",", ":") if len(self.lines) % 2 else (", ", ": ")) + "\n")
        when = NOW - (self.last if written is None else written)
        os.utime(self.path, (when, when))


READ = ("Read", {"file_path": "/made/up/notes.txt"})

# waiting on you: idle, and the last message asks. The first call is written three times.
t = Transcript("wait0001-wwww", ALPHA, "feature/login")
t.human(12000, "/goal An older goal")
t.human(10800, "Thanks.\n/goal Ship the login form\nStart with the validators.")
t.call(10700, "Reading the form.", [READ], copies=3).result(10690)
t.call(10600, tools=[("Edit", {"file_path": "/made/up/form.py", "old_string": "a", "new_string": "b"})]).result(10590)
t.add("pr-link", 9000, prRepository="example-org/alpha", prNumber=7, prUrl="https://github.com/example-org/alpha/pull/7")
t.call(7800, "The form validates and the PR is merged.\n\n**Needs you:** approve the migration before the next deploy.")
t.end(7800)
t.add("system", 7500, subtype="away_summary", content="Made-up recap: the form validates. (turn off recaps in the settings)")
t.write()

# waiting on you: idle, and a recap newer than the human's last message names an action
t = Transcript("wait0002-wwww", BETA)
t.human(4000, "Compare the two schemas.")
t.call(3900, "Both schemas are compared in the notes.\n\nNeeds you: nothing.").end(3900)
t.add("system", 3600, subtype="away_summary", content="Made-up recap: two schemas compared. Next: your call on which one to keep.")
t.write()

# stale: busy, and nothing written for two hours
t = Transcript("stale001-tttt", BETA)
t.human(7400, "Run the long job.").call(7300, tools=[("Bash", {"command": "sleep 600"})])
t.write(7200)

# idle-burn: eight scheduled prompts, each answered "nothing new" at 300k of context. Four are
# marked as an older CLI marks them. One wake looks twice; one line the CLI injects is no wake.
t = Transcript("idle0001-iiii", BETA)
t.add("ai-title", 14500, aiTitle="Queue watch")
for i in range(8):
    ago = 14400 - 1800 * i
    t.wake(ago, marked=i >= 4)
    t.call(ago - 10, tools=[READ], context=300000, out=100).result(ago - 20)
    if i == 2:
        t.user(ago - 25, "<system-reminder>a made-up reminder</system-reminder>", isMeta=True)
        t.call(ago - 30, tools=[READ], context=300000, out=100).result(ago - 40)
    t.call(ago - 50, "Nothing new.", context=300000, out=100).end(ago - 50)
t.write()

# spinning: a target of its launches is stopped and another is parked
t = Transcript("spin0001-ssss", SIDE, "side")
t.human(7300, "Run the bench.").call(7250, tools=[("Bash", {"command": "sh dev/lib/scarce-run.sh run --target target-s"})])
t.result(5600).call(300, "The bench stops at boot again.", stop="tool_use")
t.write()

# spinning: calls over the threshold and nothing to show. Its goal is known from a check-in.
t = Transcript("spin0002-ssss", BETA)
t.human(5000, "Find the slow query.")
for i in range(24):
    t.call(4900 - 60 * i, tools=[READ]).result(4890 - 60 * i)
t.user(600, "<task-notification>\n<summary>Goal check-in: made up</summary>\n</task-notification>\n"
       "<system-reminder>Goal check-in: \u00abFind the slow query\u00bb is not done.</system-reminder>",
       origin={"kind": "task-notification"}, queueOrigin={"kind": "task-notification", "source": "goal-checkin"},
       turnOrigin="task_notification")
t.call(590, "Still reading logs.", stop="tool_use")
t.write()

# on track: a commit, a PR opened and one merged, passed runs, calls that write, a subagent.
# An old recap asks for the human, who has answered since.
t = Transcript("track001-kkkk", ALPHA, "feature/login")
t.add("system", 18000, subtype="away_summary", content="Made-up recap: the outline is done. Next: your call on the title.")
t.human(14400, "Goal: Write the weekly report\nUse the numbers in the sheet.")
t.call(14300, tools=[("Write", {"file_path": "/made/up/report.md", "content": "x"})], context=120000).result(14290)
t.add("system", 14200, subtype="compact_boundary", content="made-up compaction")
t.user(14190, "A made-up summary of the conversation so far.", isCompactSummary=True)
t.call(14100, tools=[("Bash", {"command": "git -C /made/up commit -m report"})]).result(14090)
t.user(14080, "<local-command-caveat>made up</local-command-caveat>", isMeta=True, rowSource="harness")
t.user(14000, "<task-notification>\n<summary>a made-up task finished</summary>\n</task-notification>",
       origin={"kind": "task-notification"}, turnOrigin="task_notification")
t.user(13900, "A made-up message from another session.", isMeta=True, origin={"kind": "peer"}, turnOrigin="peer")
t.human(3600, "Also add the totals.")
for number in (7, 12, 9):
    t.add("pr-link", 3500, prRepository="example-org/alpha", prNumber=number,
          prUrl="https://github.com/example-org/alpha/pull/%d" % number)
t.call(3400, "Totals added.").end(3400, pendingBackgroundAgentCount=2)
t.human(300, "And the chart.")
t.call(290, tools=[("Bash", {"command": "git log --grep commit"})], context=60000)
t.write(120)
t = Transcript("track001-kkkk", ALPHA, "feature/login", agent="a1")
t.call(200, tools=[("Edit", {"file_path": "/made/up/chart.py", "old_string": "a", "new_string": "b"})]).call(180, "Chart drawn.")
t.write()
with open(t.path[:-len(".jsonl")] + ".meta.json", "w") as f:
    json.dump({"agentType": "general-purpose", "description": "draw the chart"}, f)

# no evidence: calls, and no commit, PR or milestone to show. The goal is the CLI's own record of a /goal command.
t = Transcript("active01-aaaa", BETA)
t.user(900, "<command-name>/goal</command-name>\n<command-message>goal</command-message>\n"
       "<command-args>Read the sheet in %s/sheets</command-args>" % HOME, rowSource="local")
t.call(890, tools=[READ]).result(880).call(870, tools=[READ])
t.write()

# idle: alive and idle, last written three days ago
t = Transcript("quiet001-qqqq", BETA)
t.human(260000, "Tidy the docs.").call(259900, "Goal: Keep the docs tidy\nNothing else is open.").end(259900)
t.write()

# an older CLI: user and assistant lines only, with no ids, marks or other records
t = Transcript("old00001-oooo", BETA, bare=True)
t.user(700, "A made-up prompt.").call(690, "A made-up answer.").call(600, "A second made-up answer.")
t.write()

# the byte cap: three calls, 2.5 MB of tool results, then two calls
t = Transcript("big00001-bbbb", BETA)
t.human(18000, "Process the batch.")
for i in range(3):
    t.call(17900 - i, tools=[READ])
for i in range(25):
    t.result(3600, "x" * 100000)
t.call(1800, tools=[READ]).result(1790).call(1780, tools=[READ])
t.write()

# ended sessions: one whose process is gone, one with no registry entry, one before the window
t = Transcript("dead0001-dddd", BETA)
t.add("ai-title", 3700, aiTitle="Typo fixer").human(3700, "Fix the typo.").call(3650, tools=[("Edit", {"file_path": "/made/up/a.md", "old_string": "a", "new_string": "b"})])
t.result(3640).call(3600, "Typo fixed.").end(3600)
t.write()
t = Transcript("gone0001-gggg", BETA)
t.add("ai-title", 5000, aiTitle="Gone without a trace").human(5000, "A made-up prompt.").call(4990, "A made-up answer.").end(4990)
t.write()
t = Transcript("past0001-pppp", BETA)
t.add("ai-title", 200000, aiTitle="Long past").human(200000, "A made-up prompt.").call(199990, "A made-up answer.")
t.write()

# a second team, for a digest that cannot hold everyone: forty working sessions, one that waits
for i in range(40):
    t = Transcript("many%04d-mmmm" % i, BETA, base="tr-many")
    t.human(600 + i, "/goal A made-up goal for session number %d, written long enough to fill a line of the digest" % i)
    t.call(590, "Reading." if i else "Halfway.\n\nNeeds you: pick the split point for the made-up batch.", stop=None if not i else "tool_use")
    t.write()
# a third team, for the labels: a typed name (the latest one), lines that give no name, two
# sessions with one title, a name from the file, a label that starts with its project, and a
# session in a linked worktree
t = Transcript("aaaa0001-nnnn", BETA, base="tr-names")
t.human(900, "Name: parser rewrite").call(890, "Noted.").end(890)
t.human(800, "  Name:   tokenizer  \nStart with the made-up lexer.").call(790, "Reading.")
t.write()
t = Transcript("bbbb0002-nnnn", BETA, base="tr-names")
t.human(900, "Name: a made-up name that is far too long to be one").call(890, "Name: not the human's")
t.wake(700, "Name: scheduled").call(690, "Looked.")
t.human(600, "Rename it.\nName: not at the start").call(590, "Done.")
t.write()
Transcript("cccc0003-nnnn", BETA, base="tr-names").human(900, "A made-up prompt.").call(890, "Reading.").write()
Transcript("dddd0004-nnnn", BETA, base="tr-names").human(900, "Name: typed one").call(890, "Reading.").write()
Transcript("eeee0005-nnnn", BETA, base="tr-names").human(900, "/goal Tidy the made-up docs").call(890, "Reading.").write()
Transcript("ffff0006-nnnn", SIDE, "side", base="tr-names").human(900, "A made-up prompt.").call(890, "Reading.").write()

# a fourth team, for Discord's limits: twelve sessions that wait with long goals and long needs
for i in range(12):
    t = Transcript("wide%04d-xxxx" % i, BETA, base="tr-wide")
    t.human(600 + i, "/goal " + "a long made-up goal %d " % i * 20)
    t.call(590, "Halfway.\n\nNeeds you: " + "decide the made-up thing %d " % i * 30)
    t.end(590)
    t.write()
EOF

# ---- fixtures: the live registry ----
sh -c 'exit 0' &
DEAD_PID=$!
wait "$DEAD_PID" || true
# live <file> <session> <cwd> <name> <kind> <status> <status age> <up-time>
live() {
  cat > "$T/sessions/$1.json" <<EOF
{"pid": $$, "sessionId": "$2", "cwd": "$3", "name": "$4", "kind": "$5", "status": "$6",
 "statusUpdatedAt": $(( (NOW - $7) * 1000 )), "startedAt": $(( (NOW - $8) * 1000 ))}
EOF
}
live $$ wait0001-wwww "$T/alpha" "login form" interactive idle 7800 18000
live s2 wait0002-wwww "$T/beta" "schema review" interactive idle 3900 9000
# Remote Control: the first session has a page (and its entry has data after the JSON object,
# as the CLI may leave it); the second one's id is not one, so it has no link.
sed -i.bak 's/"kind"/"bridgeSessionId": "session_MadeUp0001", "kind"/' "$T/sessions/$$.json"
printf '\n{"left": "over"}\n' >> "$T/sessions/$$.json"
sed -i.bak 's|"kind"|"bridgeSessionId": "session_../made/up", "kind"|' "$T/sessions/s2.json"
rm -f "$T/sessions/"*.bak
live s3 stale001-tttt "$T/beta" "long job" bg busy 10800 10900
live s4 idle0001-iiii "$T/beta" "nightly check" bg idle 1200 90000
live s5 spin0001-ssss "$T/alpha-side" "bench runner" interactive busy 300 9000
live s6 spin0002-ssss "$T/beta" "log reader" interactive busy 600 9000
live s7 track001-kkkk "$T/alpha" "report writer" interactive busy 120 9000
live s8 active01-aaaa "$T/beta" "sheet reader" interactive busy 60 1000
live s9 quiet001-qqqq "$T/beta" "docs tidy" interactive idle 259900 300000
live s10 big00001-bbbb "$T/beta" "batch job" bg busy 60 20000
mkdir -p "$T/sessions-many"
i=0
while [ "$i" -lt 40 ]; do
  live "../sessions-many/m$i" "many$(printf '%04d' "$i")-mmmm" "$T/beta" "a made-up session number $i with a long name" bg idle 60 600
  i=$((i + 1))
done
mkdir -p "$T/sessions-names" "$T/sessions-wide"
live ../sessions-names/n1 aaaa0001-nnnn "$T/beta" "an old title" interactive busy 60 900
live ../sessions-names/n2 bbbb0002-nnnn "$T/beta" "same title" interactive busy 60 900
live ../sessions-names/n3 cccc0003-nnnn "$T/beta" "same title" interactive busy 60 900
live ../sessions-names/n4 dddd0004-nnnn "$T/beta" "a title" interactive busy 60 900
live ../sessions-names/n5 eeee0005-nnnn "$T/beta" "Beta tidy-up" interactive busy 60 900
live ../sessions-names/n6 ffff0006-nnnn "$T/alpha-side" "side work" interactive busy 60 900
i=0
while [ "$i" -lt 12 ]; do
  live "../sessions-wide/w$i" "wide$(printf '%04d' "$i")-xxxx" "$T/beta" "$(awk -v i="$i" 'BEGIN { while (n++ < 8) printf "a long made-up title %d ", i }')" interactive idle 590 600
  i=$((i + 1))
done
live ../sessions-wide/q1 calm0001-xxxx "$T/beta" "calm one" interactive idle 90000 99000
live ../sessions-wide/q2 calm0002-xxxx "$T/beta" "calm two" interactive idle 90000 99000
printf '{"pid": %s, "sessionId": "old00001-oooo"}\n' "$$" > "$T/sessions/s11.json"
printf '{"pid": %s, "sessionId": "dead0001-dddd", "name": "a dead entry", "status": "busy"}\n' "$DEAD_PID" > "$T/sessions/$DEAD_PID.json"
printf 'not json\n' > "$T/sessions/broken.json"

# ---- fixtures: gh and notify.sh ----
cat > "$T/bin/gh" <<'EOF'
#!/bin/sh
# Fake gh: records the call, then answers a GraphQL query with the file of that repository. As
# the real one, it exits 1 when a number in the query is no PR, and still prints the others.
echo call >> "$FAKE/gh.calls"
printf '%s\n' "$*" >> "$FAKE/gh.args"
if [ "${FAKE_GH_FAIL:-}" = 1 ]; then echo "HTTP 502: Bad Gateway (made up)" >&2; exit 1; fi
owner=""; name=""
for a in "$@"; do
  case $a in owner=*) owner=${a#owner=} ;; name=*) name=${a#name=} ;; esac
done
# A lanes query (PRs by head branch) has its own answer, and no number that is no PR.
case "$*" in *headRefName*) cat "$FAKE/lanes-${owner}_${name}.json"; exit 0 ;; esac
cat "$FAKE/graphql-${owner}_${name}.json"
echo "gh: Could not resolve to a PullRequest with the number of 12." >&2
exit 1
EOF
cat > "$FAKE/graphql-example-org_alpha.json" <<EOF
{"data": {"repository": {
  "p7": {"number": 7, "state": "MERGED", "isDraft": false, "title": "Login form: validate the email field",
         "createdAt": "$(iso 108000)", "mergedAt": "$(iso 9000)", "closedAt": "$(iso 9000)",
         "commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": "SUCCESS"}}}]}},
  "p9": {"number": 9, "state": "OPEN", "isDraft": true, "title": "Weekly report",
         "createdAt": "$(iso 3500)", "mergedAt": null, "closedAt": null,
         "commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": "PENDING"}}}]}},
  "p12": null}},
 "errors": [{"type": "NOT_FOUND", "path": ["repository", "p12"]}]}
EOF
cat > "$T/bin/notify" <<'EOF'
#!/bin/sh
# Fake notify.sh: keeps its arguments and its stdin, and answers as the real one does.
printf '%s\n' "$*" > "$FAKE/notify.args"
cat > "$FAKE/notify.stdin"
while [ $# -gt 1 ]; do
  [ "$1" = --discord-json ] && cp "$2" "$FAKE/notify.json"
  shift
done
echo "notify: sent by a made-up sink"
EOF
chmod +x "$T/bin/gh" "$T/bin/notify"

echo "team-report: header and order"
report
is "exit 0" "$RC" 0
is "nothing on stderr" "$ERR" ""
has "time, window and the live sessions" "$OUT" "TEAM REPORT   2026-01-12 12:00 UTC   last 24h   11 session(s)"
has "counts by verdict" "$OUT" "verdicts  2 waiting on you, 1 stale, 1 idle-burn, 2 spinning, 1 on track, 3 no evidence, 1 idle"
has "the budget is a header line, not a verdict" "$OUT" "context   1 of 11 sessions over 150k"
has "total calls and volume" "$OUT" "cost      64 calls, 7.1M tokens (input side + output; a cache read counts in full)"
has "the largest waste is named" "$OUT" "waste     beta · nightly check: 5.1M tokens (71.6 % of the window) in 8 scheduled wakes that"
if [ "$(row 'WAITING ON YOU   alpha · login form')" -lt "$(row 'STALE   beta · long job')" ] \
  && [ "$(row 'STALE   beta · long job')" -lt "$(row 'IDLE-BURN   beta · nightly check')" ] \
  && [ "$(row 'IDLE-BURN   beta · nightly check')" -lt "$(row 'SPINNING   beta · log reader')" ] \
  && [ "$(row 'SPINNING   beta · log reader')" -lt "$(row 'ON TRACK   alpha · report writer')" ] \
  && [ "$(row 'ON TRACK   alpha · report writer')" -lt "$(row 'NO EVIDENCE   beta · batch job')" ] \
  && [ "$(row 'NO EVIDENCE   beta · batch job')" -lt "$(row 'IDLE   beta · docs tidy')" ]; then
  ok "needs-you first, then stale, idle-burn and spinning, then on track, no evidence, idle"
else bad "order" "$OUT"; fi
if [ "$(row 'NO EVIDENCE   beta · batch job')" -lt "$(row 'NO EVIDENCE   beta · sheet reader')" ] \
  && [ "$(row 'SPINNING   beta · log reader')" -lt "$(row 'SPINNING   alpha · bench runner')" ]; then
  ok "within a verdict, the larger volume first"; else bad "order by volume" "$OUT"; fi
is "no line is wider than 100 columns" "$(printf '%s\n' "$OUT" | wider 100)" 0
has "a long field wraps under its label" "$OUT" "            changed nothing"
hasnt "a registry entry whose process is gone is not listed" "$OUT" "Typo fixer"
hasnt "nor a transcript with no registry entry" "$OUT" "Gone without a trace"

echo "team-report: waiting on you"
B=$(block "login form")
has "verdict with its reason and age" "$B" "why       for 2h10m; its last message asks"
has "kind, status, up-time, last write, project and branch" "$B" "state     interactive, idle 2h10m, up 5h00m, last write 2h05m ago; alpha feature/login"
has "the goal is the latest /goal line the human typed" "$B" "goal      Ship the login form [/goal]"
has "the recap, with its age and without the CLI's hint" "$B" "recap     2h05m ago: Made-up recap: the form validates."
hasnt "the hint is gone" "$B" "turn off recaps"
has "the Needs you sentence of the last message" "$B" "needs you approve the migration before the next deploy."
has "its Remote Control page, from an entry with data after its JSON" "$B" "link      https://claude.ai/code/session_MadeUp0001"
is "no link line for a session with no page" "$(printf '%s\n' "$OUT" | grep -c '^  link ')" 1
has "a merged PR, by one gh call" "$B" "PRs       #7 merged"
has "streamed copies of one call count once, with the largest usage" "$B" "cost      3 calls, 123k tokens; context 40k now, 40k peak; no wakes"
has "evidence: the worktree's launch, the write, the turn, the human's messages" "$B" \
  "activity  runs: 2 passed, 1 failed; 1 call that writes; 1 turn; 2 messages from you; subagents: 0 live, 0 pending"
has "delivered: PRs opened and merged in the window, commits, milestones" "$B" \
  "delivered PRs 0 opened, 1 merged; commits 1; milestones: (no counter for this project)"
B=$(block "schema review")
has "a recap that names an action for the human" "$B" "why       for 1h00m; its recap names an action for you"
hasnt "\"Needs you: nothing\" is not a need" "$B" "needs you"
has "a folder that is no repository" "$B" "state     interactive, idle 1h05m, up 2h30m, last write 1h00m ago; beta -"
has "no ledger, no runs" "$B" "activity  0 calls that write; 1 turn; 1 message from you; subagents: 0 live, 0 pending"
has "commits unknown outside a repository" "$B" "delivered PRs 0 opened, 0 merged; commits ?;"

echo "team-report: stale, idle-burn, spinning"
B=$(block "long job")
has "busy with no write for over an hour" "$B" "why       busy, but nothing written for 2h00m"
has "a background session" "$B" "state     bg, busy 3h00m, up 3h01m, last write 2h00m ago"
has "no goal: not stated, and no title to show" "$B" "goal      (not stated)"
B=$(block "nightly check")
has "idle-burn with its share and volume, and no budget flag" "$B" \
  "why       8 of 8 wakes changed nothing and hold 100% of its calls (5.1M tokens)"
hasnt "the budget is not in the verdict" "$B" "OVER BUDGET"
has "no goal: not stated, then the title" "$B" "goal      (not stated) Queue watch"
has "no recap: the start of the last message" "$B" "last said 29m ago: Nothing new."
has "scheduled prompts are not the human" "$B" "0 messages from you"
has "cost at a large context" "$B" "cost      17 calls, 5.1M tokens; context 300k now, 300k peak; 8 wakes with 100% of the calls:"
has "wakes of both markings are counted, the injected line is not" "$B" "8 wakes with 100% of the calls: 8 changed nothing,"
has "a look and a short reply: at most one tool call" "$B" "8 changed nothing, 7 of those a look and a short reply"
B=$(block "bench runner")
has "a stopped and a parked target of its launches" "$B" "why       target target-p is parked; target target-s is stopped"
has "its failed trials; an aborted one is neither" "$B" "runs: 0 passed, 3 failed"
has "a linked worktree and its branch" "$B" "alpha-side side"
B=$(block "log reader")
has "calls over the threshold with nothing to show" "$B" "why       25 calls and nothing to show: no PR, commit, passed run or call that writes"
has "the goal from the CLI's check-in" "$B" "goal      Find the slow query [goal check-in]"
has "a goal check-in is a wake, not a message from the human" "$B" "1 message from you; subagents"
has "and it changed nothing" "$B" "1 wake with 4% of the calls: 1 changed nothing, 1 of those a look and a short reply"

echo "team-report: on track, no evidence, idle"
B=$(block "report writer")
has "what it has to show" "$B" "why       1 commit, 1 PR merged, 1 PR opened, 1 PR linked, 2 runs passed, 3 calls that write"
has "the goal from the human's first message" "$B" "goal      Write the weekly report [the human's Goal: line]"
has "a recap older than the human's last message is shown, and asks nothing" "$B" "recap     5h00m ago: Made-up recap: the outline is done."
has "human messages apart from injected lines, notices and other sessions" "$B" "3 messages from you; 2 notices"
has "commits of its own in the window, runs, turns" "$B" "activity  runs: 2 passed, 1 failed; 3 calls that write; 1 turn;"
has "its PRs opened and merged, one not checked" "$B" "delivered PRs 1 opened, 1 merged (1 not checked); commits 1;"
has "calls that write: a tool that writes, a commit, a subagent's edit; a git log is none" "$B" "; 3 calls that write;"
hasnt "a launch that names another session is not its own" "$B" "3 failed"
has "live subagents and pending background agents" "$B" "subagents: 1 live, 2 pending"
has "PRs: the latest first, state and checks; a number that is no PR" "$B" "PRs       #9 draft ci:run, #12, #7 merged"
has "calls and volume with the subagent's, context now and peak, compactions" "$B" \
  "cost      6 calls, 346k tokens (2 calls, 82k in subagents); context 60k now, 120k peak; 1 compaction; no wakes"
B=$(block "sheet reader")
has "calls and no commit, PR or milestone: no evidence" "$B" "why       2 calls, but no commit, PR opened or merged, or milestone in the window"
has "the goal from the CLI's record of /goal, home folder masked" "$B" "goal      Read the sheet in ~/sheets [/goal]"
B=$(block "docs tidy")
has "idle, with no call in the window: idle, not stale or quiet" "$B" "why       idle for 3d00h, no call in the window"
has "where it stands comes from its last lines" "$B" "goal      Keep the docs tidy [its own Goal: line]"
has "and its last message" "$B" "last said 3d00h ago: Goal: Keep the docs tidy Nothing else is open."
has "no cost" "$B" "cost      0 calls, 0 tokens; context 40k now, ? peak; no wakes"

echo "team-report: an older CLI"
B=$(block "old00001")
has "a registry entry with nothing but a pid, named by its id" "$B" "NO EVIDENCE   old00001"
has "no status, no up-time" "$B" "state     session, status unknown, last write 10m ago"
has "lines with no ids are a call each" "$B" "cost      2 calls, 82k tokens"
has "a plain user line is the human" "$B" "0 turns; 1 message from you"
has "its last message" "$B" "last said 10m ago: A second made-up answer."
mkdir -p "$T/lonely"
run TEAM_REPORT_NOW="$NOW" BOARD_SESSIONS_DIR="$T/no-such" sh "$R" --config "$T/board.conf" --no-gh
is "no registry: exit 0" "$RC" 0
has "no registry: sessions by their last write" "$OUT" "note      no session registry: a session written in the last 15 min is taken as live"
has "the ones written lately" "$OUT" "5 session(s)"
run TEAM_REPORT_NOW="$NOW" BOARD_SESSIONS_DIR="$T/no-such" BOARD_TRANSCRIPTS_DIR="$T/no-such" sh "$R" --config "$T/board.conf"
is "no registry and no transcripts: exit 0" "$RC" 0
has "a report with a note" "$OUT" "note      no transcripts folder and no session registry: there is nothing to report on"
has "and no session" "$OUT" "0 session(s)"
run TEAM_REPORT_NOW="$NOW" BOARD_TRANSCRIPTS_DIR="$T/no-such" sh "$R" --config "$T/board.conf"
has "a registry with no transcripts: every session is still listed" "$OUT" "11 session(s)"
has "as quiet" "$(block "schema review")" "why       no transcript found"
has "its name, kind and status are the registry's" "$(block "schema review")" "state     interactive, idle 1h05m, up 2h30m; beta -"

echo "team-report: the byte cap"
report --no-gh
has "inside the cap, the whole window is read" "$(block "batch job")" "cost      5 calls, 205k tokens"
hasnt "and nothing is said" "$(block "batch job")" "REPORT_TAIL_MB"
run TEAM_REPORT_NOW="$NOW" REPORT_TAIL_MB=1 sh "$R" --config "$T/board.conf" --no-gh
B=$(block "batch job")
has "past the cap, only the transcript's end is read" "$B" "cost      2 calls, 82k tokens"
has "and the block says what its counts cover" "$B" "note      the window was cut by REPORT_TAIL_MB: the counts cover the last 30m of the 24h"

echo "team-report: window and ended sessions"
report --hours 0.1 --no-gh
has "a shorter window" "$OUT" "last 0.1h"
has "counts only what is inside it" "$(block "report writer")" "cost      3 calls, 143k tokens (2 calls, 82k in subagents)"
has "a session with nothing inside it is quiet" "$OUT" "QUIET   beta · sheet reader"
has "a session that asked before the window is still waiting" "$(block "login form")" "why       for 2h10m; its last message asks"
report --all
has "--all adds sessions that ended inside the window" "$OUT" "13 session(s)"
has "a session whose process is gone, by its title" "$(block "Typo fixer")" "state     session, ended 1h00m ago; beta -"
has "judged like the others: an edit is no evidence" "$OUT" "NO EVIDENCE   beta · Typo fixer"
has "a session with no registry entry, by its title" "$OUT" "NO EVIDENCE   beta · Gone without a trace"
hasnt "a session last written before the window is not listed" "$OUT" "Long past"

echo "team-report: gh"
rm -f "$FAKE/gh.calls" "$FAKE/gh.args"
rm -rf "$T/state/agent-harness/board-cache"
report
is "one gh call for one repository" "$(calls)" 1
has "it asks for the linked PRs by number" "$(cat "$FAKE/gh.args")" "p12: pullRequest(number: 12)"
has "of that repository" "$(cat "$FAKE/gh.args")" "-f owner=example-org -f name=alpha"
report
is "the answer is cached between runs" "$(calls)" 1
run TEAM_REPORT_NOW="$NOW" GH="$T/bin/gh" BOARD_GH_CACHE_SEC=0 FAKE_GH_FAIL=1 sh "$R" --config "$T/board.conf"
is "a failing gh is not a failure" "$RC" 0
has "it is a note with the reason" "$OUT" "note      PRs of example-org/alpha not checked: gh error: HTTP 502"
has "a PR whose state is not known is listed by number" "$(block "report writer")" "PRs       #9, #12, #7"
has "and still counts as something to show" "$(block "report writer")" "3 PRs linked"
run TEAM_REPORT_NOW="$NOW" GH=no-such-gh sh "$R" --config "$T/board.conf"
is "a missing gh is not a failure" "$RC" 0
has "it is a note" "$OUT" "note      PR states not checked: gh not found"
before=$(calls)
report --no-gh
has "--no-gh is a note" "$OUT" "note      PR states not checked: --no-gh"
is "and calls nothing" "$(calls)" "$before"

echo "team-report: config"
run TEAM_REPORT_NOW="$NOW" REPORT_SPIN_CALLS=30 sh "$R" --config="$T/board.conf" --no-gh
has "the environment wins over the config file" "$OUT" "NO EVIDENCE   beta · log reader"
run TEAM_REPORT_NOW="$NOW" STATUS_BOARD_CONF="$T/board.conf" REPORT_STALE_MIN=180 REPORT_IDLE_WAKES=9 BOARD_CONTEXT_BUDGET=400000 sh "$R" --no-gh
hasnt "REPORT_STALE_MIN moves the stale rule" "$OUT" "STALE"
hasnt "REPORT_IDLE_WAKES moves the idle-burn rule" "$OUT" "IDLE-BURN"
hasnt "BOARD_CONTEXT_BUDGET moves the budget flag" "$OUT" "OVER BUDGET"
has "STATUS_BOARD_CONF names the config" "$OUT" "11 session(s)"
run TEAM_REPORT_NOW="$NOW" REPORT_IDLE_SHARE=101 REPORT_SHORT_REPLY=5 sh "$R" --config "$T/board.conf" --no-gh
hasnt "REPORT_IDLE_SHARE moves the idle-burn rule" "$OUT" "IDLE-BURN"
has "REPORT_SHORT_REPLY is the length of a short reply" "$(block "nightly check")" "8 changed nothing, 0 of those a look and a short reply"
run TEAM_REPORT_NOW="$NOW" REPORT_WRITE_TOOLS="Read" sh "$R" --config "$T/board.conf" --no-gh
has "REPORT_WRITE_TOOLS names the tools that write" "$(block "log reader")" "why       25 calls, 24 calls that write, but no commit"
run TEAM_REPORT_NOW="$NOW" REPORT_CHANGE_COMMANDS='git' sh "$R" --config "$T/board.conf" --no-gh
has "REPORT_CHANGE_COMMANDS names the shell commands that write" "$(block "report writer")" "; 4 calls that write;"
run TEAM_REPORT_NOW="$NOW" XDG_STATE_HOME="$T/empty-state" sh "$R" --no-gh
is "no config: exit 0" "$RC" 0
has "no config: the report is still written" "$OUT" "TEAM REPORT"

echo "team-report: usage"
report --bogus; is "unknown option" "$RC" 4
report --hours 0; is "--hours 0" "$RC" 4
report --hours soon; is "--hours needs a number" "$RC" 4
report --format html; is "unknown format" "$RC" 4
run sh "$R" --config "$T/no-such.conf"; is "a named config that does not exist" "$RC" 4
has "said under its own name" "$ERR" "team-report: no config file at"
run REPORT_SPIN_CALLS=many sh "$R" --config "$T/board.conf" --no-gh; is "a setting that is not a number" "$RC" 4
run REPORT_CHANGE_COMMANDS='(' sh "$R" --config "$T/board.conf" --no-gh; is "a pattern that does not compile" "$RC" 4
report --help; is "--help exits 0" "$RC" 0
has "and prints the usage" "$OUT" "--format {text,markdown,digest}"

echo "team-report: markdown"
report --format markdown
is "markdown exits 0" "$RC" 0
has "a title" "$(printf '%s\n' "$OUT" | head -1)" "# Team report, 2026-01-12 12:00 UTC"
has "a table: its header" "$OUT" "| Session | Verdict | Tokens | Calls | Ctx | PRs opened | PRs merged | Commits | Milestones |"
has "numbers to the right" "$OUT" "|:--|:--|--:|--:|--:|--:|--:|--:|:--|"
has "a row: the verdict in bold, the numbers as code" "$OUT" \
  "| alpha · login form | **WAITING ON YOU** | \`123k\` | \`3\` | \`40k\` | \`0\` | \`1\` | \`1\` | - |"
has "a context over the budget" "$OUT" "| beta · nightly check | **IDLE-BURN** | \`5.1M\` | \`17\` | **\`300k!\`** | \`0\` | \`0\` | \`?\` | - |"
is "a row per session" "$(printf '%s\n' "$OUT" | grep -c '^| .* | \*\*')" 11
if [ "$(row '| Session |')" -lt "$(row '## WAITING ON YOU')" ]; then ok "the table comes before the sections"; else bad "markdown order" "$OUT"; fi
has "the Remote Control page" "$OUT" "- Link: <https://claude.ai/code/session_MadeUp0001>"
is "only where there is one" "$(printf '%s\n' "$OUT" | grep -c '^- Link: ')" 1
has "a section per session" "$OUT" "## WAITING ON YOU: alpha · login form"
has "the goal in full" "$OUT" "- Goal: Ship the login form  [/goal]"
has "each PR with its link, state and title" "$OUT" "  - [example-org/alpha#9](https://github.com/example-org/alpha/pull/9) draft ci:run: Weekly report"
has "a PR whose state is not known" "$OUT" "  - [example-org/alpha#12](https://github.com/example-org/alpha/pull/12) (state not checked)"
has "the session id, for a look at its transcript" "$OUT" "(session wait0001)"

echo "team-report: the table"
report
TABLE=$(printf '%s\n' "$OUT" | awk '/^SESSION / { on = 1 } on && /^$/ { exit } on')
is "a two-word heading goes on two lines" "$(printf '%s\n' "$OUT" | grep -B1 '^SESSION ' | head -1 | tr -s ' ')" " PRS PRS"
is "a header and a row per session" "$(printf '%s\n' "$TABLE" | wc -l | tr -d ' ')" 12
is "the header" "$(printf '%s\n' "$TABLE" | sed -n 1p)" \
  "SESSION                VERDICT         TOKENS   CALLS     CTX  OPENED  MERGED  COMMITS  MILESTONES"
is "a row: label, verdict in upper case, numbers to the right, counts" "$(printf '%s\n' "$TABLE" | sed -n 2p)" \
  "alpha · login form     WAITING ON YOU    123k       3     40k       0       1        1  -"
is "a context over the budget has a mark" "$(printf '%s\n' "$TABLE" | grep 'nightly check')" \
  "beta · nightly check   IDLE-BURN         5.1M      17   300k!       0       0        ?  -"
is "the rows are in the report's order" "$(printf '%s\n' "$TABLE" | sed -n '8p;12p' | cut -c1-21 | tr '\n' '|')" \
  "alpha · report writer|beta · docs tidy     |"
is "no row is wider than 100 columns" "$(printf '%s\n' "$TABLE" | wider 100)" 0
hasnt "no colour when the output is not a terminal" "$OUT" "$(printf '\033')"
run TEAM_REPORT_NOW="$NOW" BOARD_SESSIONS_DIR="$T/sessions-wide" BOARD_TRANSCRIPTS_DIR="$T/tr-wide" sh "$R" --config "$T/board.conf" --no-gh
is "long labels: no line is wider than 100 columns" "$(printf '%s\n' "$OUT" | wider 100)" 0
has "a long label goes on to a second line" "$OUT" "beta · a long made-up    WAITING ON YOU"
has "and is cut only there" "$OUT" "title 0 a long made-u.."
run TEAM_REPORT_NOW="$NOW" sh "$R" --config "$T/board.conf" --no-gh --all
has "calls that write do not make it on track when it delivered nothing" "$OUT" "beta · Typo fixer        NO EVIDENCE        82k       2     40k       0       0        ?  -"
on_terminal TEAM_REPORT_NOW="$NOW" sh "$R" --config "$T/board.conf" --no-gh > "$T/tty.out"
if grep -q "$(printf '\033\\[33mWAITING ON YOU\033\\[0m')" "$T/tty.out"; then ok "on a terminal the verdict is coloured"; else bad "colour" "no amber verdict"; fi
on_terminal NO_COLOR=1 TEAM_REPORT_NOW="$NOW" sh "$R" --config "$T/board.conf" --no-gh > "$T/tty.out"
if grep -q "$(printf '\033')" "$T/tty.out"; then bad "NO_COLOR" "colour in the output"; else ok "NO_COLOR turns it off"; fi
has "and the table is still there" "$(cat "$T/tty.out")" "SESSION "

echo "team-report: labels"
# nteam QUOTA-LOG [option...]: the report on the team of the labels, where a counter gives each
# session in beta a milestone (the one in alpha-side has a commit): no session needs attention
nteam() {
  log=$1
  shift
  run TEAM_REPORT_NOW="$NOW" BOARD_SESSIONS_DIR="$T/sessions-names" BOARD_TRANSCRIPTS_DIR="$T/tr-names" BOARD_QUOTA_LOG="$log" \
    BOARD_PROJECTS="$T/beta" REPORT_MILESTONES="beta${TAB}printf '%s\\tread\\t1\\n' '$T/beta'" \
    sh "$R" --config "$T/board.conf" --no-gh "$@"
}
names() { run TEAM_REPORT_NOW="$NOW" BOARD_SESSIONS_DIR="$T/sessions-names" BOARD_TRANSCRIPTS_DIR="$T/tr-names" "$@" sh "$R" names --config "$T/board.conf"; }
names
is "names exits 0" "$RC" 0
is "one line per session" "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" 6
is "a typed name: the latest, with the project in front" "$(printf '%s\n' "$OUT" | grep '^aaaa0001')" \
  "aaaa0001${TAB}beta · tokenizer${TAB}typed${TAB}beta${TAB}"
is "a long line, the session's own, a wake's and one inside a message give no name; the same text gets the id" \
  "$(printf '%s\n' "$OUT" | grep '^bbbb0002')" "bbbb0002${TAB}beta · same title (bbbb)${TAB}title${TAB}beta${TAB}"
is "both of the two that read the same" "$(printf '%s\n' "$OUT" | grep '^cccc0003' | cut -f 2)" "beta · same title (cccc)"
is "a label that starts with its project is left as it is; the goal's start" "$(printf '%s\n' "$OUT" | grep '^eeee0005')" \
  "eeee0005${TAB}Beta tidy-up${TAB}title${TAB}beta${TAB}Tidy the made-up docs"
is "a linked worktree has its project's name" "$(printf '%s\n' "$OUT" | grep '^ffff0006')" \
  "ffff0006${TAB}alpha · side work${TAB}title${TAB}alpha${TAB}"
is "with no names file the typed name stands" "$(printf '%s\n' "$OUT" | grep '^dddd0004' | cut -f 2,3)" "beta · typed one${TAB}typed"
printf '# made-up names\n\ndddd00\tfrom the file\ndddd0004-n\tthe longer prefix\ndddd\ttoo short a prefix\ncccc0003\tbeta: its own\nzzzz9999\tnobody\n' > "$T/names.tsv"
names REPORT_NAMES_FILE="$T/names.tsv"
is "the names file wins over a typed name, the longest prefix first" "$(printf '%s\n' "$OUT" | grep '^dddd0004' | cut -f 2,3)" \
  "beta · the longer prefix${TAB}file"
is "a file label that starts with the project" "$(printf '%s\n' "$OUT" | grep '^cccc0003' | cut -f 2,3)" "beta: its own${TAB}file"
is "and the other one is no duplicate now" "$(printf '%s\n' "$OUT" | grep '^bbbb0002' | cut -f 2)" "beta · same title"
mkdir -p "$T/config/agent-harness"
printf 'aaaa0001\tfrom the default file\n' > "$T/config/agent-harness/session-names.tsv"
names
is "the default names file is in the config folder" "$(printf '%s\n' "$OUT" | grep '^aaaa0001' | cut -f 2,3)" "beta · from the default file${TAB}file"
rm -f "$T/config/agent-harness/session-names.tsv"
if [ -s "$T/state/agent-harness/session-names-cache.json" ]; then ok "where each transcript was read to is kept"; else bad "cache" "no cache file"; fi
python3 -c 'import json, sys
line = {"type": "user", "timestamp": sys.argv[2], "turnOrigin": "human", "message": {"role": "user", "content": [{"type": "text", "text": "Name: third name"}]}}
open(sys.argv[1], "a").write(json.dumps(line) + "\n")' "$T/tr-names/-p-beta/aaaa0001-nnnn.jsonl" "$(iso 60)"
names
is "a name typed since the last run is read" "$(printf '%s\n' "$OUT" | grep '^aaaa0001' | cut -f 2)" "beta · third name"
run TEAM_REPORT_NOW="$NOW" BOARD_SESSIONS_DIR="$T/sessions-names" BOARD_TRANSCRIPTS_DIR="$T/tr-names" REPORT_NAMES_FILE="$T/names.tsv" \
  sh "$R" --config "$T/board.conf" --no-gh
has "the report's blocks carry the labels" "$OUT" "NO EVIDENCE   beta · the longer prefix"
has "and its table" "$OUT" "beta · third name "
report names --send; is "names with --send is a usage error" "$RC" 4

echo "team-report: digest"
report --format digest
is "digest exits 0" "$RC" 0
is "the digest is one line: date, sessions, calls, tokens, verdicts" "$OUT" \
  "team report Mon 2026-01-12, last 24h: 11 sessions, 64 calls, 7.1M tokens; 2 waiting on you, 1 stale, 1 idle-burn, 2 spinning, 1 on track, 3 no evidence, 1 idle; context 1 of 11 sessions over 150k"
report --show-json; is "--show-json without the digest format is a usage error" "$RC" 4

echo "team-report: the Discord message"
# emb EXPRESSION: a python expression over d, the JSON that --show-json printed; E is d["embeds"]
emb() { python3 -c 'import json, sys
d = json.load(open(sys.argv[1])); E = d["embeds"]
chars = lambda e: len(e.get("title", "")) + len(e.get("description", "")) + sum(len(f["name"]) + len(f["value"]) for f in e.get("fields", []))
fields = lambda e: {f["name"]: f["value"] for f in e.get("fields", [])}
print(eval(sys.argv[2]))' "$T/embeds.json" "$1"; }
show() { "$@" --format digest --show-json; printf '%s\n' "$OUT" > "$T/embeds.json"; }
RED=15548997 AMBER=15774258 GREEN=5763719 GREY=9807270
show report
is "--show-json exits 0" "$RC" 0
has "the digest line goes to stderr" "$ERR" "team report Mon 2026-01-12, last 24h: 11 sessions"
is "it parses, and has embeds and no mentions" "$(emb 'sorted(d)')" "['allowed_mentions', 'embeds']"
is "nobody is pinged" "$(emb 'd["allowed_mentions"]')" "{'parse': []}"
is "the summary's title" "$(emb 'E[0]["title"]')" "Team report · Mon 2026-01-12 · last 24h"
is "its description: the counts, the numbers in bold" "$(emb 'E[0]["description"]')" \
  "**2** waiting on you · **1** stale · **1** idle-burn · **2** spinning · **1** on track · **3** no evidence · **1** idle
context: **1** of 11 sessions over 150k"
is "its fields" "$(emb 'fields(E[0])')" "{'Sessions': '**11**', 'Calls': '**64**', 'Tokens': '**7.1M**', 'Waste': '**5.1M** · 72.1 %'}"
is "its fields sit side by side" "$(emb 'all(f["inline"] for f in E[0]["fields"])')" True
is "red with a stale session" "$(emb 'E[0]["color"]')" "$RED"
is "no kind and project in front" "$(emb '"[info]" in json.dumps(d)')" False
is "sessions: who waits on you, spinning, stale, idle-burn, on track, active; the rest in the last embed" \
  "$(emb '" | ".join(e["title"] for e in E[1:])')" \
  "alpha · login form | beta · schema review | beta · log reader | alpha · bench runner | beta · long job | beta · nightly check | alpha · report writer | beta · batch job | 2 more · 1 quiet"
is "colours by verdict" "$(emb '[e["color"] for e in E[1:]]')" "[$AMBER, $AMBER, $RED, $RED, $RED, $RED, $GREEN, $AMBER, $GREY]"
is "a session with a Remote Control page: its title links there" "$(emb 'E[1].get("url")')" "https://claude.ai/code/session_MadeUp0001"
is "an id that is not one gives no link" "$(emb '[e.get("url") for e in E[2:]]')" "[None, None, None, None, None, None, None, None]"
is "a session's description is its goal" "$(emb 'E[1]["description"]')" "Ship the login form"
is "or its recap" "$(emb 'E[2]["description"]')" "Made-up recap: two schemas compared. Next: your call on which one to keep."
is "its fields" "$(emb 'fields(E[1])')" \
  "{'Verdict': '**WAITING ON YOU**', 'Tokens': '**123k** · 3 calls', 'Context': '**40k**', 'PRs': '**0** opened · **1** merged', 'Commits': '**1**', 'Milestones': '-', 'Needs you': 'approve the migration before the next deploy.'}"
is "Needs you has a line of its own" "$(emb '[f["inline"] for f in E[1]["fields"]]')" "[True, True, True, True, True, True, False]"
is "the verdict alone" "$(emb 'fields(E[6])["Verdict"]')" "**IDLE-BURN**"
is "a context over the budget has a mark" "$(emb 'fields(E[6])["Context"]')" "**300k!**"
is "nothing delivered" "$(emb 'fields(E[6])["PRs"] + " " + fields(E[6])["Commits"]')" "**0** opened · **0** merged **?**"
is "the peak when it differs" "$(emb 'fields(E[7])["Context"]')" "**60k** · peak 120k"
is "no Needs you field when nothing is asked" "$(emb '"Needs you" in fields(E[7])')" False
is "the last embed: who got no embed, with the verdict, then the quiet" "$(emb 'E[-1]["description"].split("\n")')" \
  "['beta · sheet reader: **NO EVIDENCE**', 'old00001: **NO EVIDENCE**', 'beta · docs tidy: idle']"
is "at most 10 embeds" "$(emb 'len(E)')" 10
# Twelve sessions that all wait, with long labels, goals and needs, and two quiet ones.
show run TEAM_REPORT_NOW="$NOW" BOARD_SESSIONS_DIR="$T/sessions-wide" BOARD_TRANSCRIPTS_DIR="$T/tr-wide" sh "$R" --config "$T/board.conf" --no-gh
is "14 sessions with long text: at most 10 embeds" "$(emb 'len(E) <= 10')" True
is "at most 6,000 characters over all embeds" "$(emb 'sum(chars(e) for e in E) <= 6000')" True
is "and the room is used" "$(emb 'sum(chars(e) for e in E) > 4500')" True
is "titles, descriptions and field values within Discord's limits" \
  "$(emb 'all(len(e["title"]) <= 256 and len(e.get("description", "")) <= 4096 and all(0 < len(f["value"]) <= 1024 for f in e.get("fields", [])) for e in E)')" True
is "a goal is cut to 160 characters" "$(emb 'len(E[1]["description"])')" 160
is "what it needs is cut to 300" "$(emb 'len(fields(E[1])["Needs you"])')" 300
OWN=$(emb 'len(E) - 2')
is "the last embed counts the sessions it folds" "$(emb 'E[-1]["title"]')" "$((12 - OWN)) more · 2 quiet"
is "each by label and verdict, the quiet last, and what it cannot name is counted" \
  "$(emb '(lambda lines: sum(1 for l in lines if l.endswith((": **WAITING ON YOU**", ": quiet"))) + sum(int(l.split()[1]) for l in lines if l.endswith("more in the full report")))(E[-1]["description"].split("\n"))')" "$((12 - OWN + 2))"
has "the first of them waits" "$(emb 'E[-1]["description"].split("\n")[0]')" ": **WAITING ON YOU**"
is "amber when the most urgent thing is a wait" "$(emb 'E[0]["color"]')" "$AMBER"
is "no wake that changed nothing: no waste" "$(emb 'fields(E[0])["Waste"]')" none
show nteam "$T/no-such.tsv"
is "green when nothing needs attention" "$(emb 'set(e["color"] for e in E)')" "{$GREEN}"
is "with no quiet session and room for all: the summary and an embed each" "$(emb 'len(E)')" 7
show run TEAM_REPORT_NOW="$NOW" BOARD_SESSIONS_DIR="$T/sessions-many" BOARD_TRANSCRIPTS_DIR="$T/tr-many" sh "$R" --config "$T/board.conf" --no-gh
is "40 sessions: 10 embeds" "$(emb 'len(E)')" 10
is "within 6,000 characters" "$(emb 'sum(chars(e) for e in E) <= 6000')" True
is "the one that waits comes first" "$(emb 'E[1]["title"]')" "beta · a made-up session number 0 with a long name"
is "the rest are counted" "$(emb 'E[-1]["title"]')" "32 more"
is "and named, each on a line" "$(emb 'len(E[-1]["description"].split("\n"))')" 32

echo "team-report: send"
report --format digest --send
is "--send exits 0" "$RC" 0
is "notify.sh is called with the kind, the project, the half-day key and the message's file" \
  "$(sed 's/--discord-json [^ ]*/--discord-json FILE/' "$FAKE/notify.args")" \
  "send --kind info --project team --key team-report-2026-01-12-pm --discord-json FILE -"
is "the digest line goes in on stdin" "$(cat "$FAKE/notify.stdin")" "$(printf '%s\n' "$OUT" | sed '$d')"
is "what notify.sh said is printed last" "$(printf '%s\n' "$OUT" | tail -1)" "notify: sent by a made-up sink"
show report
if python3 -c 'import json, sys
sys.exit(0 if json.load(open(sys.argv[1])) == json.load(open(sys.argv[2])) else 1)' "$FAKE/notify.json" "$T/embeds.json"; then
  ok "the file is the message that --show-json prints"; else bad "sent file" "$(cat "$FAKE/notify.json")"; fi
if [ -e "$(sed 's/.*--discord-json \([^ ]*\) .*/\1/' "$FAKE/notify.args")" ]; then bad "temp file" "still there"; else ok "the file is removed afterwards"; fi
run TEAM_REPORT_NOW=$((NOW - 14400)) GH="$T/bin/gh" TEAM_REPORT_NOTIFY="$T/bin/notify" sh "$R" --config "$T/board.conf" --no-gh --send
has "a morning report has the morning key" "$(cat "$FAKE/notify.args")" "--key team-report-2026-01-12-am "
has "--send with the text format prints the report" "$OUT" "TEAM REPORT   2026-01-12 08:00 UTC"
has "and sends the digest" "$(sed -n 1p "$FAKE/notify.stdin")" "team report Mon 2026-01-12, last 24h"

echo "team-report: the away summary"
: > "$FAKE/notify.args"
report --no-gh --format digest --send --if-away 24
is "--if-away with a message from the human in that time exits 0" "$RC" 0
has "and says why nothing was sent" "$(printf '%s\n' "$OUT" | tail -1)" "not sent, you wrote to a session"
is "and notify.sh is not called" "$(cat "$FAKE/notify.args")" ""
report --no-gh --format digest --send --if-away 0.01
has "with no message from the human in that time it is sent under its own key, once per that long" \
  "$(cat "$FAKE/notify.args")" "--key team-report-away --quiet-min 1 --discord-json"
report --no-gh --send --if-away 48; is "--if-away above --hours is a usage error" "$RC" 4
report --no-gh --if-away 2; is "--if-away without --send is a usage error" "$RC" 4
rm -f "$FAKE/notify.args"
report --no-gh
if [ -f "$FAKE/notify.args" ]; then bad "without --send nothing is sent" "notify.sh was called"; else ok "without --send nothing is sent"; fi
report --no-gh --format digest --show-json
if [ -f "$FAKE/notify.args" ]; then bad "--show-json sends nothing" "notify.sh was called"; else ok "--show-json sends nothing"; fi
run TEAM_REPORT_NOW="$NOW" TEAM_REPORT_NOTIFY="$T/no-such-notify" sh "$R" --config "$T/board.conf" --no-gh --send
is "a missing notify.sh is not a failure" "$RC" 0
has "it is said" "$(printf '%s\n' "$OUT" | tail -1)" "team-report: not sent, no notify.sh beside this script"
# shellcheck disable=SC2016  # the fake curl is written out as it is
printf '#!/bin/sh\ncat > /dev/null\nfor a in "$@"; do case $a in @*) cp "${a#@}" "$FAKE/posted.json" ;; esac; done\nprintf 204\n' > "$T/bin/curl"
chmod +x "$T/bin/curl"
real() { run TEAM_REPORT_NOW="$NOW" NOTIFY_NOW="$NOW" NOTIFY_CURL="$T/bin/curl" NOTIFY_DISCORD_WEBHOOK_URL=https://hooks.invalid/w/made-up "$@" \
  sh "$R" --config "$T/board.conf" --no-gh --format digest --send; cp "$FAKE/posted.json" "$T/embeds.json"; }
real
is "through the real notify.sh: its answer, and no complaint about the file" "$(printf '%s\n' "$OUT" | tail -1)" "notify: sent by discord (team-report-2026-01-12-pm)"
is "the post is the embeds, with no plain line" "$(emb 'sorted(d)')" "['allowed_mentions', 'embeds']"
is "and starts with the summary" "$(emb 'E[0]["title"]')" "Team report · Mon 2026-01-12 · last 24h"
has "the attention file has the digest line" "$(cat "$T/state/agent-harness/attention.tsv")" "team report Mon 2026-01-12, last 24h: 11 sessions"
real NOTIFY_QUIET_MIN=0 BOARD_SESSIONS_DIR="$T/sessions-wide" BOARD_TRANSCRIPTS_DIR="$T/tr-wide"
is "notify.sh takes the message of the long team too" "$(printf '%s\n' "$OUT" | tail -1)" "notify: sent by discord (team-report-2026-01-12-pm)"
is "as embeds" "$(emb 'len(E) > 5')" True

echo "team-report: plan quota"
# quota_log FILE ROW...: write a quota log. A row is "AGO 5H_PCT 5H_RESETS WEEK_PCT WEEK_RESETS":
# seconds before NOW, then each window's percentage and its reset time in seconds after NOW;
# "-" is an empty field. bin/test-status-board.sh has every state and this fixture's arithmetic.
quota_log() {
  log=$1
  shift
  mkdir -p "$(dirname "$log")"
  printf 'epoch\tfive_hour_pct\tfive_hour_resets\tseven_day_pct\tseven_day_resets\n' > "$log"
  printf '%s\n' "$@" | awk -v now="$NOW" '
    function at(x) { return x == "-" ? "" : sprintf("%d", now + x) }
    function pct(x) { return x == "-" ? "" : x }
    { printf "%d\t%s\t%s\t%s\t%s\n", now - $1, pct($2), at($3), pct($4), at($5) }' >> "$log"
}
WEEK="week 21% used, 5% elapsed, pace 2.5%/h (last hour 4.0%/h): out in ~32h, 5d before reset"
COUNTS="2 waiting on you, 1 stale, 1 idle-burn, 2 spinning, 1 on track, 3 no evidence, 1 idle; context 1 of 11 sessions over 150k"
quota_log "$T/state/agent-harness/quota-log.tsv" "3600 - - 17 574560" "1800 - - 19 574560" "0 - - 21 574560"
report
is "text: the board's line under the title, from the log at its default path" "$(printf '%s\n' "$OUT" | sed -n 2p)" "QUOTA $WEEK  FAST"
has "text: then the counts" "$(printf '%s\n' "$OUT" | sed -n 3p)" "  verdicts  2 waiting on you"
report --format markdown
has "markdown: a line of the header" "$OUT" "- Quota: $WEEK FAST"
report --format digest
is "digest: each window's state ends the line" "$OUT" "team report Mon 2026-01-12, last 24h: 11 sessions, 64 calls, 7.1M tokens; $COUNTS; quota week 21% FAST"
report --format digest --send
has "the digest that is sent has it" "$(cat "$FAKE/notify.stdin")" "; quota week 21% FAST"
cp "$FAKE/notify.json" "$T/embeds.json"
is "the message: the quota line first, the percentage and the state in bold" "$(emb 'E[0]["description"].split("\n")[0]')" \
  "week **21%** used, 5% elapsed, pace 2.5%/h (last hour 4.0%/h): out in ~32h, 5d before reset **FAST**"
has "then the counts" "$(emb 'E[0]["description"].split("\n")[1]')" "**2** waiting on you"
show nteam "$T/state/agent-harness/quota-log.tsv"
is "a fast window makes a quiet team's summary amber" "$(emb 'E[0]["color"]')" "$AMBER"
quota_log "$T/critical.tsv" "1800 - - 37 302400" "0 - - 40 302400"
show nteam "$T/critical.tsv"
is "a critical window makes it red" "$(emb 'E[0]["color"]')" "$RED"
has "and says so in bold" "$(emb 'E[0]["description"]')" "**CRITICAL**"
rm -f "$T/state/agent-harness/quota-log.tsv"
quota_log "$T/elsewhere/quota.tsv" "1200 18 9000 39.5 302400" "0 20 9000 40.5 302400"
{ cat "$T/board.conf"; printf 'BOARD_QUOTA_LOG="%s"\n' "$T/elsewhere/quota.tsv"; } > "$T/quota.conf"
run TEAM_REPORT_NOW="$NOW" sh "$R" --config "$T/quota.conf" --no-gh --format digest
has "BOARD_QUOTA_LOG in the config file: the week, then the 5-hour window" "$OUT" "; $COUNTS; quota week 40.5% ok, 5h 20% ok"
show run TEAM_REPORT_NOW="$NOW" sh "$R" --config "$T/quota.conf" --no-gh
is "the message has a line for each, then the counts" "$(emb 'E[0]["description"].split("\n")[:2]')" \
  "['week **40.5%** used, 50% elapsed, pace 0.5%/h (last hour 3.0%/h): lasts to the reset in 4d **ok**', '5h **20%** used, 50% elapsed, pace 8.0%/h (last hour 6.0%/h): lasts to the reset in 2h30m **ok**']"
has "and the counts after both" "$(emb 'E[0]["description"].split("\n")[2]')" "**2** waiting on you"
# The team too large for one message: sessions are folded, the quota lines are not.
show run TEAM_REPORT_NOW="$NOW" BOARD_QUOTA_LOG="$T/elsewhere/quota.tsv" BOARD_SESSIONS_DIR="$T/sessions-many" \
  BOARD_TRANSCRIPTS_DIR="$T/tr-many" sh "$R" --config "$T/board.conf" --no-gh
is "a long message with quota lines keeps Discord's limit" "$(emb 'len(E) == 10 and sum(chars(e) for e in E) <= 6000')" True
has "and keeps the week's line" "$(emb 'E[0]["description"]')" "week **40.5%** used"
has "and the 5-hour window's" "$(emb 'E[0]["description"]')" "5h **20%** used"
run TEAM_REPORT_NOW="$NOW" BOARD_QUOTA_LOG="$T/no-such.tsv" sh "$R" --config "$T/board.conf" --no-gh --format digest
is "no log: exit 0" "$RC" 0
has "no log: the line ends with the counts" "$OUT" "tokens; $COUNTS"
hasnt "and there is no quota line" "$OUT" "quota"

# ---- which session a live process is in ----
# Made-up entries whose process moved on: one by a chain of continued-in records, one (busy and
# silent) to the newest transcript of its folder and cwd that nobody claims, two that come to one
# session, and one with nowhere to go.
python3 - "$T" "$NOW" <<'EOF'
import json, os, sys, time
T, NOW = sys.argv[1], int(sys.argv[2])
folder = os.path.join(T, "tr-moved", "-p-beta")
os.makedirs(folder, exist_ok=True)


def transcript(session, began, written, title=None, cwd=T + "/beta", then=None, came_from=None):
    stamp = lambda ago: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(NOW - ago))
    lines = [{"type": "derived-from", "sessionId": session, "v": 1,
              "sessions": [{"id": came_from, "type": "made-up", "via": "clear"}]}] if came_from else []
    lines += [{"type": "user", "timestamp": stamp(began), "cwd": cwd, "sessionId": session,
              "message": {"role": "user", "content": "A made-up prompt."}}]
    if title:
        lines.append({"type": "ai-title", "aiTitle": title, "sessionId": session})
    lines.append({"type": "assistant", "timestamp": stamp(written), "cwd": cwd, "sessionId": session,
                  "message": {"role": "assistant", "content": [{"type": "text", "text": "Made up."}],
                              "usage": {"input_tokens": 1000, "output_tokens": 10}}})
    if then:
        lines.append({"type": "continued-in", "timestamp": stamp(written), "sessionId": session,
                      "continuedInSessionId": then})
    path = os.path.join(folder, session + ".jsonl")
    with open(path, "w") as f:
        f.write("".join(json.dumps(line) + "\n" for line in lines))
    os.utime(path, (NOW - written, NOW - written))


transcript("movd0001-aaaa", 9000, 3000, "Chain start", then="movd0002-aaaa")
transcript("movd0002-aaaa", 3000, 2000, "Chain middle", then="movd0003-aaaa")
transcript("movd0003-aaaa", 2000, 100, "Chain end")
transcript("movd0010-bbbb", 9000, 7000, "Old backtest")
transcript("movd0011-bbbb", 5000, 60, "New backtest")
transcript("movd0012-bbbb", 4000, 30, "Elsewhere", cwd=T + "/alpha")
transcript("movd0013-cccc", 4000, 20, "Claimed one")
transcript("movd0014-bbbb", 8000, 40, "Began too early")
transcript("movd0020-dddd", 9000, 3000, "Handed over", then="movd0021-dddd")
transcript("movd0021-dddd", 3000, 50, "Background half")
transcript("movd0030-ffff", 9000, 3000, "Nowhere to go")
# A live process appends lines with no time to the transcript its entry names: no activity.
transcript("movd0040-gggg", 9000, 7000, "Old after bookkeeping")
with open(os.path.join(folder, "movd0040-gggg.jsonl"), "a") as f:
    f.write(json.dumps({"type": "bridge-session", "sessionId": "movd0040-gggg"}) + "\n")
os.utime(os.path.join(folder, "movd0040-gggg.jsonl"), (NOW - 30, NOW - 30))
# The newer one names the old one as where it came from, so the busy and silent movd0010 and
# this entry do not both want it.
transcript("movd0041-gggg", 6000, 45, "New after bookkeeping", came_from="movd0040-gggg")
EOF
mkdir -p "$T/sessions-moved"
# moved_entry <file> <session> <kind> <status> <seconds since its last update> [<data after the JSON>]
moved_entry() {
  printf '{"pid": %s, "sessionId": "%s", "cwd": "%s", "name": "registry name of %s", "kind": "%s", "status": "%s", "updatedAt": %s, "statusUpdatedAt": %s, "startedAt": %s}%s\n' \
    "$$" "$2" "$T/beta" "$2" "$3" "$4" "$(( (NOW - $5) * 1000 ))" "$(( (NOW - $5) * 1000 ))" "$(( (NOW - 20000) * 1000 ))" "${6:-}" \
    > "$T/sessions-moved/$1.json"
}
moved_entry a movd0001-aaaa interactive idle 600
moved_entry b movd0010-bbbb bg busy 7200 ' trailing junk {"x": 1}'
moved_entry c movd0013-cccc interactive busy 20
moved_entry d movd0020-dddd interactive idle 600
moved_entry e movd0021-dddd bg busy 50
moved_entry f movd0030-ffff interactive idle 600
moved_entry g movd0040-gggg bg busy 7100
printf 'movd0010\tNightly backtest\n' > "$T/moved-names.tsv"
run TEAM_REPORT_NOW="$NOW" BOARD_SESSIONS_DIR="$T/sessions-moved" BOARD_TRANSCRIPTS_DIR="$T/tr-moved" \
  REPORT_NAMES_FILE="$T/moved-names.tsv" sh "$R" --config "$T/board.conf" --no-gh
has "continued-in records are followed to the end of the chain" "$(block "Chain end")" "was movd0001"
hasnt "the registry's old name is not the label" "$OUT" "registry name of movd0001"
hasnt "nor is the middle of the chain a session" "$OUT" "Chain middle"
has "busy and silent: the newest unclaimed transcript of its folder and cwd, named by the old id" \
  "$(block "Nightly backtest")" "was movd0010"
hasnt "so it is not stale" "$(block "Nightly backtest")" "STALE"
hasnt "not one with another cwd" "$OUT" "Elsewhere"
hasnt "nor one begun before the old one stopped" "$OUT" "Began too early"
is "a transcript a live entry claims stays its own" "$(printf '%s\n' "$OUT" | grep -c "^[A-Z][A-Z -]*   beta · registry name of movd0013")" 1
is "two entries that come to one session are one row" "$(printf '%s\n' "$OUT" | grep -c "^[A-Z][A-Z -]*   beta · registry name of movd0021")" 1
has "the background entry is kept" "$(block "registry name of movd0021")" "state     bg, busy 50s"
has "with the id it had and the other pid" "$(block "registry name of movd0021")" "was movd0020, also pid $$"
has "nothing to resolve to: as before" "$(block "registry name of movd0030")" "state     interactive, idle 10m"
hasnt "and no was" "$(block "registry name of movd0030")" "was movd"
has "a line with no time is no activity" "$(block "New after bookkeeping")" "was movd0040"
has "seven entries, six sessions" "$(printf '%s\n' "$OUT" | head -1)" "6 session(s)"
run STATUS_BOARD_NOW="$NOW" BOARD_SESSIONS_DIR="$T/sessions-moved" BOARD_TRANSCRIPTS_DIR="$T/tr-moved" \
  REPORT_NAMES_FILE="$T/moved-names.tsv" sh "$SCRIPT_DIR/../dev/lib/status-board.sh" --config "$T/board.conf" --no-gh
has "the board resolves them the same way" "$OUT" "was movd0010"

# A process that went on in new sessions (two clears) while its registry entry kept the first
# id: each new transcript names the one before it in a derived-from record. The last one's
# newest line with a time is 17 h old (the process then only appended lines with none), so
# only that record finds it. Two silent entries one orphan could belong to get none of it, and
# a newer subagent transcript is no session to move to.
python3 - "$T" "$NOW" <<'EOF'
import json, os, sys, time
T, NOW = sys.argv[1], int(sys.argv[2])
stamp = lambda ago: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(NOW - ago))


def transcript(session, folder, cwd, calls, written, came_from=None, title=None, agent=None, then=None):
    lines = [{"type": "derived-from", "sessionId": session, "v": 1,
              "sessions": [{"id": came_from, "type": "made-up", "via": "clear"},
                           {"id": session, "type": "made-up", "via": "compact"}]}] if came_from else []
    if title:
        lines.append({"type": "ai-title", "aiTitle": title, "sessionId": session})
    for i, ago in enumerate(calls):
        lines.append({"type": "user", "timestamp": stamp(ago + 60), "cwd": cwd, "sessionId": session,
                      "uuid": "u-%s-%d" % (session, i), "origin": {"kind": "human"}, "turnOrigin": "human",
                      "message": {"role": "user", "content": "A made-up prompt."}})
        lines.append({"type": "assistant", "timestamp": stamp(ago), "cwd": cwd, "sessionId": session,
                      "uuid": "a-%s-%d" % (session, i),
                      "message": {"id": "m-%s-%d" % (session, i), "role": "assistant", "stop_reason": "end_turn",
                                  "content": [{"type": "text", "text": "Made up."}],
                                  "usage": {"input_tokens": 1000, "output_tokens": 10}}})
    if then:
        lines.append({"type": "continued-in", "timestamp": stamp(calls[-1]), "sessionId": session,
                      "continuedInSessionId": then})
    lines.append({"type": "made-up-bookkeeping", "sessionId": session})     # no time
    base = os.path.join(T, "tr-succ", folder)
    path = os.path.join(base, session, "subagents", "agent-%s.jsonl" % agent) if agent else os.path.join(base, session + ".jsonl")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write("".join(json.dumps(line) + "\n" for line in lines))
    os.utime(path, (NOW - written, NOW - written))


beta, side = T + "/beta", T + "/alpha-side"
transcript("succ0001-ssss", "-p-beta", beta, [360000], 360000, title="First of three")
transcript("succ0002-ssss", "-p-beta", beta, [72000], 72000, came_from="succ0001-ssss")
transcript("succ0003-ssss", "-p-beta", beta, [61200], 2400, came_from="succ0002-ssss", title="Third of three")
transcript("twin0001-tttt", "-p-twins", T + "/twins", [7000], 7000)
transcript("twin0002-tttt", "-p-twins", T + "/twins", [7000], 7000)
transcript("twin0009-tttt", "-p-twins", T + "/twins", [5000, 60], 60, title="Whose is it")
transcript("subw0001-wwww", "-p-alpha-side", side, [7000], 7000)
transcript("subw0009-wwww", "-p-alpha-side", side, [60], 60, agent="x1")
# a continued-in record, then a derived-from one; and a successor with a live entry of its own
transcript("cont0001-cccc", "-p-cont", T + "/cont", [9000], 9000, then="cont0002-cccc")
transcript("cont0002-cccc", "-p-cont", T + "/cont", [8000], 8000)
transcript("cont0003-cccc", "-p-cont", T + "/cont", [7000, 100], 100, came_from="cont0002-cccc", title="After both")
transcript("live0001-llll", "-p-live", T + "/live", [9000], 9000)
transcript("live0002-llll", "-p-live", T + "/live", [100], 100, came_from="live0001-llll", title="Its own entry")
EOF
mkdir -p "$T/sessions-succ"
# succ_entry <file> <session> <cwd> <seconds since its last update>
succ_entry() {
  printf '{"pid": %s, "sessionId": "%s", "cwd": "%s", "kind": "interactive", "status": "busy", "updatedAt": %s, "statusUpdatedAt": %s}\n' \
    "$$" "$2" "$3" "$(( (NOW - $4) * 1000 ))" "$(( (NOW - $4) * 1000 ))" > "$T/sessions-succ/$1.json"
}
succ_entry a succ0001-ssss "$T/beta" 360000
succ_entry b twin0001-tttt "$T/twins" 7000
succ_entry c twin0002-tttt "$T/twins" 7000
succ_entry d subw0001-wwww "$T/alpha-side" 7000
succ_entry e cont0001-cccc "$T/cont" 9000
succ_entry f live0001-llll "$T/live" 9000
succ_entry g live0002-llll "$T/live" 60
run TEAM_REPORT_NOW="$NOW" BOARD_SESSIONS_DIR="$T/sessions-succ" BOARD_TRANSCRIPTS_DIR="$T/tr-succ" sh "$R" --config "$T/board.conf" --no-gh
B=$(block "Third of three")
has "derived-from records are followed to the newest successor" "$B" "was succ0001"
hasnt "so it is not stale" "$B" "STALE"
has "its last write is the successor's" "$B" "last write 40m ago"
has "the calls of the sessions it went through in the window count too" "$B" "cost      2 calls,"
hasnt "and the middle one is no session of its own" "$OUT" "succ0002"
is "two entries one orphan could belong to: both stay" "$(printf '%s\n' "$OUT" | grep -c '^STALE   twins · twin000[12]')" 2
has "and a note says so" "$OUT" "note      transcript twin0009 may hold 2 live sessions (twin0001, twin0002); given to none"
hasnt "the orphan is no session" "$OUT" "Whose is it"
has "a newer subagent transcript is not where a session went on" "$OUT" "STALE   alpha · subw0001"
hasnt "and it names no was" "$(block "subw0001")" "was "
run STATUS_BOARD_NOW="$NOW" BOARD_SESSIONS_DIR="$T/sessions-succ" BOARD_TRANSCRIPTS_DIR="$T/tr-succ" \
  sh "$SCRIPT_DIR/../dev/lib/status-board.sh" --config "$T/board.conf" --no-gh
has "the board follows derived-from records too" "$OUT" "was succ0001"
run TEAM_REPORT_NOW="$NOW" BOARD_SESSIONS_DIR="$T/sessions-succ" BOARD_TRANSCRIPTS_DIR="$T/tr-succ" sh "$R" --config "$T/board.conf" --no-gh
has "a continued-in record, then a derived-from one" "$(block "After both")" "was cont0001"
is "an entry that comes to a session with a live entry of its own is one row" "$(printf '%s\n' "$OUT" | grep -c '^[A-Z][A-Z -]*   live · Its own entry')" 1
has "and that entry's state is kept, with the other pid" "$(block "Its own entry")" "state     interactive, busy 1m"

# ---- milestones: what each project counts ----
echo "team-report: milestones"
TAB=$(printf '\t')
# A worktree key, a branch key and a project row for alpha's sessions.
cat > "$T/bin/count-alpha.sh" <<EOF
printf 'feature/login\tcaught\t2\ta1,a2\n'
printf '%s\tcheckpoints passed\t1\n' "$T/alpha-side"
printf '*\tcaught\t5\n'
EOF
run TEAM_REPORT_NOW="$NOW" BOARD_PROJECTS="$T/alpha" REPORT_MILESTONES="alpha${TAB}sh $T/bin/count-alpha.sh" \
  sh "$R" --config "$T/board.conf" --no-gh
is "a counter: exit 0" "$RC" 0
has "a branch key: the sessions on that branch, with its items" "$(block "login form")" "milestones: 2 caught (a1, a2)"
has "a worktree key: the session in that worktree" "$(block "bench runner")" "milestones: 1 checkpoints passed"
has "a * row: the project's, in the header" "$OUT" "  Project milestones: alpha: 5 caught"
has "the table's last column" "$OUT" "alpha · login form     WAITING ON YOU    123k       3     40k    0+1?       0        1  2 caught"
show run TEAM_REPORT_NOW="$NOW" BOARD_PROJECTS="$T/alpha" REPORT_MILESTONES="alpha${TAB}sh $T/bin/count-alpha.sh" \
  sh "$R" --config "$T/board.conf" --no-gh
is "the card's Milestones field" "$(emb 'fields(E[1])["Milestones"]')" "**2** caught"
has "the summary's project line" "$(emb 'E[0]["description"]')" "Project milestones: alpha: **5** caught"
run TEAM_REPORT_NOW="$NOW" BOARD_PROJECTS="$T/alpha" REPORT_MILESTONES="alpha${TAB}exit 3" sh "$R" --config "$T/board.conf" --no-gh
is "a failing counter is no failed report" "$RC" 0
has "it is named once in the header" "$OUT" "  milestones: unavailable (alpha: exit 3)"
is "once" "$(printf '%s\n' "$OUT" | grep -c 'unavailable (alpha')" 1
has "and the sessions say so" "$(block "login form")" "milestones: unavailable"
run TEAM_REPORT_NOW="$NOW" BOARD_PROJECTS="$T/alpha" REPORT_MILESTONES="alpha${TAB}sleep 5" REPORT_MILESTONES_TIMEOUT=1 \
  sh "$R" --config "$T/board.conf" --no-gh
has "a slow counter is cut off" "$OUT" "milestones: unavailable (alpha: no answer in 1s)"
run TEAM_REPORT_NOW="$NOW" BOARD_PROJECTS="$T/alpha" sh "$R" --config "$T/board.conf" --no-gh
has "a configured project with sessions and no counter: NOT SUPPLIED" "$OUT" "  milestones: NOT SUPPLIED (alpha)"
has "in its sessions' rows" "$(printf '%s\n' "$OUT" | grep '^alpha · login form ')" "NOT SUPPLIED"
show run TEAM_REPORT_NOW="$NOW" BOARD_PROJECTS="$T/alpha" sh "$R" --config "$T/board.conf" --no-gh
is "and on their cards" "$(emb 'fields(E[1])["Milestones"]')" "**NOT SUPPLIED**"

# A session that names its milestone, one that spent tokens on nothing, and the counter of beta.
python3 - "$T" "$NOW" <<'EOF'
import json, os, sys, time
T, NOW = sys.argv[1], int(sys.argv[2])
folder = os.path.join(T, "tr-ms", "-p-beta")
os.makedirs(folder, exist_ok=True)
stamp = lambda ago: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(NOW - ago))


def transcript(session, prompt, tokens):
    lines = [{"type": "user", "timestamp": stamp(600), "cwd": T + "/beta", "message": {"role": "user", "content": prompt},
              "origin": {"kind": "human"}, "turnOrigin": "human"}] if prompt else []
    lines.append({"type": "assistant", "timestamp": stamp(500), "cwd": T + "/beta",
                  "message": {"id": "m" + session, "role": "assistant", "stop_reason": "end_turn",
                              "content": [{"type": "text", "text": "Made up."}],
                              "usage": {"input_tokens": tokens, "output_tokens": 10}}})
    with open(os.path.join(folder, session + ".jsonl"), "w") as f:
        f.write("".join(json.dumps(line) + "\n" for line in lines))
    os.utime(os.path.join(folder, session + ".jsonl"), (NOW - 500, NOW - 500))


transcript("msaa0001-aaaa", "Goal: catch the made-up five\nMilestone: caught", 1000)
transcript("msbb0002-bbbb", None, 900000)
# the ledger a made-up program wrote: epoch, key, label, item
with open(os.path.join(T, "beta", "ledger.tsv"), "w") as f:
    for ago, key, label, item in ((3600, "msaa0001", "badges", "b1"), (60000, "msaa0001", "badges", "b2"),
                                  (200000, "*", "caught", "c1"), (300000, "*", "caught", "c2"), (100, "*", "caught", "c3")):
        f.write("%d\t%s\t%s\t%s\n" % (NOW - ago, key, label, item))
EOF
mkdir -p "$T/sessions-ms"
for s in msaa0001-aaaa msbb0002-bbbb; do
  printf '{"pid": %s, "sessionId": "%s", "cwd": "%s", "kind": "interactive", "status": "idle", "statusUpdatedAt": %s}\n' \
    "$$" "$s" "$T/beta" "$(( (NOW - 500) * 1000 ))" > "$T/sessions-ms/$s.json"
done
# good: counts the ledger's lines in the window, by key and label, with their items
cat > "$T/bin/count-good.sh" <<'EOF'
awk -F '\t' -v s="$REPORT_SINCE_EPOCH" -v u="$REPORT_UNTIL_EPOCH" '$1 >= s && $1 < u {
  k = $2 "\t" $3; n[k]++; d[k] = d[k] (d[k] == "" ? "" : ",") $4 }
  END { for (k in n) print k "\t" n[k] "\t" d[k] }' "$REPORT_PROJECT_DIR/ledger.tsv"
EOF
printf 'wc -l < "$REPORT_PROJECT_DIR/ledger.tsv" | tr -d " " | sed "s/^/*\tcaught\t/"\n' > "$T/bin/count-total.sh"
printf 'printf "*\\tcaught\\t%%s\\n" "$(od -An -N4 -tu4 /dev/urandom | tr -d " ")"\n' > "$T/bin/count-random.sh"
printf 'printf "*\\tcaught\\tmany\\n"\n' > "$T/bin/count-words.sh"
printf 'printf "*\\tcaught\\t2\\tc1\\n"\n' > "$T/bin/count-items.sh"
ms() { run TEAM_REPORT_NOW="$NOW" BOARD_PROJECTS="$T/beta" BOARD_SESSIONS_DIR="$T/sessions-ms" BOARD_TRANSCRIPTS_DIR="$T/tr-ms" \
  REPORT_NO_OUTPUT_TOKENS=500000 "$@"; }
ms REPORT_MILESTONES="beta${TAB}sh $T/bin/count-good.sh" sh "$R" --config "$T/board.conf" --no-gh
B=$(block "msaa0001")
has "its own Milestone: label first, though it did not move" "$B" "milestones: 0 caught · 2 badges (b1, b2)"
has "and the verdict note says so" "$B" "why       2 milestones; its milestone “caught” did not move"
has "a milestone and no commit or PR: on track" "$B" "ON TRACK   beta · msaa0001"
has "tokens, no PR, commit or milestone, no message from the human: NO OUTPUT" "$OUT" "NO OUTPUT   beta · msbb0002"
has "with its reason" "$(block "msbb0002")" "why       900k tokens in the window and no PR, commit or milestone, and no message from you"
has "the project's count over the window" "$OUT" "Project milestones: beta: 1 caught"
show ms REPORT_MILESTONES="beta${TAB}sh $T/bin/count-good.sh" sh "$R" --config "$T/board.conf" --no-gh
is "no output is amber" "$(emb '[e["color"] for e in E[1:] if e["title"].endswith("msbb0002")]')" "[$AMBER]"
ms REPORT_MILESTONES="beta${TAB}sh $T/bin/count-good.sh" REPORT_NO_OUTPUT_TOKENS=1000000 sh "$R" --config "$T/board.conf" --no-gh
hasnt "under REPORT_NO_OUTPUT_TOKENS it is not" "$OUT" "NO OUTPUT"
has "but it has no evidence, and says so" "$(block "msbb0002")" "why       1 call, but no commit, PR opened or merged, or milestone in the window"
ms REPORT_NO_OUTPUT_TOKENS=1000000 sh "$R" --config "$T/board.conf" --no-gh
has "no evidence names milestones the project does not supply" "$(block "msbb0002")" "in the window; milestones NOT SUPPLIED"
show ms REPORT_NO_OUTPUT_TOKENS=1000000 REPORT_MILESTONES="beta${TAB}sh $T/bin/count-good.sh" sh "$R" --config "$T/board.conf" --no-gh
is "no evidence is amber" "$(emb '[e["color"] for e in E[1:] if e["title"].endswith("msbb0002")]')" "[$AMBER]"
is "and so is the summary, with no other session to flag" "$(emb 'E[0]["color"]')" "$AMBER"
has "the summary counts it apart" "$(emb 'E[0]["description"]')" "**1** on track · **1** no evidence"

echo "team-report: milestones --check"
ms REPORT_MILESTONES="beta${TAB}sh $T/bin/count-good.sh" sh "$R" milestones --check --config "$T/board.conf"
is "a counter that keeps every rule: exit 0" "$RC" 0
for rule in runs parses repeatable additive detail "empty window"; do
  has "it passes: $rule" "$OUT" "  PASS  $rule"
done
has "and a week by day for a human's eye" "$OUT" "last 7 days (local)"
has "a label per line, a day per column" "$(printf '%s\n' "$OUT" | grep '^    caught ')" "1"
ms REPORT_MILESTONES="beta${TAB}sh $T/bin/count-total.sh" sh "$R" milestones --check beta --config "$T/board.conf"
is "a total that ignores the window: exit 1" "$RC" 1
has "it is not additive" "$OUT" "  FAIL  additive      * caught: 5 over the window, 5 + 5 over its halves"
has "and counts in an empty window" "$OUT" "  FAIL  empty window"
ms REPORT_MILESTONES="beta${TAB}sh $T/bin/count-random.sh" sh "$R" milestones --check --config "$T/board.conf"
has "two runs that differ" "$OUT" "  FAIL  repeatable"
ms REPORT_MILESTONES="beta${TAB}sh $T/bin/count-words.sh" sh "$R" milestones --check --config "$T/board.conf"
has "a count that is no number" "$OUT" "  FAIL  parses        line 1: * caught many"
ms REPORT_MILESTONES="beta${TAB}sh $T/bin/count-items.sh" sh "$R" milestones --check --config "$T/board.conf"
has "items that are not as many as the count" "$OUT" "  FAIL  detail        * caught: count 2, 1 items"
ms REPORT_MILESTONES="beta${TAB}exit 3" sh "$R" milestones --check --config "$T/board.conf"
is "a counter that fails: exit 1" "$RC" 1
has "it fails to run" "$OUT" "  FAIL  runs          exit 3"
ms REPORT_MILESTONES="beta${TAB}sh $T/bin/count-good.sh" sh "$R" milestones --check gamma --config "$T/board.conf"
is "a project with no counter: usage error" "$RC" 4
ms sh "$R" milestones --config "$T/board.conf"
is "milestones without --check: usage error" "$RC" 4
echo "team-report: the project's own contract file"
mkdir -p "$T/beta/dev"
printf '%s\n' '# what beta owes' "MILESTONES_CMD=sh $T/bin/count-good.sh" \
  'LANE=catching | catch/* | Catch the made-up five | caught | bench-a' \
  'LANE=gyms | gym/* | Win the badges | medals |' > "$T/beta/dev/harness-contract.conf"
ms sh "$R" --config "$T/board.conf" --no-gh
B=$(block "msaa0001")
has "with no REPORT_MILESTONES line, the contract's command counts" "$B" "milestones: 0 caught · 2 badges (b1, b2)"
ms sh "$R" milestones --check --config "$T/board.conf"
is "a contract that parses: exit 0" "$RC" 0
has "the counter is checked as before" "$OUT" "  PASS  additive"
has "the contract's lines parse" "$OUT" "  PASS  parses        2 lanes"
has "a lane whose label the counter printed" "$OUT" "  lane  catching      Catch the made-up five: caught"
has "a lane whose label it never printed is a warning, not a failure" "$OUT" "  WARN  gyms          Win the badges: medals (the counter printed no such label"
ms REPORT_MILESTONES="beta${TAB}sh $T/bin/count-total.sh" sh "$R" milestones --check --config "$T/board.conf"
has "a REPORT_MILESTONES line wins over the contract's command" "$OUT" "milestones of beta: sh $T/bin/count-total.sh"
printf '%s\n' "MILESTONES_CMD=sh $T/bin/count-good.sh" 'LANE=catching | catch/* | | caught | bench-a' \
  'LANE=catching | x | y | z | ' 'NOISE' > "$T/beta/dev/harness-contract.conf"
ms sh "$R" milestones --check --config "$T/board.conf"
is "a contract with a bad line: exit 1" "$RC" 1
has "the first bad line is named" "$OUT" "  FAIL  parses        line 2: LANE with no goal"
printf '%s\n' "MILESTONES_CMD=sh $T/bin/count-good.sh" 'LANE=a | x | y | caught | ' 'LANE=a | x | y | caught | ' > "$T/beta/dev/harness-contract.conf"
ms sh "$R" milestones --check --config "$T/board.conf"
has "two lanes of one name" "$OUT" "  FAIL  lane names    a is there twice"
rm -f "$T/beta/dev/harness-contract.conf"

echo "team-report: lane: keys"
# alpha's contract declares three lanes: two share a branch pattern, one is matched by its
# worktree's folder name. The counter prints a row for each and one for a lane it lacks.
printf '%s\n' 'LANE=login | feature/* | Ship the made-up login | caught |' 'LANE=forms | feature/* | The made-up forms | forms |' \
  'LANE=sides | alpha-s* | The made-up side work | passed |' > "$T/alpha/dev/harness-contract.conf"
printf '%s\n' "printf 'lane:login\\tcaught\\t2\\ta1,a2\\n'" "printf 'lane:forms\\tforms\\t1\\n'" \
  "printf 'lane:sides\\tpassed\\t1\\n'" "printf 'lane:ghost\\tcaught\\t1\\n'" > "$T/bin/count-lanes.sh"
lk() { run TEAM_REPORT_NOW="$NOW" BOARD_PROJECTS="$T/alpha" "$@"; }
lk REPORT_MILESTONES="alpha${TAB}sh $T/bin/count-lanes.sh" sh "$R" --config "$T/board.conf" --no-gh
is "lane keys: exit 0" "$RC" 0
has "a session on a branch two lanes match shows both" "$(block "login form")" "milestones: 2 caught (a1, a2) · 1 forms"
has "so does every session on such a branch" "$(block "report writer")" "milestones: 2 caught (a1, a2) · 1 forms"
has "a lane matched by the worktree's folder name" "$(block "bench runner")" "milestones: 1 passed"
hasnt "and not the lanes of another branch" "$(block "bench runner")" "caught"
has "each lane's count in the header" "$OUT" "  Lane milestones: alpha login: 2 caught; alpha forms: 1 forms; alpha sides: 1 passed"
has "a key that names no lane is a note" "$OUT" "note      milestones of alpha: lane:ghost names no LANE line of its dev/harness-contract.conf"
hasnt "and is shown on no session" "$(block "login form")" "3 caught"
lk REPORT_MILESTONES="alpha${TAB}sh $T/bin/count-lanes.sh" sh "$R" milestones --check alpha --config "$T/board.conf"
has "--check: a lane: key that names no lane fails" "$OUT" "  FAIL  lane keys     lane:ghost names no LANE line"
sed '$d' "$T/bin/count-lanes.sh" > "$T/bin/count-lanes-ok.sh"
lk REPORT_MILESTONES="alpha${TAB}sh $T/bin/count-lanes-ok.sh" sh "$R" milestones --check alpha --config "$T/board.conf"
has "--check: lane: keys of declared lanes pass" "$OUT" "  PASS  lane keys     3 lane: keys, each a declared lane"
has "and the lanes' labels are seen" "$OUT" "  lane  forms         The made-up forms: forms"
rm -f "$T/alpha/dev/harness-contract.conf"

echo "team-report: a contract on the default branch alone"
# The contract is committed on the remote's default branch (origin/trunk here), and this
# checkout is on a branch from before it: the file is not on disk, and its command's files
# would not be either.
printf '%s\n' 'MILESTONES_CMD=sh dev/count.sh' 'LANE=login | feature/* | Ship the made-up login | caught |' > "$T/contract.conf"
BLOB=$(git -C "$T/alpha" hash-object -w "$T/contract.conf")
GIT_INDEX_FILE="$T/index" git -C "$T/alpha" read-tree origin/main
GIT_INDEX_FILE="$T/index" git -C "$T/alpha" update-index --add --cacheinfo "100644,$BLOB,dev/harness-contract.conf"
TREE=$(GIT_INDEX_FILE="$T/index" git -C "$T/alpha" write-tree)
TRUNK=$(GIT_AUTHOR_DATE="$(iso 800000)" GIT_COMMITTER_DATE="$(iso 800000)" $G -C "$T/alpha" commit-tree "$TREE" -p origin/main -m contract)
git -C "$T/alpha" update-ref refs/remotes/origin/trunk "$TRUNK"
git -C "$T/alpha" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/trunk
lk sh "$R" --config "$T/board.conf" --no-gh
is "a contract on the default branch: exit 0" "$RC" 0
has "the header says where it is" "$OUT" "  milestones: contract is on origin/trunk but not in this checkout (alpha)"
hasnt "not that the project supplies none" "$OUT" "NOT SUPPLIED"
has "its sessions say so" "$(block "login form")" "milestones: not in checkout"
hasnt "and its command is not run" "$OUT" "unavailable"
lk REPORT_MILESTONES="alpha${TAB}sh $T/bin/count-lanes-ok.sh" sh "$R" --config "$T/board.conf" --no-gh
has "a REPORT_MILESTONES line still wins, with the lanes of the default branch's contract" "$(block "login form")" "milestones: 2 caught (a1, a2)"
has "a key of a lane only the checkout lacks is a note" "$OUT" "lane:forms names no LANE line"
lk sh "$R" milestones --check alpha --config "$T/board.conf"
is "--check with no command to run: exit 1" "$RC" 1
has "it says why" "$OUT" "milestones of alpha: FAIL, its contract is on origin/trunk but not in this checkout"
lk REPORT_MILESTONES="alpha${TAB}sh $T/bin/count-lanes-ok.sh" sh "$R" milestones --check alpha --config "$T/board.conf"
has "--check reads the default branch's contract" "$OUT" "contract of alpha: dev/harness-contract.conf (contract is on origin/trunk but not in this checkout)"
has "its lines are checked" "$OUT" "  PASS  parses        1 lane"
git -C "$T/alpha" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
git -C "$T/alpha" update-ref -d refs/remotes/origin/trunk

echo "team-report: idle, not stale"
# The team of the first report, where the idle session waits for a person instead: with no call
# in the window it is idle; the busy one with nothing written for over REPORT_STALE_MIN is
# still stale.
rm -rf "$T/sessions-idle"
cp -R "$T/sessions" "$T/sessions-idle"
sed -i.bak 's/"status": "idle"/"status": "waiting"/' "$T/sessions-idle/s9.json"
rm -f "$T/sessions-idle/"*.bak
run TEAM_REPORT_NOW="$NOW" BOARD_SESSIONS_DIR="$T/sessions-idle" sh "$R" --config "$T/board.conf" --no-gh
has "waiting for a person with no call in the window: idle" "$(block "docs tidy")" "IDLE   beta · docs tidy"
has "with how long it has waited" "$(block "docs tidy")" "why       waiting for 3d00h, no call in the window"
has "busy and silent: still stale" "$OUT" "STALE   beta · long job"
has "the counts" "$OUT" "1 on track, 3 no evidence, 1 idle"

echo "team-report: another CLI (BOARD_CLIS=\"claude codex\")"
# Three made-up Codex sessions: one in alpha whose turn ended asking the human, one in beta (no
# git, no ledger) busy with no token count at all, one in alpha last written two hours ago
# (ended: shown with --all only).
python3 - "$T/codex" "$NOW" "$T/alpha" <<'EOF'
import json, os, sys, time
home, now, cwd = sys.argv[1], int(sys.argv[2]), sys.argv[3]
iso = lambda ago: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now - ago))
usage = lambda total: {"input_tokens": total - 1000, "cached_input_tokens": total // 2, "output_tokens": 1000,
                       "total_tokens": total}
def count(ago, total, five):
    return {"timestamp": iso(ago), "type": "event_msg",
            "payload": {"type": "token_count", "info": {"total_token_usage": usage(total), "last_token_usage": usage(40000),
                                                        "model_context_window": 258400},
                        "rate_limits": {"limit_id": "codex", "primary": {"used_percent": five, "window_minutes": 300,
                                                                          "resets_at": now + 9000},
                                        "secondary": None}}}
def session(ident, written, lines, where=cwd):
    folder = os.path.join(home, "sessions", "2026", "01", "12")
    os.makedirs(folder, exist_ok=True)
    path = os.path.join(folder, "rollout-2026-01-12T10-00-00-%s.jsonl" % ident)
    meta = {"timestamp": iso(3000), "type": "session_meta",
            "payload": {"id": ident, "cwd": where, "timestamp": iso(3000), "git": {"branch": "feature/login"}}}
    with open(path, "w") as f:
        f.write("".join(json.dumps(line) + "\n" for line in [meta] + lines))
    os.utime(path, (now - written, now - written))
started = lambda ago: {"timestamp": iso(ago), "type": "event_msg",
                       "payload": {"type": "task_started", "turn_attribution": {"turn_trigger": "user"}}}
session("cxwait01", 60, [started(2000), count(1900, 100000, 30.0), count(1000, 160000, 32.0),
                         {"timestamp": iso(60), "type": "event_msg",
                          "payload": {"type": "task_complete", "last_agent_message": "Made up.\nNeeds you: pick a name."}}])
session("cxnotok1", 30, [started(100)], os.path.join(os.path.dirname(cwd), "beta"))
session("cxended1", 7200, [started(7300), count(7250, 5000, 1.0)])
with open(os.path.join(home, "session_index.jsonl"), "w") as f:
    f.write(json.dumps({"id": "cxwait01", "thread_name": "Made-up codex title"}) + "\n")
EOF
quota_log "$T/state/agent-harness/quota-log.tsv" "0 - - 21 574560"
# cx [option...]: the report on the made-up Codex folder, with BOARD_CLIS="$CLIS"
cx() { run TEAM_REPORT_NOW="$NOW" GH="$T/bin/gh" TEAM_REPORT_NOTIFY="$T/bin/notify" BOARD_CODEX_DIR="$T/codex" \
  BOARD_CLIS="$CLIS" sh "$R" --config "$T/board.conf" "$@"; }
CLIS="" cx
hasnt "without BOARD_CLIS no Codex session or plan is read" "$OUT" "codex"
CLIS="claude codex" cx
is "a quota line per plan, each named" "$(printf '%s\n' "$OUT" | grep '^QUOTA' | cut -c1-31)" "QUOTA claude week 21% used, 5% 
QUOTA codex 5h 32% used, 50% el"
COST=$(printf '%s\n' "$OUT" | grep -m1 -A2 '^  cost ' | sed 's/^  *//' | tr '\n' ' ' | tr -s ' ')
has "the cost is per CLI and says what it lacks" "$COST" \
  "cost claude: 64 calls, 7.1M tokens; codex: 2 calls, 160k tokens, 1 of 2 sessions with no token data"
has "and is never added up" "$COST" "(each CLI's own count, never added together;"
has "the context line names each CLI's budget" "$OUT" "over their budget (claude 150k, codex 150k)"
has "a Codex session asking the human waits on you" "$(block 'codex · alpha · Made-up codex title')" \
  "WAITING ON YOU   codex · alpha · Made-up codex title"
has "for as long as its turn has been over" "$(block 'Made-up codex title')" "why       for 1m; its last message asks"
has "its state names the CLI" "$(block 'Made-up codex title')" "state     codex, idle 1m"
has "PRs it does not read are ?, not 0" "$(block 'Made-up codex title')" "PRs ? (codex's links are not read)"
has "its tokens in the window" "$(block 'Made-up codex title')" "cost      2 calls, 160k tokens; context 39k now of 258k"
has "and its turns" "$(block 'Made-up codex title')" "calls that write ?; turns 1; messages from you 1"
has "the PRs it links are not read" "$(block 'Made-up codex title')" "PRs       ? (not read from codex)"
has "a session with no token data gets no verdict that needs tokens" "$(block 'cxnotok1')" \
  "NO EVIDENCE   codex · beta · cxnotok1"
has "it says why" "$(block 'cxnotok1')" "written 1m ago (codex recorded no tokens for it), but no commit, PR opened or merged, or milestone in the window; PRs not read from codex"
has "and prints ? for what it lacks" "$(block 'cxnotok1')" "cost      no token data; context ? now"
has "the table has ? for its tokens and calls" "$(printf '%s\n' "$OUT" | grep '^codex · beta · cxnotok1')" "NO EVIDENCE          ?       ?       ?       ?       ?        ?"
hasnt "an ended Codex session needs --all" "$OUT" "cxended1"
CLIS="claude codex" cx --all
has "with --all it is listed as ended" "$(block 'cxended1')" "state     codex, ended 2h00m ago"
CLIS="claude codex" cx --format digest
has "the digest's tokens are per CLI" "$OUT" "claude 7.1M tokens, codex 160k+? tokens;"
CLIS="claude codex" cx --format markdown
has "markdown: the cost per CLI" "$OUT" "- Cost: claude: "
has "markdown: ? in the table" "$OUT" "| codex · beta · cxnotok1 | **NO EVIDENCE** | \`?\` | \`?\` | \`?\` | \`?\` | \`?\` | \`?\` |"
CLIS="claude codex" cx --format digest --show-json
has "Discord: tokens per CLI in the summary" "$OUT" "codex **160k**+?"
CLIS="codex" cx
is "BOARD_CLIS without claude: only Codex's sessions" "$(printf '%s\n' "$OUT" | sed -n 1p | sed 's/.*last 24h   //')" "2 session(s)"
CLIS="claude antigravity" cx
has "a CLI with no adapter is a note" "$OUT" "no adapter for antigravity"

echo "team-report: lanes (BOARD_PROJECTS)"
# alpha gets a GitHub remote and two more worktrees: one with a commit in the window that no
# session works in, one with nothing. Its PRs by head branch: the branches in name order are
# b0 feature/login, b1 lane/empty, b2 lane/nobody, b3 side. #16 is from a fork's branch of
# the same name, #3 was merged before the window.
git -C "$T/alpha" remote add origin https://github.com/example-org/alpha.git
git -C "$T/alpha" worktree add -q "$T/alpha-nobody" -b lane/nobody origin/main
GIT_AUTHOR_DATE="$(iso 1200)" GIT_COMMITTER_DATE="$(iso 1200)" $G -C "$T/alpha-nobody" commit -q --allow-empty -m "made up, no session"
git -C "$T/alpha" worktree add -q "$T/alpha-empty" -b lane/empty origin/main
cat > "$FAKE/lanes-example-org_alpha.json" <<EOF
{"data": {"repository": {
  "b0": {"nodes": [{"number": 9, "createdAt": "$(iso 3500)", "mergedAt": null, "headRepositoryOwner": {"login": "example-org"}},
                   {"number": 7, "createdAt": "$(iso 108000)", "mergedAt": "$(iso 9000)", "headRepositoryOwner": {"login": "example-org"}}]},
  "b1": {"nodes": []},
  "b2": {"nodes": [{"number": 15, "createdAt": "$(iso 2000)", "mergedAt": "$(iso 600)", "headRepositoryOwner": {"login": "example-org"}},
                   {"number": 16, "createdAt": "$(iso 2000)", "mergedAt": null, "headRepositoryOwner": {"login": "a-fork"}},
                   {"number": 3, "createdAt": "$(iso 400000)", "mergedAt": "$(iso 300000)", "headRepositoryOwner": {"login": "example-org"}}]},
  "b3": {"nodes": []}}}}
EOF
# lanes [VAR=value ...] command...: run with BOARD_PROJECTS naming alpha
lanes() { run TEAM_REPORT_NOW="$NOW" GH="$T/bin/gh" TEAM_REPORT_NOTIFY="$T/bin/notify" BOARD_PROJECTS="$T/alpha" \
  BOARD_GH_CACHE_SEC=0 "$@"; }
# lanetable: the lane table of OUT, from its header to the next empty line
lanetable() { printf '%s\n' "$OUT" | awk '/^LANE / { on = 1 } on && /^$/ { exit } on'; }
rm -f "$FAKE/gh.calls" "$FAKE/gh.args"
lanes sh "$R" --config "$T/board.conf"
is "lanes: exit 0" "$RC" 0
is "nothing on stderr" "$ERR" ""
HEAD=$(printf '%s\n' "$OUT" | awk '/^  lanes / { on = 1; line = $0; next } on && /^            / { sub(/^ +/, " "); line = line $0; next } on { print line; exit }')
is "the header: what the lanes delivered together, each thing once" "$HEAD" \
  "  lanes     3 lanes with work: 2 commits, PRs 2 opened, 2 merged, 2 of 7 runs passed; lanes without a known session: 1"
is "the table's header" "$(lanetable | sed -n 1p)" "LANE          BRANCH         COMMITS  OPENED  MERGED     RUNS  SESSIONS"
is "the main worktree: its commit, PRs by its branch, runs by the ledger's cwd; sessions too many for the column" \
  "$(lanetable | sed -n 2p)" "alpha         feature/login        1       1       1      2/7  2 sessions:"
is "are named on the line below" "$(lanetable | sed -n 3p)" "    claude:login form, claude:report writer"
is "a lane no known session works in: its commit, a PR opened and merged; a fork's PR is not its own" \
  "$(lanetable | sed -n 4p)" "alpha-nobody  lane/nobody          1       1       1      0/0  -"
is "a linked worktree with a session" "$(lanetable | sed -n 5p)" "alpha-side    side                 1       0       0      0/0  claude:bench runner"
is "a lane with nothing in the window is not shown" "$(lanetable | grep -c '^alpha')" 3
if [ "$(row 'SESSION  ')" -lt "$(row 'LANE  ')" ] && [ "$(row 'LANE  ')" -lt "$(row 'WAITING ON YOU   alpha')" ]; then
  ok "the lane table comes after the session table, before the blocks"; else bad "lane table order" "$OUT"; fi
is "no line is wider than 100 columns" "$(printf '%s\n' "$OUT" | wider 100)" 0
has "the sessions keep their own rows" "$(printf '%s\n' "$OUT" | grep '^alpha · login form ')" "WAITING ON YOU"
is "one more gh call: the PRs of every lane's branch" "$(calls)" 2
has "asked by head branch" "$(cat "$FAKE/gh.args")" "b2: pullRequests(headRefName: \$b2"
has "with each branch a variable" "$(cat "$FAKE/gh.args")" "-f b2=lane/nobody"
lanes BOARD_GH_CACHE_SEC=600 sh "$R" --config "$T/board.conf"
lanes BOARD_GH_CACHE_SEC=600 sh "$R" --config "$T/board.conf"
is "the lanes' answer is cached like the PRs'" "$(calls)" 2
lanes sh "$R" --config "$T/board.conf" --no-gh
is "--no-gh: PRs are ?" "$(lanetable | sed -n 2p)" "alpha         feature/login        1       ?       ?      2/7  2 sessions:"
has "and a note says why" "$OUT" "note      lane PRs of alpha not checked: --no-gh"
has "the header too" "$OUT" "  lanes     3 lanes with work: 2 commits, PRs ?, 2 of 7 runs passed;"
lanes BOARD_PROJECTS="$T/alpha
$T/beta" sh "$R" --config "$T/board.conf" --no-gh
has "a listed folder that is no repository is a note" "$OUT" "note      lanes: beta is not a git repository"
lanes TEAM_REPORT_NOW=$((NOW + 172800)) sh "$R" --config "$T/board.conf" --no-gh
has "a window with no work" "$OUT" "  lanes     no lane with work in the window"
hasnt "has no table" "$OUT" "SESSIONS"
lanes BOARD_SESSIONS_DIR="$T/no-such" BOARD_TRANSCRIPTS_DIR="$T/no-such" sh "$R" --config "$T/board.conf" --no-gh
is "no session at all: the lanes are still shown" "$(lanetable | sed -n 2p)" "alpha         feature/login        1       ?       ?      2/7  -"
printf 'wait0001\ta made-up label long enough to push the sessions of its lane below the row\n' > "$T/long-names.tsv"
lanes REPORT_NAMES_FILE="$T/long-names.tsv" sh "$R" --config "$T/board.conf" --no-gh
is "sessions that do not fit are counted in the row" "$(lanetable | sed -n 2p)" "alpha         feature/login        1       ?       ?      2/7  2 sessions:"
is "and named on the line below" "$(lanetable | sed -n 3p)" \
  "    claude:a made-up label long enough to push the sessions of its lane, claude:report writer"
is "still within 100 columns" "$(printf '%s\n' "$OUT" | wider 100)" 0

echo "team-report: lanes in the other formats"
lanes sh "$R" --config "$T/board.conf" --format markdown
has "markdown: the header line" "$OUT" "- Lanes: 3 lanes with work: 2 commits, PRs 2 opened, 2 merged, 2 of 7 runs passed;"
has "markdown: the lane table" "$OUT" "| Project | Lane | Branch | Commits | PRs opened | PRs merged | Runs | Sessions |"
has "markdown: a row" "$OUT" "| alpha | alpha-nobody | \`lane/nobody\` | \`1\` | \`1\` | \`1\` | \`0/0\` | - |"
is "markdown: still a row per session" "$(printf '%s\n' "$OUT" | grep -c '^| .* | \*\*')" 11
lanes sh "$R" --config "$T/board.conf" --format digest
has "digest: the lanes' totals" "$OUT" "150k; lanes 3: 2 commits, 2 opened, 2 merged; quota"
show lanes sh "$R" --config "$T/board.conf"
is "Discord: the lanes card is last" "$(emb 'E[-1]["title"]')" "Lanes · 3 with work"
is "a line per lane" "$(emb 'E[-1]["description"].split("\n")[1]')" \
  "**alpha-nobody** \`lane/nobody\` · 1 commits · 1 opened · 1 merged · runs 0/0 · no known session"
is "the sessions keep their cards" "$(emb 'E[1]["title"]')" "alpha · login form"
is "within 10 embeds and 6,000 characters" "$(emb 'len(E) <= 10 and sum(chars(e) for e in E) <= 6000')" True
has "the summary has the totals" "$(emb 'E[0]["description"]')" "lanes: **3** lanes with work: 2 commits"
show lanes BOARD_SESSIONS_DIR="$T/sessions-many" BOARD_TRANSCRIPTS_DIR="$T/tr-many" sh "$R" --config "$T/board.conf"
is "40 sessions and the lanes: 10 embeds" "$(emb 'len(E)')" 10
is "within 6,000 characters" "$(emb 'sum(chars(e) for e in E) <= 6000')" True
is "the lanes card is kept, last" "$(emb 'E[-1]["title"]')" "Lanes · 3 with work"
is "and the sessions it pushed out are counted" "$(emb 'E[-2]["title"]')" "33 more"
run TEAM_REPORT_NOW="$NOW" BOARD_CODEX_DIR="$T/codex" BOARD_CLIS="claude codex" BOARD_PROJECTS="$T/alpha" \
  sh "$R" --config "$T/board.conf" --no-gh
is "a Codex session is attached to its lane by its folder" "$(lanetable | sed -n 2p)" \
  "alpha         feature/login        1       ?       ?      2/7  3 sessions:"
is "and named as cli:name, in the report's order" "$(lanetable | sed -n 3p)" "    codex:Made-up codex title, claude:login form, claude:report writer"
lanes REPORT_MILESTONES="alpha${TAB}sh $T/bin/count-alpha.sh" sh "$R" milestones --check --config "$T/board.conf"
has "milestones --check runs as before" "$OUT" "milestones of alpha: sh"
hasnt "and has nothing of lanes in it" "$OUT" "lane"

echo "team-report: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
