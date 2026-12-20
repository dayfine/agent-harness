#!/bin/sh
# harness: reusable
# team-report.sh -- the stand-up: for each agent session, its goal, what it has to show, what
# it cost, and a verdict.
#
# status-board.sh shows where things stand now; this is the manager's report over a window
# (.agents/rules/team-communication.md). It reads the agent CLI's own files, git and gh only:
# no session is asked anything and no agent tokens are spent.
#
# Usage:
#   team-report.sh [--hours N] [--format text|markdown|digest] [--send] [--show-json] [--all]
#                  [--no-gh] [--config FILE]
#   team-report.sh names [--hours N] [--config FILE]
#     --hours N   the window, back from now (default 24)
#     --format    text (default; 100 columns): the header, one table with a row per session
#                 (SESSION, VERDICT, TOKENS, CALLS, CTX, EVIDENCE; a "!" after CTX is a context
#                 over the budget; the verdict is coloured on a terminal unless NO_COLOR is
#                 set), then a block per session.
#                 markdown: the same table as a markdown table, then the blocks (for a file).
#                 digest: one line (date, sessions, tokens, each quota window's state). It is
#                 the plain text of the message that --send posts.
#                 The header of text and markdown has the board's QUOTA line for each plan
#                 window with a reading (status-board.sh says how to read it): how much is
#                 used, the pace, and when it runs out.
#     --send      also post the digest:
#                   notify.sh send --kind info --project team --key team-report-<date>-<am|pm> \
#                     --discord-json FILE -
#                 with the digest line on stdin, and print what notify.sh answered. FILE is
#                 the Discord message (below); every other sink gets the line.
#     --show-json with --format digest: print the Discord message as JSON and nothing else
#                 (the digest line goes to stderr). Nothing is sent without --send.
#     names       one line per session, tab-separated, for filling the names file:
#                   id-prefix  label  source (file|typed|title)  project  goal's first 60 characters
#     --all       also sessions that have ended but wrote within the window
#     --no-gh     no GitHub calls: a linked PR is listed without its state
#     --config    the board's config file (default
#                 ${XDG_CONFIG_HOME:-~/.config}/agent-harness/board.conf, or STATUS_BOARD_CONF)
#
# Sessions: every entry of the live registry whose process is alive. With no registry, a
# session whose transcript was written in the last BOARD_SESSION_WINDOW_MIN minutes.
#
# A session's label (dev/lib/agent-sessions.sh, "session names"): the label that
# REPORT_NAMES_FILE gives its id (lines "SESSION-ID-PREFIX<TAB>LABEL"), else the latest
# "Name: ..." line the human typed in it, else its title; with its project in front, and the
# first 4 characters of its id when two sessions would read the same.
#
# The Discord message: embeds, because Discord renders no table in a message. Within Discord's
# limits (10 embeds, 6,000 characters over all of them):
#   the summary     title "Team report · <weekday date> · last <N>h"; the QUOTA lines with the
#                   percentage and the state in bold, then the verdict counts; fields Sessions,
#                   Calls, Tokens, Waste (the tokens of wakes that changed nothing, or none).
#                   Red when a quota window is critical or a session is stale, spinning or
#                   idle-burn; amber when a window is fast or a session waits on the human or
#                   is over budget; else green.
#   a session each  waiting on you, spinning, stale, idle-burn, then over budget, on track,
#                   active. Title: the label, a link to the session's Remote Control
#                   page when it has one. Colour: red (stale, spinning, idle-burn), amber
#                   (waiting on you, over budget), green. Description: the goal, else the
#                   recap, in 160 characters. Fields Verdict, Tokens (volume and calls),
#                   Context (now, and the peak when it differs), Evidence (counts), and Needs
#                   you when there is one.
#   the last one    the quiet sessions by label, in grey; and the sessions that did not fit,
#                   the least urgent, by label and verdict, with their count in its title.
#
# One block per session:
#   state     kind, status and its age, up-time, the projects and branches it worked in
#   goal      the latest "/goal ..." the human typed (or the goal check-in the CLI repeats);
#             else the "Goal:" line of the human's first message in the window; else the
#             latest "Goal:" line the session wrote itself; else "(not stated)" and the title
#   recap     the latest recap the CLI wrote for an absent user (from the transcript's last
#             256 KB), else the first 200 characters of the last message that ended a turn
#   needs you the sentence after "Needs you:" in that last message
#   link      the session's Remote Control page, when its registry entry names one
#             (bridgeSessionId): where the human answers it from a phone
#   evidence  in the window: PRs linked, with state and checks (one gh call per repository,
#             cached for BOARD_GH_CACHE_SEC seconds); commits on the branches it worked on that
#             the remote's default branch does not hold; passed and failed scarce-run trials of
#             its launches (dev/lib/scarce-run.sh's ledger, by session id, else by worktree);
#             calls that write (below); turns; messages from the human; subagents written in
#             the last BOARD_SESSION_WINDOW_MIN minutes and pending background agents
#   cost      in the window, the session and its subagents: model calls and token volume
#             (input side + output; the streamed copies of one call count once, with the
#             largest usage; a cache read counts in full, so this is volume, not money);
#             context now and at its peak; compactions; scheduled wakes
#
# Who a prompt is from: a user line is the human's only when it is not marked isMeta and is no
# tool result, compaction summary, task notification, message from another session or text the
# CLI injects. A scheduled wake is a prompt the CLI's scheduler sent (turnOrigin "scheduled",
# a goal check-in, or on older versions an isMeta prompt that starts a turn). A wake "changed
# nothing" when its turn made no call that writes and started no agent; it was "a look and a
# short reply" when it also made at most one tool call and wrote under REPORT_SHORT_REPLY
# characters.
# A call that writes: a tool in REPORT_WRITE_TOOLS, or a shell command that matches
# REPORT_CHANGE_COMMANDS (git commit/push/merge/rebase..., gh pr|issue create/merge/comment...).
#
# Verdict: the first rule that matches, with its reason.
#   stale           status busy, and nothing written for over REPORT_STALE_MIN minutes
#   idle-burn       at least REPORT_IDLE_WAKES scheduled wakes, and at least REPORT_IDLE_SHARE
#                   percent of the window's calls are in wakes that changed nothing
#   spinning        a target of its scarce-run launches is stopped or parked; or at least
#                   REPORT_SPIN_CALLS calls and nothing to show (no PR opened or merged, no
#                   commit, no passed trial, no call that writes)
#   waiting on you  idle, or its turn has ended, and its last message has a "Needs you:"
#                   sentence, or a recap newer than the human's last message names an action
#                   for the human ("your call", "you choose", "waiting on you" ...)
#   on track        something to show in the window
#   active          calls in the window, nothing to show yet
#   quiet           nothing in the window
# "over budget" (context now above BOARD_CONTEXT_BUDGET) is a flag beside the verdict.
# Order: waiting on you; stale, idle-burn, spinning; on track and active by volume; quiet.
# (The Discord message has its own order, above.)
#
# Config: the board's file and variables (dev/status-board.conf.example), of which this
# script reads BOARD_TRANSCRIPTS_DIR, BOARD_SESSIONS_DIR, BOARD_SESSION_WINDOW_MIN,
# BOARD_CONTEXT_BUDGET, BOARD_GH_CACHE_SEC and the three BOARD_QUOTA_ variables, and its own.
# A variable set in the environment wins over the file.
#   REPORT_STALE_MIN        60
#   REPORT_IDLE_WAKES       6
#   REPORT_IDLE_SHARE       80
#   REPORT_SPIN_CALLS       150
#   REPORT_SHORT_REPLY      300
#   REPORT_TAIL_MB          megabytes read from the end of one transcript (64). A transcript is
#                           walked back only as far as the window; when the window reaches
#                           further than this, the block says what its counts cover.
#   REPORT_WRITE_TOOLS      "Write Edit MultiEdit NotebookEdit"
#   REPORT_CHANGE_COMMANDS  a regular expression (of python3) over a shell command
#
# Other environment: GH (the gh executable, default gh), TEAM_REPORT_NOTIFY (the notify.sh to
# post with, default the one beside this script), TEAM_REPORT_NOW (epoch seconds, for tests).
#
# The registry and transcript formats are not a documented interface and may change: a field
# that is missing costs a line of the report, never the report.
# Needs python3 and dev/lib/agent-sessions.sh (the session reader shared with the board).
# git and gh are optional: what needs a missing one is left out, with a note.
# Exit codes: 0 whenever the report was written, also with notes; 4 usage error; 1 no python3
# or no agent-sessions.sh.

set -u

LIB=$(dirname "$0")/agent-sessions.sh
[ -f "$LIB" ] || { echo "team-report: $LIB not found (this script sources it)" >&2; exit 1; }
# shellcheck source=dev/lib/agent-sessions.sh
. "$LIB"
agent_sessions_conf team-report "REPORT_STALE_MIN REPORT_IDLE_WAKES REPORT_IDLE_SHARE
REPORT_SPIN_CALLS REPORT_SHORT_REPLY REPORT_TAIL_MB REPORT_WRITE_TOOLS REPORT_CHANGE_COMMANDS" "$@"
TEAM_REPORT_NOTIFY=${TEAM_REPORT_NOTIFY:-$(dirname "$0")/notify.sh}
export TEAM_REPORT_NOTIFY

command -v python3 >/dev/null 2>&1 || { echo "team-report: python3 not found" >&2; exit 1; }

# The report's own python; agent_sessions_py (the shared reader) goes in front of it.
report_py() {
  cat <<'PY'
import collections, tempfile, textwrap, zlib

PROG = "team-report"
WIDTH = 100                 # columns of the text format
LABEL = 10                  # width of a label in a session's block
TABLE_SESSION = 36          # columns the table's SESSION keeps when EVIDENCE is long
TABLE_FIXED = (("VERDICT", 14), ("TOKENS", 7), ("CALLS", 6), ("CTX", 6))
ANSI = {"red": "\033[31m", "amber": "\033[33m", "green": "\033[32m", "grey": "\033[2m"}
# Discord's limits for one webhook message (its developer docs, "Embed Limits"), and ours.
EMBEDS_MAX = 10             # embeds in one message
EMBEDS_CHARS = 5800         # characters over all embeds: Discord allows 6,000
EMBED_TITLE = 100           # characters of a label as a title: Discord allows 256
EMBED_TEXT = 4000           # a description: Discord allows 4,096
EMBED_LABEL = 80            # characters of a label in the embed that only names sessions
EMBED_ABOUT = 160           # characters of a session's goal or recap
EMBED_NEEDS = 300           # characters of what a session needs from the human
EMBED_COLOURS = {"red": 0xED4245, "amber": 0xF0B232, "green": 0x57F287, "grey": 0x95A5A6}
EMBED_ORDER = ("waiting on you", "spinning", "stale", "idle-burn")
NAME_GOAL = 60              # characters of a goal in the names listing
LAST_CHARS = 200            # characters of a last message shown in place of a recap
GOAL_CHARS = 300            # characters of a goal
PR_SHOWN = 6                # PRs named per session in the text format
PR_ASKED = 50               # PRs of one repository asked of GitHub, newest numbers first
PLACES = 12                 # folders of one session that are resolved to a project
PLACES_SHOWN = 3            # project and branch pairs named per session
DISPATCH_TOOLS = ("Agent", "Task")
CALL_KEYS = USAGE_KEYS + ("output_tokens",)
# The transcript lines the report reads, and the ones it never parses: a tool result is most
# of a transcript's bytes and says nothing the assistant's own lines do not.
REPORT_LINES = re.compile(rb'"type":\s*"(?:user|assistant|system|pr-link|call-started)"')
TOOL_RESULT = re.compile(rb'"tool_use_id"')
# Text the CLI puts in a user line that is no prompt of anyone's.
INJECTED = ("<local-command", "<system-reminder", "<bash-", "<user-prompt-submit-hook", "[Request interrupted")
WRITE_TOOLS = "Write Edit MultiEdit NotebookEdit"
CHANGE_COMMANDS = (r"\bgit(\s+-[cC]\s+\S+|\s+--?[A-Za-z][\w-]*(=\S+)?)*\s+(commit|push|merge|rebase|cherry-pick|revert|am|tag)\b"
                   r"|\bjj\s+(commit|describe|squash|git\s+push)\b"
                   r"|\bgh\s+(pr|issue|release)\s+(create|merge|comment|review|edit|close|ready|reopen)\b"
                   r"|\bgh\s+api\b[^|;&]*\s(-X|--method)[ =]*(POST|PATCH|PUT|DELETE)\b")
GOAL_LINE = re.compile(r"(?mi)^[ \t>*_#-]*Goal:[*_]*[ \t]*(.*)$")
TYPED_GOAL = re.compile(r"(?m)^/goal[ \t]+(\S.*)$")
COMMAND_GOAL = re.compile(r"<command-name>\s*/goal\s*</command-name>")
COMMAND_ARGS = re.compile(r"<command-args>(.*?)</command-args>", re.S)
CHECK_IN = re.compile(r"Goal check-in: \u00ab(.+?)\u00bb", re.S)
NEEDS_YOU = re.compile(r"(?mi)^[ \t>*_#-]*Needs you:[*_]*[ \t]*(.+)$")
NOTHING = re.compile(r"(?i)^(nothing|none|no action|no\b|n/a|-+$)")
HUMAN_ACTION = re.compile(r"(?i)\b(needs? you\b|need your|waiting (on|for) you|from you\b|up to you\b"
                          r"|your (call|decision|choice|review|approval|answer|input|go-ahead|turn|confirmation)\b"
                          r"|you (choose|decide|pick|approve|confirm)\b)")
RECAP_HINT = re.compile(r"(?i)\s*\([^()]*\brecaps?\b[^()]*\)\s*$")
VERDICTS = ("waiting on you", "stale", "idle-burn", "spinning", "on track", "active", "quiet")
RANK = {"waiting on you": 0, "stale": 1, "idle-burn": 1, "spinning": 1, "on track": 2, "active": 3, "quiet": 4}
CI = {"SUCCESS": "ok", "FAILURE": "fail", "ERROR": "fail", "PENDING": "run", "EXPECTED": "run"}
PR_QUERY = ("number state isDraft title createdAt mergedAt closedAt "
            "commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }")


def clock():
    return float(os.environ["TEAM_REPORT_NOW"]) if os.environ.get("TEAM_REPORT_NOW") else time.time()


def count(value):
    return int(value) if isinstance(value, (int, float)) and not isinstance(value, bool) and value > 0 else 0


def volume(tokens):
    if tokens >= 1e9:
        return "%.2fB" % (tokens / 1e9)
    if tokens >= 1e6:
        return "%.1fM" % (tokens / 1e6)
    return "%dk" % round(tokens / 1000.0) if tokens >= 1000 else "%d" % tokens


def some(number, one, many=None):
    return "%s %s" % ("{:,}".format(number), one if number == 1 else many or one + "s")


def tidy(text):
    """Text from a transcript, on one line and with no home folder in it."""
    text = " ".join(clean(text).split())
    return text.replace(HOME, "~") if len(HOME) > 1 else text


def cut(text, most):
    text = tidy(text)
    return text if len(text) <= most else text[:most - 2].rstrip() + ".."


# ---------- one transcript line ----------

def message_text(message):
    content = message.get("content")
    if isinstance(content, str):
        return content
    return "\n".join(block["text"] for block in content if isinstance(block, dict) and block.get("type") == "text"
                     and isinstance(block.get("text"), str)) if isinstance(content, list) else ""


def typed_goal(text):
    """The goal a human's prompt sets: the arguments of the CLI's /goal command, or the rest of
    a line that starts with "/goal "."""
    if COMMAND_GOAL.search(text):
        found = COMMAND_ARGS.search(text)
        return found.group(1).strip() if found else ""
    found = TYPED_GOAL.search(text)
    return found.group(1).strip() if found else ""


def goal_line(text):
    """What follows "Goal:" at the start of a line: the rest of that line, or the next one."""
    found = GOAL_LINE.search(text or "")
    if not found:
        return ""
    rest = found.group(1).strip() or (text[found.end():].strip().splitlines() or [""])[0]
    return rest.strip(" *_")


def needs_you(text):
    """The sentence after "Needs you:" in a message; "" when there is none or it asks nothing."""
    found = NEEDS_YOU.search(text or "")
    asked = found.group(1).strip(" *_") if found else ""
    return "" if NOTHING.match(asked) else asked


class Activity(object):
    """What one session did in the window, added up from its transcript and its subagents'."""

    def __init__(self, write_tools, change_commands):
        self.write_tools, self.change_commands = write_tools, change_commands
        self.calls = {}             # (message id, request id) -> [the CALL_KEYS counts, its turn, in a subagent]
        self.tool_ids = set()
        self.end_ids = set()
        self.turn = {"kind": "", "tools": 0, "changed": False, "text": 0}   # starts anew at each prompt
        self.wakes = []             # the turns that a scheduled prompt started
        self.humans = self.notices = self.turns = self.compactions = self.writes = 0
        self.peak = self.lines = self.unread = 0
        self.where = collections.Counter()      # (cwd, branch) -> lines
        self.prs = {}               # (repository, number) -> url, in the order of their latest link
        self.goal = None            # (text, where it was stated)
        self.first_human = self.said_goal = None
        self.last_end = self.last_text = None   # (text, time[, message id]) of an assistant message
        self.last_human = self.first = None
        self.open = self.fired = self.cut = False

    def read(self, path, start, cap, main):
        """Add up a transcript's lines written at or after start. With start None, its last
        TAIL_BYTES whatever their age: where a session that did nothing in the window stands."""
        try:
            if start is None:
                offset, cut_short, start = max(0, os.path.getsize(path) - TAIL_BYTES), False, 0
            else:
                offset, cut_short = window_start(path, start, cap)
            for when, entry in entries_from(path, offset, start, REPORT_LINES, TOOL_RESULT):
                self.line(entry, when, not main or entry.get("isSidechain") is True)
        except OSError:
            self.unread += 1
            return
        self.cut = self.cut or (main and cut_short)

    def line(self, entry, when, side):
        kind = entry.get("type")
        self.lines += 1
        if when is not None and not side and (self.first is None or when < self.first):
            self.first = when
        if kind == "assistant":
            self.assistant(entry, when, side)
        elif side:
            return
        elif kind == "user":
            self.user(entry, when)
        elif kind == "system":
            subtype = entry.get("subtype")
            if subtype == "turn_duration":
                self.turns += 1
                self.open = False
            elif subtype == "compact_boundary":
                self.compactions += 1
            elif subtype == "scheduled_task_fire":
                self.fired = True
        elif kind == "pr-link":
            if isinstance(entry.get("prRepository"), str) and isinstance(entry.get("prNumber"), int):
                self.prs.pop((entry["prRepository"], entry["prNumber"]), None)   # the latest link goes last
                self.prs[(entry["prRepository"], entry["prNumber"])] = entry.get("prUrl") or ""
        elif kind == "call-started":
            self.tool(entry.get("toolUseId"), entry.get("name"), entry.get("input"), side)

    def place(self, entry):
        if isinstance(entry.get("cwd"), str) and entry["cwd"]:
            branch = entry.get("gitBranch")
            self.where[(entry["cwd"], branch if isinstance(branch, str) else "")] += 1

    def prompt(self, entry, message, text):
        """Who a user line is from: human, wake (the CLI's scheduler), notice (a task
        notification or another session), or None for what is no prompt."""
        content, lead = message.get("content"), text.lstrip()
        if isinstance(content, list) and any(isinstance(b, dict) and b.get("type") == "tool_result" for b in content):
            return None
        if entry.get("isCompactSummary"):
            return None
        origin = entry["origin"].get("kind") if isinstance(entry.get("origin"), dict) else None
        queued = entry["queueOrigin"].get("source") if isinstance(entry.get("queueOrigin"), dict) else None
        turn = entry.get("turnOrigin")
        if turn == "human" or origin == "human":
            return "human"
        if turn == "scheduled" or queued == "goal-checkin":
            return "wake"
        if turn in ("peer", "task_notification") or origin in ("peer", "task-notification") \
                or lead.startswith("<task-notification"):
            return "notice"
        if "<command-name>" in lead[:400]:
            return "human"
        if not lead or lead.startswith(INJECTED):
            return None
        if entry.get("isMeta") is True:
            # A scheduled prompt of a CLI version that does not say so: it follows the scheduler's
            # own record, or it carries none of the newer marks and starts a turn.
            marked = any(key in entry for key in ("turnOrigin", "origin", "promptSource", "rowSource"))
            return "wake" if self.fired or not (marked or self.open or lead.startswith(("<", "["))) else None
        return "human"

    def user(self, entry, when):
        message = entry["message"] if isinstance(entry.get("message"), dict) else {}
        text = message_text(message)
        repeated = CHECK_IN.search(text)
        if repeated:
            self.goal = (repeated.group(1), "goal check-in")
        who = self.prompt(entry, message, text)
        if who is None:
            return
        self.turn = {"kind": who, "tools": 0, "changed": False, "text": 0}
        self.open, self.fired = True, False
        self.place(entry)
        if who == "wake":
            self.wakes.append(self.turn)
        elif who == "notice":
            self.notices += 1
        else:
            self.humans += 1
            self.last_human = when
            self.first_human = text if self.first_human is None else self.first_human
            if typed_goal(text):
                self.goal = (typed_goal(text), "/goal")

    def assistant(self, entry, when, side):
        message = entry["message"] if isinstance(entry.get("message"), dict) else {}
        usage = message["usage"] if isinstance(message.get("usage"), dict) else {}
        counts = [count(usage.get(key)) for key in CALL_KEYS]
        if sum(counts):
            key = (message.get("id"), entry.get("requestId"))
            call = self.calls.setdefault(key if key != (None, None) else (len(self.calls), None),
                                         [0, 0, 0, 0, None if side else self.turn, side])
            call[:4] = [max(a, b) for a, b in zip(call, counts)]
            if not side:
                self.peak = max(self.peak, sum(call[:3]))
        said, content = [], message.get("content")
        for block in content if isinstance(content, list) else []:
            if isinstance(block, dict) and block.get("type") == "tool_use":
                self.tool(block.get("id"), block.get("name"), block.get("input"), side)
            elif isinstance(block, dict) and block.get("type") == "text" and isinstance(block.get("text"), str):
                said.append(block["text"])
        self.place(entry)
        if side:
            return
        said = "\n".join(said + [content] if isinstance(content, str) else said).strip()
        ended = message.get("stop_reason") == "end_turn"
        if said:
            ident = message.get("id")
            self.turn["text"] += len(said)
            if self.last_text and ident is not None and self.last_text[2] == ident:
                said = self.last_text[0] + "\n" + said      # one message, written a block per line
            self.last_text = (said, when, ident)
            self.said_goal = goal_line(said) or self.said_goal
            if ended:
                self.last_end = (said, when)
        if ended:
            self.end_ids.add(message.get("id") or len(self.end_ids))
        self.open = not ended

    def tool(self, ident, name, given, side):
        if ident is not None:
            if ident in self.tool_ids:
                return
            self.tool_ids.add(ident)
        command = given.get("command") if isinstance(given, dict) else None
        wrote = name in self.write_tools or (isinstance(command, str) and bool(self.change_commands.search(command)))
        self.writes += wrote
        if not side:
            self.turn["tools"] += 1
            self.turn["changed"] = self.turn["changed"] or wrote or name in DISPATCH_TOOLS

    def cost(self, short_reply):
        """The window's calls and volume, for the session, its subagents and its wakes."""
        cost = dict.fromkeys(("calls", "tokens", "sub_calls", "sub_tokens", "wake_calls", "idle_wakes", "idle_calls",
                              "idle_tokens", "looks"), 0)
        for call in self.calls.values():
            cost["calls"] += 1
            cost["tokens"] += sum(call[:4])
            if call[5]:
                cost["sub_calls"] += 1
                cost["sub_tokens"] += sum(call[:4])
            elif call[4]["kind"] == "wake":
                cost["wake_calls"] += 1
                if not call[4]["changed"]:
                    cost["idle_calls"] += 1
                    cost["idle_tokens"] += sum(call[:4])
        for turn in self.wakes:
            if not turn["changed"]:
                cost["idle_wakes"] += 1
                cost["looks"] += turn["tools"] <= 1 and turn["text"] < short_reply
        return cost


# ---------- evidence outside the transcript ----------

_commits = {}


def commits_since(top, branch, start):
    """Commits on a branch dated at or after start that the remote's default branch does not
    hold; None when they cannot be counted (no git, no such branch, a detached HEAD)."""
    if not top or not branch or branch == "HEAD":
        return None
    if (top, branch) not in _commits:
        base = git(top, "symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD")
        stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(start))
        out = git(top, "rev-list", "--count", "--no-merges", "--since=" + stamp, branch,
                  *(["--not", base, "--"] if base and base != branch else ["--"]))
        _commits[(top, branch)] = int(out) if out and out.isdigit() else None
    return _commits[(top, branch)]


_ledgers = {}


def ledger_facts(top):
    """(launches, held) of the scarce-run ledger of the project a worktree is in; None with no
    ledger. launches: id -> session, worktree, targets and trials as (time, result). held:
    target -> "stopped" or "parked", for a target dev/lib/scarce-run.sh would refuse to run:
    stopped after SCARCE_STREAK_LIMIT fails in a row at one step, parked by a park line or when
    it stops with its re-plans used. Keep in step with that script (STATE_AWK)."""
    if top in _ledgers:
        return _ledgers[top]
    names = ("SCARCE_LEDGER", "SCARCE_STREAK_LIMIT", "SCARCE_REPLAN_LIMIT", "SCARCE_ACCEPT_PASSES")
    settings = scarce_settings(top, names)
    limit, replan_limit, accept = [int(settings[name]) if settings[name].isdigit() else default
                                   for name, default in zip(names[1:], (3, 1, 3))]
    path = ledger_path(top, settings["SCARCE_LEDGER"])
    if path not in _ledgers:
        rows = read_tsv(path)
        launches, streak, step, replans, passes, parked = {}, {}, {}, {}, {}, set()
        for row in rows or []:
            event, target = row.get("event"), row.get("target") or ""
            if event == "open":
                launch = launches.setdefault(row.get("id"), {"session": row.get("session") or "", "targets": [],
                                                             "cwd": os.path.realpath(row["cwd"]) if row.get("cwd") else "",
                                                             "trials": []})
                launch["targets"].append(target)
            elif event == "trial":
                if row.get("id") in launches:
                    launches[row["id"]]["trials"].append((parse_time(row.get("time")), row.get("result")))
                if row.get("result") == "pass":
                    streak[target], passes[target] = 0, passes.get(target, 0) + 1
                    if passes[target] >= accept:
                        replans[target] = 0
                elif row.get("result") == "fail":
                    again = streak.get(target, 0) > 0 and step.get(target) == row.get("at")
                    streak[target], step[target], passes[target] = streak[target] + 1 if again else 1, row.get("at"), 0
            elif event == "replan":
                streak[target], replans[target] = 0, replans.get(target, 0) + 1
            elif event == "park":
                parked.add(target)
            elif event == "unpark":
                parked.discard(target)
                streak[target] = replans[target] = 0
        held = dict((target, "parked" if target in parked or replans.get(target, 0) >= replan_limit else "stopped")
                    for target in set(streak) | parked if target in parked or streak.get(target, 0) >= limit)
        _ledgers[path] = None if rows is None else (launches, held)
    _ledgers[top] = _ledgers[path]
    return _ledgers[top]


def runs_of(session_id, tops, start):
    """A session's scarce runs in the window: passed and failed trials of the launches it
    opened (by session id; a launch that names no session, by its worktree), and its targets
    that are held."""
    runs = {"pass": 0, "fail": 0, "aborted": 0, "held": {}, "ledger": False}
    real, seen = set(os.path.realpath(top) for top in tops), set()
    for top in tops:
        facts = ledger_facts(top)
        if facts is None or id(facts) in seen:
            continue
        seen.add(id(facts))
        runs["ledger"] = True
        for launch in facts[0].values():
            if launch["session"] != session_id and (launch["session"] or launch["cwd"] not in real):
                continue
            recent = [result for when, result in launch["trials"] if when is not None and when >= start]
            for result in recent:
                if result in runs:
                    runs[result] += 1
            for target in launch["targets"] if recent else []:
                if target in facts[1]:
                    runs["held"][target] = facts[1][target]
    return runs


def pr_facts(repository, numbers, hosts, cache_sec):
    """({number: state, draft, ci, title and the times of a PR}, why not): one gh call for the
    PRs of one repository, reused for cache_sec seconds."""
    if repository.count("/") != 1:
        return {}, "not an owner/name repository"
    numbers = sorted(numbers, reverse=True)[:PR_ASKED]
    cache_dir = os.path.join(STATE_DIR, "board-cache")
    name = "team-report~%s~%08x.json" % (re.sub(r"[^A-Za-z0-9._-]+", "_", repository),
                                         zlib.crc32(repr(numbers).encode()) & 0xffffffff)
    cache = os.path.join(cache_dir, name)
    answer = None
    try:
        if time.time() - os.path.getmtime(cache) < cache_sec:
            with open(cache, encoding="utf-8") as f:
                answer = json.load(f)
    except (OSError, ValueError):
        pass
    if not isinstance(answer, dict):
        owner, repo = repository.split("/")
        query = "query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { %s } }" \
            % " ".join("p%d: pullRequest(number: %d) { %s }" % (n, n, PR_QUERY) for n in numbers)
        host = next((h for h in hosts if h and h != "github.com"), None)
        code, out, err = run([GH, "api", "graphql"] + (["--hostname", host] if host else [])
                             + ["-f", "query=" + query, "-f", "owner=" + owner, "-f", "name=" + repo], timeout=30)
        if code is None:
            return {}, "gh " + err
        try:    # gh exits 1 when one number is no PR, and still prints the others
            answer = json.loads(out)["data"]["repository"]
        except (ValueError, KeyError, TypeError):
            answer = None
        if not isinstance(answer, dict):
            return {}, "gh error: " + cut((err.strip().splitlines() or ["exit %s" % code])[0], 80)
        try:
            os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
            os.makedirs(cache_dir, mode=0o700, exist_ok=True)
            scratch = "%s.%d.tmp" % (cache, os.getpid())
            with open(scratch, "w", encoding="utf-8") as f:
                json.dump(answer, f)
            os.replace(scratch, cache)
        except OSError:
            pass
    facts = {}
    for pr in answer.values():
        if not isinstance(pr, dict) or not isinstance(pr.get("number"), int):
            continue
        try:
            rollup = pr["commits"]["nodes"][0]["commit"]["statusCheckRollup"]["state"]
        except (KeyError, IndexError, TypeError):
            rollup = None
        facts[pr["number"]] = {"state": str(pr.get("state") or "").lower(), "draft": bool(pr.get("isDraft")),
                               "ci": CI.get(rollup, "none"), "title": pr.get("title") or "",
                               "created": parse_time(pr.get("createdAt")), "merged": parse_time(pr.get("mergedAt"))}
    return facts, None


# ---------- the report ----------

def rules():
    try:
        commands = re.compile(setting("REPORT_CHANGE_COMMANDS", CHANGE_COMMANDS))
    except re.error:
        usage_error("REPORT_CHANGE_COMMANDS is not a regular expression")
    return {"stale": int_setting("REPORT_STALE_MIN", 60) * 60, "wakes": int_setting("REPORT_IDLE_WAKES", 6),
            "share": int_setting("REPORT_IDLE_SHARE", 80), "spin": int_setting("REPORT_SPIN_CALLS", 150),
            "short": int_setting("REPORT_SHORT_REPLY", 300), "cap": int_setting("REPORT_TAIL_MB", 64) * 1024 * 1024,
            "budget": int_setting("BOARD_CONTEXT_BUDGET", 150000), "live": int_setting("BOARD_SESSION_WINDOW_MIN", 15) * 60,
            "cache": int_setting("BOARD_GH_CACHE_SEC", 120), "commands": commands,
            "tools": set(setting("REPORT_WRITE_TOOLS", WRITE_TOOLS).split())}


def session_report(session_id, transcript, subagents, entry, ended, start, now, rule):
    """One session: the board's row of it, and what it did in the window."""
    row = session_row(session_id, transcript, entry, now)
    did = Activity(rule["tools"], rule["commands"])
    if transcript and transcript[1] >= start:
        did.read(transcript[0], start, rule["cap"], True)
    for path, mtime in subagents:
        if mtime >= start:
            did.read(path, start, rule["cap"], False)
    late = did      # where the session stands: the window, or its last lines when it did nothing in it
    if transcript and not (did.last_text or did.humans or did.wakes):
        late = Activity(rule["tools"], rule["commands"])
        late.read(transcript[0], None, 0, True)
        did.unread += late.unread

    places, branches = collections.Counter(), []
    for (cwd, branch), lines in did.where.most_common(PLACES):
        places[(repo_name(cwd), branch or "-")] += lines
        top = toplevel(cwd) or (cwd if os.path.isdir(cwd) else None)
        if top and (top, branch) not in branches:
            branches.append((top, branch))
    if not places and row["cwd"]:
        places[(row["project"], row["branch"])] = 1
        branches = [(toplevel(row["cwd"]), "")] if toplevel(row["cwd"]) else []
    counted = [commits_since(top, branch, start) for top, branch in branches]
    written = [mtime for _, mtime in ([transcript] if transcript else []) + subagents]
    last = late.last_end or late.last_text
    goal = did.goal or (goal_line(did.first_human) and (goal_line(did.first_human), "the human's Goal: line")) \
        or (did.said_goal and (did.said_goal, "its own Goal: line")) or late.goal \
        or (late.said_goal and (late.said_goal, "its own Goal: line"))
    recap_time = now - row["recap_age"] if row["recap_age"] is not None else None
    recap = RECAP_HINT.sub("", row["recap"])
    return {"id": session_id, "row": row, "did": did, "ended": ended, "cost": did.cost(rule["short"]),
            "name": row["title"], "silent": now - max(written) if written else None,
            "places": [place for place, _ in places.most_common()],
            "commits": sum(n for n in counted if n) if any(n is not None for n in counted) else None,
            "runs": runs_of(session_id, sorted(set(top for top, _ in branches)), start),
            "live_subs": sum(1 for _, mtime in subagents if now - mtime <= rule["live"]),
            "context": row["context"], "over": bool(row["context"] and row["context"] > rule["budget"]),
            "prs": [{"repository": key[0], "number": key[1], "url": url} for key, url in did.prs.items()],
            "goal": (cut(goal[0], GOAL_CHARS), goal[1]) if goal else None,
            "last": last[0] if last else "", "last_age": now - last[1] if last and last[1] else None,
            "needs": needs_you(last[0]) if last else "", "turn_open": late.open, "recap": recap,
            "recap_asks": bool(recap and HUMAN_ACTION.search(recap) and recap_time is not None
                               and (late.last_human is None or recap_time > late.last_human))}


def to_show(report, start):
    """What a session has to show for the window, as (count, one, many, brief) with the zero
    counts left out. brief is the word of the table and the Discord message."""
    opened = [pr for pr in report["prs"] if (pr.get("created") or 0) >= start and pr.get("state") != "merged"]
    merged = [pr for pr in report["prs"] if (pr.get("merged") or 0) >= start]
    unchecked = [pr for pr in report["prs"] if "state" not in pr]
    commits = report["commits"] or 0
    return [item for item in (
        (commits, "commit", None, "commit" if commits == 1 else "commits"),
        (len(merged), "PR merged", "PRs merged", "merged"), (len(opened), "PR opened", "PRs opened", "opened"),
        (len(unchecked), "PR linked", "PRs linked", "linked"),
        (report["runs"]["pass"], "run passed", "runs passed", "run passed" if report["runs"]["pass"] == 1 else "runs passed"),
        (report["did"].writes, "call that writes", "calls that write", "write" if report["did"].writes == 1 else "writes")) if item[0]]


def judge(report, rule, start):
    """(verdict, reason) by the first rule that matches."""
    row, did, cost, runs = report["row"], report["did"], report["cost"], report["runs"]
    report["shown"] = to_show(report, start)
    shown = [some(n, what, many) for n, what, many, _ in report["shown"]]
    if row["status"] == "busy" and report["silent"] is not None and report["silent"] > rule["stale"]:
        return "stale", "busy, but nothing written for %s" % age(report["silent"])
    if len(did.wakes) >= rule["wakes"] and cost["calls"] and cost["idle_calls"] * 100 >= rule["share"] * cost["calls"]:
        return "idle-burn", "%d of %s changed nothing and hold %d%% of its calls (%s tokens)" % (
            cost["idle_wakes"], some(len(did.wakes), "wake"), cost["idle_calls"] * 100 // cost["calls"],
            volume(cost["idle_tokens"]))
    if runs["held"]:
        return "spinning", "; ".join("target %s is %s" % item for item in sorted(runs["held"].items()))
    if cost["calls"] >= rule["spin"] and not shown:
        return "spinning", "%s and nothing to show: no PR, commit, passed run or call that writes" % some(cost["calls"], "call")
    if (row["status"] == "idle" or (row["status"] != "busy" and not report["turn_open"])) \
            and (report["needs"] or report["recap_asks"]):
        asked = report["last_age"] if report["needs"] else row["recap_age"]
        return "waiting on you", "%s; %s" % ("for %s" % age(asked) if asked is not None else "idle",
                                             "its last message asks" if report["needs"] else "its recap names an action for you")
    if shown:
        return "on track", ", ".join(shown)
    if cost["calls"]:
        return "active", "%s, nothing to show yet" % some(cost["calls"], "call")
    return "quiet", "nothing in the window" if row["age"] is not None else "no transcript found"


def gather(opts, now):
    """Everything the report says, read once."""
    start, rule, notes = now - opts.hours * 3600, rules(), []
    quota = [window for window in quota_windows(now) if window["state"] != "unknown"]
    transcripts, sessions_dir = session_dirs()
    registry = live_registry(sessions_dir)
    mains, subs, found = session_files(transcripts)
    chosen = dict.fromkeys(registry or {}, False)       # session id -> it has ended
    if registry is None and not found:
        notes.append("no transcripts folder and no session registry: there is nothing to report on")
    elif registry is None:
        notes.append("no session registry: a session written in the last %d min is taken as live" % (rule["live"] // 60))
        chosen.update((session, False) for session, (_, mtime) in mains.items() if now - mtime <= rule["live"])
    elif not found:
        notes.append("no transcripts folder: sessions are listed from the registry alone")
    if opts.all:
        for session, (_, mtime) in mains.items():
            if session not in chosen and max([mtime] + [m for _, m in subs.get(session, [])]) >= start:
                chosen[session] = True
    reports = []
    for session, ended in chosen.items():
        try:
            reports.append(session_report(session, mains.get(session), subs.get(session, []),
                                          (registry or {}).get(session), ended, start, now, rule))
        except Exception as error:  # the formats are not documented: one surprise must not take the report down
            notes.append("session %s could not be read: %s" % (session[:8], type(error).__name__))
    label_rows([report["row"] for report in reports], mains)
    for report in reports:
        report["name"] = report["row"]["label"]
    unread = sum(report["did"].unread for report in reports)
    if unread:
        notes.append("%s could not be read" % some(unread, "transcript"))

    wanted, hosts = {}, {}
    for report in reports:
        for pr in report["prs"]:
            wanted.setdefault(pr["repository"], set()).add(pr["number"])
            hosts.setdefault(pr["repository"], set()).add((re.match(r"https?://([^/]+)/", pr["url"]) or [None, None])[1])
    skipped = "--no-gh" if opts.no_gh else None if shutil.which(GH) else "gh not found"
    for repository in sorted(wanted):
        facts, failed = ({}, None) if skipped else pr_facts(repository, wanted[repository], hosts[repository], rule["cache"])
        if failed:
            notes.append("PRs of %s not checked: %s" % (repository, failed))
        for report in reports:
            for pr in report["prs"]:
                if pr["repository"] == repository:
                    pr.update(facts.get(pr["number"], {}))
    if skipped and wanted:
        notes.append("PR states not checked: %s" % skipped)

    for report in reports:
        report["verdict"], report["why"] = judge(report, rule, start)
    reports.sort(key=lambda r: (RANK[r["verdict"]], VERDICTS.index(r["verdict"]) if RANK[r["verdict"]] == 1 else 0,
                                -r["cost"]["tokens"], r["name"]))
    waste = max(reports, key=lambda r: r["cost"]["idle_tokens"]) if reports else None
    return {"now": now, "hours": opts.hours, "start": start, "budget": rule["budget"], "reports": reports, "notes": notes,
            "quota": quota,
            "waste": waste if waste and waste["cost"]["idle_tokens"] else None,
            "calls": sum(r["cost"]["calls"] for r in reports), "tokens": sum(r["cost"]["tokens"] for r in reports)}


# ---------- what a session's block says ----------

def tag(report):
    return report["verdict"].upper() + (" + OVER BUDGET" if report["over"] else "")


def tally(team):
    counts = collections.Counter(report["verdict"] for report in team["reports"])
    over = sum(1 for report in team["reports"] if report["over"])
    return ", ".join("%d %s" % (counts[v], v) for v in VERDICTS if counts[v]) + ("; %d over budget" % over if over else "")


def waste_line(team):
    waste = team["waste"]
    if not waste:
        return "none: no wake that changed nothing"
    return "%s: %s tokens in %s that changed nothing" % (tidy(waste["name"]), volume(waste["cost"]["idle_tokens"]),
                                                         some(waste["cost"]["idle_wakes"], "wake"))


def state_line(report):
    row = report["row"]
    parts = [row["kind"] or "session"]
    if report["ended"]:
        parts.append("ended" + (" %s ago" % age(report["silent"]) if report["silent"] is not None else ""))
    else:
        parts.append((row["status"] or "status unknown") + (" " + age(row["status_age"]) if row["status_age"] is not None else ""))
        if row["up"] is not None:
            parts.append("up " + age(row["up"]))
        if report["silent"] is not None:
            parts.append("last write %s ago" % age(report["silent"]))
    places = ["%s %s" % place for place in report["places"][:PLACES_SHOWN]]
    more = len(report["places"]) - PLACES_SHOWN
    return ", ".join(parts) + ("; " + ", ".join(places) + (" and %d more" % more if more > 0 else "") if places else "")


def why_line(report, budget):
    over = "; over budget: context %s of %s" % (volume(report["context"]), volume(budget)) if report["over"] else ""
    return report["why"] + over


def goal_text(report):
    if report["goal"]:
        return "%s  [%s]" % report["goal"]
    title = report["row"]["transcript_title"]
    return "(not stated)" + (" " + tidy(title) if title else "")


def said_line(report):
    """(label, text): the recap with its age, else the start of the last message."""
    if report["recap"]:
        old = report["row"]["recap_age"]
        return "recap", "%s%s" % ("%s ago: " % age(old) if old is not None else "", tidy(report["recap"]))
    if report["last"]:
        return "last said", "%s%s" % ("%s ago: " % age(report["last_age"]) if report["last_age"] is not None else "",
                                      cut(report["last"], LAST_CHARS))
    return "last said", "(no message in the window)"


def pr_word(pr):
    if "state" not in pr:
        return "#%d" % pr["number"]
    state = "draft" if pr["draft"] and pr["state"] == "open" else pr["state"]
    return "#%d %s%s" % (pr["number"], state, " ci:" + pr["ci"] if pr["state"] == "open" else "")


def prs_line(report, shown=PR_SHOWN):
    """The PRs a session linked in the window, the latest first, at most `shown` by name."""
    prs = report["prs"]
    if not prs:
        return "none linked"
    several = len(set(pr["repository"] for pr in prs)) > 1
    named = ", ".join((pr["repository"].split("/")[-1] if several else "") + pr_word(pr) for pr in reversed(prs[-shown:]))
    if len(prs) <= shown:
        return named
    states = collections.Counter(pr.get("state", "not checked") for pr in prs)
    return "%d linked (%s), the latest: %s" % (
        len(prs), ", ".join("%d %s" % (states[k], k) for k in ("merged", "open", "closed", "not checked") if states[k]), named)


def evidence_line(report):
    did, runs = report["did"], report["runs"]
    parts = ["commits: %s" % ("?" if report["commits"] is None else report["commits"])]
    if runs["ledger"]:
        parts.append("runs: %d passed, %d failed" % (runs["pass"], runs["fail"]))
    parts += [some(did.writes, "call that writes", "calls that write"), some(did.turns or len(did.end_ids), "turn"),
              some(did.humans, "message from you", "messages from you")]
    if did.notices:
        parts.append(some(did.notices, "notice"))
    parts.append("subagents: %d live, %d pending" % (report["live_subs"], report["row"]["pending"]))
    return "; ".join(parts)


def cost_line(report):
    did, cost = report["did"], report["cost"]
    parts = ["%s, %s tokens" % (some(cost["calls"], "call"), volume(cost["tokens"]))
             + (" (%s, %s in subagents)" % (some(cost["sub_calls"], "call"), volume(cost["sub_tokens"]))
                if cost["sub_calls"] else ""),
             "context %s now, %s peak" % (volume(report["context"]) if report["context"] is not None else "?",
                                          volume(did.peak) if did.peak else "?")]
    if did.compactions:
        parts.append(some(did.compactions, "compaction"))
    if did.wakes:
        parts.append("%s with %d%% of the calls: %d changed nothing, %d of those a look and a short reply" % (
            some(len(did.wakes), "wake"), cost["wake_calls"] * 100 // max(1, cost["calls"]), cost["idle_wakes"],
            cost["looks"]))
    else:
        parts.append("no wakes")
    return "; ".join(parts)


def cap_note(report, team):
    """What a block's counts cover when the byte cap cut its window short; "" otherwise."""
    if not report["did"].cut:
        return ""
    covered = "the last %s" % age(team["now"] - report["did"].first) if report["did"].first else "less"
    return "the window was cut by REPORT_TAIL_MB: the counts cover %s of the %gh" % (covered, team["hours"])


def stamp(now, zone="%Z"):
    return time.strftime("%Y-%m-%d %H:%M " + zone, time.localtime(now)).strip()


# ---------- formats ----------

def field(label, value, most=2):
    """A labelled value, wrapped to WIDTH under a hanging indent, in at most `most` lines."""
    room = WIDTH - 2 - LABEL
    lines = textwrap.wrap(tidy(value), room) or [""]
    if len(lines) > most:
        lines = lines[:most - 1] + [clip(lines[most - 1] + " " + lines[most], room)]
    return ["  " + cell(label, LABEL) + clip(lines[0], room)] + [" " * (2 + LABEL) + clip(line, room) for line in lines[1:]]


def tone(report):
    """How a session's verdict is coloured: red, amber, green or grey."""
    if report["verdict"] in ("stale", "spinning", "idle-burn"):
        return "red"
    if report["verdict"] == "waiting on you" or report["over"]:
        return "amber"
    return "grey" if report["verdict"] == "quiet" else "green"


def evidence_brief(report, number="%d"):
    """What a session has to show, as counts: '23 commits · 5 merged · 16 opened'. Its calls
    that write are counted only when it has nothing else."""
    shown = [item for item in report["shown"] if item[1] != "call that writes"] or report["shown"]
    return " \u00b7 ".join((number + " %s") % (item[0], item[3]) for item in shown) or "nothing yet"


def context_brief(report):
    return volume(report["context"]) if report["context"] is not None else "?"


def table(team, colour):
    """A row per session: SESSION, VERDICT, TOKENS, CALLS, CTX, EVIDENCE, the numbers to the
    right, within WIDTH columns."""
    rows = [(tidy(r["name"]), r["verdict"].upper(), volume(r["cost"]["tokens"]), "{:,}".format(r["cost"]["calls"]),
             context_brief(r) + ("!" if r["over"] else ""), evidence_brief(r), tone(r)) for r in team["reports"]]
    room = WIDTH - 2 - sum(width + 2 for _, width in TABLE_FIXED)       # for the first and the last column
    name = max([len("SESSION")] + [columns(row[0]) for row in rows])
    evidence = max([len("EVIDENCE")] + [columns(row[5]) for row in rows])
    if name + evidence > room:
        name = min(name, max(room - evidence, TABLE_SESSION))
        evidence = room - name

    def line(cells, paint=""):
        verdict = cell(cells[1], TABLE_FIXED[0][1])
        if paint:
            verdict = paint + verdict + "\033[0m"
        numbers = [cell(text, width, True) for text, (_, width) in zip(cells[2:5], TABLE_FIXED[1:])]
        text = "  ".join([cell(cells[0], name), verdict] + numbers + [clip(cells[5], evidence)])
        return text if paint else text.rstrip()

    return [line(("SESSION", "VERDICT", "TOKENS", "CALLS", "CTX", "EVIDENCE"))] \
        + [line(row, ANSI[row[6]] if colour else "") for row in rows]


def as_text(team, colour=False):
    out = [clip("TEAM REPORT   %s   last %gh   %d session(s)" % (stamp(team["now"]), team["hours"], len(team["reports"])), WIDTH)]
    out += ["QUOTA " + quota_line(window, team["now"], WIDTH - len("QUOTA ")) for window in team["quota"]]
    out += field("verdicts", tally(team) or "no session") + field("cost", "%s, %s tokens (input side + output; a cache "
                                                                  "read counts in full)" % (some(team["calls"], "call"), volume(team["tokens"])))
    out += field("waste", waste_line(team))
    if team["reports"]:
        out += [""] + table(team, colour)
    for report in team["reports"]:
        out += ["", clip("%s   %s" % (tag(report), tidy(report["name"])), WIDTH)]
        out += field("why", why_line(report, team["budget"])) + field("state", state_line(report))
        out += field("goal", goal_text(report), 3) + field(*said_line(report), most=3)
        if report["needs"]:
            out += field("needs you", report["needs"])
        if report["row"]["link"]:
            out += field("link", report["row"]["link"])
        out += field("evidence", evidence_line(report)) + field("PRs", prs_line(report)) + field("cost", cost_line(report), 3)
        if cap_note(report, team):
            out += field("note", cap_note(report, team))
    if team["notes"]:
        out += [""] + [line for note in team["notes"] for line in field("note", note)]
    return "\n".join(out)


def as_markdown(team):
    out = ["# Team report, %s" % stamp(team["now"]), "",
           "Last %g hours, %d session(s): %s." % (team["hours"], len(team["reports"]), tally(team) or "none"), ""]
    out += ["- Quota: %s" % tidy(quota_line(window, team["now"])) for window in team["quota"]]
    out += ["- Cost: %s, %s tokens (input side + output; a cache read counts in full)" % (some(team["calls"], "call"), volume(team["tokens"])),
            "- Largest waste: %s" % waste_line(team)]
    if team["reports"]:
        out += ["", "| Session | Verdict | Tokens | Calls | Ctx | Evidence |", "|:--|:--|--:|--:|--:|:--|"]
    for report in team["reports"]:
        out.append("| %s | **%s** | `%s` | `%s` | `%s`%s | %s |" % (
            tidy(report["name"]).replace("|", "\\|"), report["verdict"].upper(), volume(report["cost"]["tokens"]),
            "{:,}".format(report["cost"]["calls"]), context_brief(report), " **over**" if report["over"] else "",
            evidence_brief(report, "`%d`")))
    for report in team["reports"]:
        label, said = said_line(report)
        out += ["", "## %s: %s" % (tag(report), tidy(report["name"])), "",
                "- Why: %s" % why_line(report, team["budget"]),
                "- State: %s (session %s)" % (state_line(report), report["id"][:8]),
                "- Goal: %s" % goal_text(report),
                "- %s: %s" % (label.capitalize(), said)]
        if report["needs"]:
            out.append("- Needs you: %s" % tidy(report["needs"]))
        if report["row"]["link"]:
            out.append("- Link: <%s>" % report["row"]["link"])
        out += ["- Evidence: %s" % evidence_line(report), "- PRs: %s" % ("%d linked" % len(report["prs"]) if report["prs"] else "none linked")]
        for pr in reversed(report["prs"]):
            name = "%s#%d" % (pr["repository"], pr["number"])
            out.append("  - %s%s%s" % ("[%s](%s)" % (name, pr["url"]) if pr["url"] else name,
                                       " " + pr_word(pr).split(" ", 1)[1] if "state" in pr else " (state not checked)",
                                       ": " + tidy(pr["title"]) if pr.get("title") else ""))
        out.append("- Cost: %s" % cost_line(report))
        if cap_note(report, team):
            out.append("- Note: %s" % cap_note(report, team))
    if team["notes"]:
        out += ["", "## Notes", ""] + ["- %s" % note for note in team["notes"]]
    return "\n".join(out)


def day(team):
    return time.strftime("%a %Y-%m-%d", time.localtime(team["now"]))


def as_digest(team):
    """The report in one line: the plain text beside the Discord message, for a desktop
    notification and the attention file."""
    quota = ", ".join("%s %s %s" % (window["name"], percent(window["used"]), QUOTA_MARK[window["state"]])
                      for window in team["quota"])
    return "team report %s, last %gh: %s, %s, %s tokens; %s%s" % (
        day(team), team["hours"], some(len(team["reports"]), "session"), some(team["calls"], "call"),
        volume(team["tokens"]), tally(team) or "no session", "; quota " + quota if quota else "")


# ---------- the Discord message ----------

def embed_field(name, value, inline=True):
    return {"name": name, "value": value, "inline": inline}


def embed_chars(embed):
    """The characters Discord counts toward its limit over all embeds of a message."""
    return len(embed.get("title", "")) + len(embed.get("description", "")) \
        + sum(len(f["name"]) + len(f["value"]) for f in embed.get("fields", []))


def summary_embed(team):
    reports = team["reports"]
    lines = []
    for window in team["quota"]:
        line = re.sub(r"(\d+(?:\.\d+)?%)", r"**\1**", tidy(quota_line(window, team["now"])), count=1)
        lines.append(re.sub(r" (ok|FAST|CRITICAL|STALE)$", r" **\1**", line))
    counts = collections.Counter(report["verdict"] for report in reports)
    over = sum(1 for report in reports if report["over"])
    lines.append(" \u00b7 ".join(["**%d** %s" % (counts[v], v) for v in VERDICTS if counts[v]]
                                 + (["**%d** over budget" % over] if over else [])) or "no session")
    states = set(window["state"] for window in team["quota"])
    tones = set(tone(report) for report in reports)
    if "critical" in states or "red" in tones:
        colour = "red"
    else:
        colour = "amber" if "fast" in states or "amber" in tones else "green"
    waste = sum(report["cost"]["idle_tokens"] for report in reports)
    return {"title": "Team report \u00b7 %s \u00b7 last %gh" % (day(team), team["hours"]),
            "description": "\n".join(clip(line, 400) for line in lines),
            "color": EMBED_COLOURS[colour],
            "fields": [embed_field("Sessions", "**%d**" % len(reports)),
                       embed_field("Calls", "**%s**" % "{:,}".format(team["calls"])),
                       embed_field("Tokens", "**%s**" % volume(team["tokens"])),
                       embed_field("Waste", "**%s**" % volume(waste) if waste else "none")]}


def session_embed(report):
    did, cost = report["did"], report["cost"]
    about = report["goal"][0] if report["goal"] else report["recap"] or report["last"] or "(no goal stated)"
    context = "**%s**" % context_brief(report)
    if did.peak and did.peak != report["context"]:
        context += " \u00b7 peak %s" % volume(did.peak)
    fields = [embed_field("Verdict", "**%s**" % report["verdict"].upper() + (" \u00b7 **OVER BUDGET**" if report["over"] else "")),
              embed_field("Tokens", "**%s** \u00b7 %s" % (volume(cost["tokens"]), some(cost["calls"], "call"))),
              embed_field("Context", context),
              embed_field("Evidence", evidence_brief(report, "**%d**"))]
    if report["needs"]:
        fields.append(embed_field("Needs you", cut(report["needs"], EMBED_NEEDS), False))
    embed = {"title": cut(report["name"], EMBED_TITLE), "description": cut(about, EMBED_ABOUT),
             "color": EMBED_COLOURS[tone(report)], "fields": fields}
    if report["row"]["link"]:
        embed["url"] = report["row"]["link"]      # the title becomes the link
    return embed


def last_embed(folded, quiet, room):
    """The embed that only names sessions: the ones that got no embed of their own, with their
    verdicts, then the quiet ones. None when it does not fit in room characters."""
    if folded:
        title = "%d more" % len(folded) + (" \u00b7 %d quiet" % len(quiet) if quiet else "")
    else:
        title = "Quiet \u00b7 %d" % len(quiet)
    lines = ["%s: **%s**" % (cut(report["name"], EMBED_LABEL), tag(report).replace(" + ", " \u00b7 ")) for report in folded]
    lines += [cut(report["name"], EMBED_LABEL) + (": quiet" if folded else "") for report in quiet]
    more = "and %d more in the full report"
    room = min(EMBED_TEXT, room - len(title)) - len(more)
    kept = []
    for line in lines:
        if len("\n".join(kept + [line])) > room:
            break
        kept.append(line)
    if not kept:
        return None
    if len(kept) < len(lines):
        kept.append(more % (len(lines) - len(kept)))
    return {"title": title, "description": "\n".join(kept), "color": EMBED_COLOURS["grey"]}


def as_embeds(team):
    """The report as one Discord message: the summary, an embed per session with the ones that
    need attention first, and one last embed for the quiet sessions and for the least urgent
    ones when Discord's limits do not hold everyone."""
    quiet = [report for report in team["reports"] if report["verdict"] == "quiet"]
    busy = [report for report in team["reports"] if report["verdict"] != "quiet"]
    busy.sort(key=lambda r: (EMBED_ORDER.index(r["verdict"]) if r["verdict"] in EMBED_ORDER
                             else len(EMBED_ORDER) + (0 if r["over"] else 1 if r["verdict"] == "on track" else 2),
                             -r["cost"]["tokens"], r["name"]))
    embeds = [summary_embed(team)]
    cards = [session_embed(report) for report in busy]
    for own in range(min(len(cards), EMBEDS_MAX - 1), -1, -1):
        folded = busy[own:]
        used = sum(embed_chars(embed) for embed in embeds + cards[:own])
        if used > EMBEDS_CHARS:
            continue
        if not folded and not quiet:
            embeds += cards[:own]
            break
        last = last_embed(folded, quiet, EMBEDS_CHARS - used) if own < EMBEDS_MAX - 1 else None
        if last:
            embeds += cards[:own] + [last]
            break
    return {"embeds": embeds, "allowed_mentions": {"parse": []}}


def as_names(team):
    """A line per session for the names file: id prefix, label, where the label is from, the
    project, and the start of the goal."""
    return "\n".join("\t".join((report["id"][:8], tidy(report["name"]), report["row"]["label_source"], report["row"]["home"],
                                cut(report["goal"][0], NAME_GOAL) if report["goal"] else ""))
                     for report in sorted(team["reports"], key=lambda r: (r["row"]["home"], r["name"])))


def send(team):
    """Post the digest through notify.sh: the Discord message as a file, the line on stdin.
    What notify.sh answered, as lines."""
    notify = os.environ.get("TEAM_REPORT_NOTIFY") or ""
    if not os.path.isfile(notify):
        return ["team-report: not sent, no notify.sh beside this script"]
    half = "am" if time.localtime(team["now"]).tm_hour < 12 else "pm"
    key = "team-report-%s-%s" % (time.strftime("%Y-%m-%d", time.localtime(team["now"])), half)
    body = None
    try:
        handle, body = tempfile.mkstemp(prefix="team-report.", suffix=".json")
        with os.fdopen(handle, "w", encoding="utf-8") as f:
            json.dump(as_embeds(team), f)
        done = subprocess.run(["sh", notify, "send", "--kind", "info", "--project", "team", "--key", key,
                               "--discord-json", body, "-"],
                              input=as_digest(team).encode("utf-8"), stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              timeout=60)
    except (OSError, subprocess.TimeoutExpired) as error:
        return ["team-report: not sent, notify.sh did not finish: %s" % type(error).__name__]
    finally:
        if body:
            try:
                os.remove(body)
            except OSError:
                pass
    return [clean(line) for line in done.stdout.decode("utf-8", "replace").splitlines() if line.strip()] \
        or ["team-report: notify.sh said nothing (exit %d)" % done.returncode]


def main():
    parser = Parser(prog="team-report.sh", allow_abbrev=False,
                    description="For each agent session: its goal, what it has to show, what it cost, and a verdict.")
    parser.add_argument("--hours", type=float, default=24.0, metavar="N", help="the window, back from now (default 24)")
    parser.add_argument("command", nargs="?", choices=("names",),
                        help="names: one line per session (id, label, source, project, goal), for the names file")
    parser.add_argument("--format", choices=("text", "markdown", "digest"), default="text",
                        help="text (default), markdown (the full report), digest (one line; what --send posts)")
    parser.add_argument("--send", action="store_true", help="also post the digest through notify.sh")
    parser.add_argument("--show-json", action="store_true",
                        help="with --format digest: print the Discord message as JSON, the line on stderr")
    parser.add_argument("--all", action="store_true", help="also sessions that ended but wrote within the window")
    parser.add_argument("--no-gh", action="store_true", help="no GitHub calls; a linked PR is listed without its state")
    parser.add_argument("--config", metavar="FILE", help="the board's config file (a sourced shell file)")
    opts = parser.parse_args()
    if not 0 < opts.hours <= 24 * 366:
        parser.error("--hours needs a number above 0")
    if opts.show_json and opts.format != "digest":
        parser.error("--show-json goes with --format digest")
    if opts.command and (opts.send or opts.show_json):
        parser.error("names sends nothing")
    opts.no_gh = opts.no_gh or bool(opts.command)
    os.environ.update({"GIT_OPTIONAL_LOCKS": "0", "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1"})
    if hasattr(signal, "SIGPIPE"):
        signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    team = gather(opts, clock())
    if opts.command:
        print(as_names(team))
    elif opts.show_json:
        sys.stderr.write(as_digest(team) + "\n")
        print(json.dumps(as_embeds(team), ensure_ascii=False, indent=1))
    elif opts.format == "text":
        print(as_text(team, sys.stdout.isatty() and not os.environ.get("NO_COLOR")))
    else:
        print({"markdown": as_markdown, "digest": as_digest}[opts.format](team))
    if opts.send:
        print("\n".join(send(team)))
    return 0


sys.exit(main())
PY
}

exec python3 -I - "$@" <<EOF
$(agent_sessions_py)
$(report_py)
EOF
