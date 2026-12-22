#!/usr/bin/env python3
# harness: reusable
"""team_report.py -- the program behind dev/lib/team-report.sh.

Run it through team-report.sh, whose header is the manual and which reads the config first. The shared
session reader is agent_sessions.py beside this file. Standard library only.
"""
import os, sys

sys.dont_write_bytecode = True      # import leaves no __pycache__ beside the harness
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import agent_sessions  # noqa: E402
from agent_sessions import *  # noqa: E402,F401,F403  # the shared reader, as one program
import lanes  # noqa: E402

import collections, fnmatch, tempfile, textwrap, zlib

PROG = "team-report"
agent_sessions.PROG = PROG
WIDTH = 100                 # columns of the text format
LABEL = 10                  # width of a label in a session's block
TABLE_MILESTONES = 10       # columns MILESTONES keeps at least; SESSION has the rest and wraps
LANE_FIXED = (("COMMITS", 7), ("PRS OPENED", 6), ("PRS MERGED", 6), ("RUNS", 7))
LANE_LABEL = 28             # columns of a lane's label at most, and of its branch
LANE_BRANCH = 22
TABLE_FIXED = (("VERDICT", 14), ("TOKENS", 6), ("CALLS", 6), ("CTX", 6), ("PRS OPENED", 6), ("PRS MERGED", 6),
               ("COMMITS", 7))
ANSI = {"red": "\033[31m", "amber": "\033[33m", "green": "\033[32m", "grey": "\033[2m"}
# Discord's limits for one webhook message (its developer docs, "Embed Limits"), and ours.
EMBEDS_MAX = 10             # embeds in one message
EMBEDS_CHARS = 5800         # characters over all embeds: Discord allows 6,000
EMBED_TITLE = 100           # characters of a label as a title: Discord allows 256
EMBED_TEXT = 4000           # a description: Discord allows 4,096
EMBED_LABEL = 80            # characters of a label in the embed that only names sessions
EMBED_ABOUT = 160           # characters of a session's goal or recap
EMBED_NEEDS = 300           # characters of what a session needs from the human
EMBED_LANE = 200            # characters of one lane's line in the lanes card
EMBED_LANES = 1200          # characters of the lanes card: what the session cards cannot use
EMBED_COLOURS = {"red": 0xED4245, "amber": 0xF0B232, "green": 0x57F287, "grey": 0x95A5A6}
EMBED_ORDER = ("waiting on you", "spinning", "stale", "idle-burn", "no output")
QUIET = ("idle", "quiet")   # the verdicts the Discord message only names, in its last embed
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
VERDICTS = ("waiting on you", "stale", "idle-burn", "no output", "spinning", "on track", "no evidence", "idle", "quiet")
RANK = {"waiting on you": 0, "stale": 1, "idle-burn": 1, "no output": 1, "spinning": 1, "on track": 2, "no evidence": 3,
        "idle": 4, "quiet": 5}
MILESTONE_LINE = re.compile(r"(?mi)^[ \t>*_#-]*Milestone:[*_]*[ \t]*(.*)$")
MILESTONE_DETAIL = 80       # characters of a milestone's items in a session's block
CHECK_DAYS = 7              # days of the human's table in milestones --check
CI = {"SUCCESS": "ok", "FAILURE": "fail", "ERROR": "fail", "PENDING": "run", "EXPECTED": "run"}
PR_QUERY = ("number state isDraft title createdAt mergedAt closedAt "
            "commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }")
LANE_PR_QUERY = "nodes { number createdAt mergedAt headRepositoryOwner { login } }"
LANE_PRS_ASKED = 20         # PRs of one branch asked of GitHub, the newest first
LANE_BRANCHES_ASKED = 60    # branches of one project asked in one gh call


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


def milestone_line(text):
    """The label after "Milestone:" at the start of a line, as goal_line() reads a goal."""
    found = MILESTONE_LINE.search(text or "")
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
        self.uuids = set()
        self.end_ids = set()
        self.turn = {"kind": "", "tools": 0, "changed": False, "text": 0}   # starts anew at each prompt
        self.wakes = []             # the turns that a scheduled prompt started
        self.humans = self.notices = self.turns = self.compactions = self.writes = 0
        self.peak = self.lines = self.unread = 0
        self.where = collections.Counter()      # (cwd, branch) -> lines
        self.prs = {}               # (repository, number) -> url, in the order of their latest link
        self.goal = None            # (text, where it was stated)
        self.first_human = self.said_goal = None
        self.milestone = self.said_milestone = None     # the label a Milestone: line names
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
        if isinstance(entry.get("uuid"), str):
            if entry["uuid"] in self.uuids:      # a line a later transcript of the session copied
                return
            self.uuids.add(entry["uuid"])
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
            self.milestone = milestone_line(text) or self.milestone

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
            self.said_milestone = milestone_line(said) or self.said_milestone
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
        base = lanes.default_base(top)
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


def gh_repository(repository, fields, variables, hosts, cache_sec, kind="team-report"):
    """(the repository object of one GraphQL query, None) or (None, why not): fields are the
    query's selections in repository(owner, name), variables {name: string} the String!
    variables they use. One gh call, its answer reused for cache_sec seconds."""
    if repository.count("/") != 1:
        return None, "not an owner/name repository"
    cache_dir = os.path.join(STATE_DIR, "board-cache")
    name = "%s~%s~%08x.json" % (kind, re.sub(r"[^A-Za-z0-9._-]+", "_", repository),
                                zlib.crc32(repr((fields, sorted(variables.items()))).encode()) & 0xffffffff)
    cache = os.path.join(cache_dir, name)
    answer = None
    try:
        if time.time() - os.path.getmtime(cache) < cache_sec:
            with open(cache, encoding="utf-8") as f:
                answer = json.load(f)
    except (OSError, ValueError):
        pass
    if isinstance(answer, dict):
        return answer, None
    owner, repo = repository.split("/")
    query = "query($owner: String!, $name: String!%s) { repository(owner: $owner, name: $name) { %s } }" % (
        "".join(", $%s: String!" % key for key in sorted(variables)), fields)
    host = next((h for h in hosts if h and h != "github.com"), None)
    code, out, err = run([GH, "api", "graphql"] + (["--hostname", host] if host else [])
                         + ["-f", "query=" + query, "-f", "owner=" + owner, "-f", "name=" + repo]
                         + [arg for key in sorted(variables) for arg in ("-f", "%s=%s" % (key, variables[key]))],
                         timeout=30)
    if code is None:
        return None, "gh " + err
    try:    # gh exits 1 when one number is no PR, and still prints the others
        answer = json.loads(out)["data"]["repository"]
    except (ValueError, KeyError, TypeError):
        answer = None
    if not isinstance(answer, dict):
        return None, "gh error: " + cut((err.strip().splitlines() or ["exit %s" % code])[0], 80)
    try:
        os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
        os.makedirs(cache_dir, mode=0o700, exist_ok=True)
        scratch = "%s.%d.tmp" % (cache, os.getpid())
        with open(scratch, "w", encoding="utf-8") as f:
            json.dump(answer, f)
        os.replace(scratch, cache)
    except OSError:
        pass
    return answer, None


def pr_facts(repository, numbers, hosts, cache_sec):
    """({number: state, draft, ci, title and the times of a PR}, why not): one gh call for the
    PRs of one repository, reused for cache_sec seconds."""
    numbers = sorted(numbers, reverse=True)[:PR_ASKED]
    answer, failed = gh_repository(repository, " ".join("p%d: pullRequest(number: %d) { %s }" % (n, n, PR_QUERY)
                                                        for n in numbers), {}, hosts, cache_sec)
    if failed:
        return {}, failed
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


def lane_launches(main):
    """The scarce-run launches of a project's ledger for lanes.find(), None with no ledger."""
    facts = ledger_facts(main)
    return None if facts is None else list(facts[0].values())


def lane_who(report):
    """A session as a lane names it: "<cli>:<its label without the CLI and project in front>"."""
    cli, name = report.get("cli") or "claude", tidy(report["name"])
    for lead in (cli, report["row"].get("home")):
        if lead and name.lower().startswith(lead.lower() + " \u00b7 "):
            name = name[len(lead) + 3:]
    return "%s:%s" % (cli, name)


def lane_pr_reader(skipped, cache_sec):
    """prs_of(main, branches) for lanes.find(): the PRs whose head is each branch, in the
    repository of the project's origin remote, by one gh call per project; PRs from a fork's
    branch of the same name are left out."""
    def prs_of(main, branches):
        if skipped:
            return None, skipped
        host, repository = lanes.remote_repository(git(main, "remote", "get-url", "origin"))
        if not repository:
            return None, "no GitHub remote named origin"
        branches = branches[:LANE_BRANCHES_ASKED]
        variables = dict(("b%d" % i, branch) for i, branch in enumerate(branches))
        answer, failed = gh_repository(repository, " ".join("b%d: pullRequests(headRefName: $b%d, first: %d, orderBy: "
                                                            "{field: CREATED_AT, direction: DESC}) { %s }"
                                                            % (i, i, LANE_PRS_ASKED, LANE_PR_QUERY)
                                                            for i in range(len(branches))),
                                       variables, [host], cache_sec, "team-report-lanes")
        if failed:
            return None, failed
        owner, found = repository.split("/")[0].lower(), {}
        for i, branch in enumerate(branches):
            nodes = (answer.get("b%d" % i) or {}).get("nodes") if isinstance(answer.get("b%d" % i), dict) else None
            found[branch] = []
            for pr in nodes if isinstance(nodes, list) else []:
                head = (pr.get("headRepositoryOwner") or {}).get("login") if isinstance(pr, dict) else None
                if isinstance(pr, dict) and isinstance(pr.get("number"), int) and (not head or head.lower() == owner):
                    found[branch].append({"number": pr["number"], "created": parse_time(pr.get("createdAt")),
                                          "merged": parse_time(pr.get("mergedAt"))})
        return found, None
    return prs_of


# ---------- milestones: what each project counts as progress ----------
# REPORT_MILESTONES: lines "PROJECT-FOLDER-NAME<TAB>COMMAND" (the header of team-report.sh).
# A project with no line there supplies its command in its own contract file.

CONTRACT_FILE = os.path.join("dev", "harness-contract.conf")
LANE_FIELDS = ("name", "where", "goal", "milestone label", "scarce resource")


def contract_text(folder):
    """(the text of a project's contract file, where it is from): from the checkout (None), or,
    when the checkout has none, from the remote's default branch as git holds it (its ref, as
    "origin/main"; no fetch). (None, None) when neither has one."""
    try:
        with open(os.path.join(folder, CONTRACT_FILE), encoding="utf-8", errors="replace") as f:
            return f.read(), None
    except OSError:
        pass
    base = lanes.default_base(folder) if os.path.isdir(folder) else None
    if not base:
        return None, None
    code, out, _ = run(["git", "-C", folder, "show", "%s:%s" % (base, CONTRACT_FILE)])
    return (out, base) if code == 0 else (None, None)


def contract_of(folder):
    """A project's contract file, read as text and never run: (its MILESTONES_CMD or None, its
    LANE lines as dicts, [(line number, what is wrong)], where it is from: None for the
    checkout, else the default branch's ref). (None, [], [], None) when it has none."""
    text, source = contract_text(folder)
    if text is None:
        return None, [], [], None
    command, lanes, wrong = None, [], []
    for number, line in enumerate(text.splitlines(), 1):
        key, eq, value = line.strip().partition("=")
        if not line.strip() or line.strip().startswith("#"):
            continue
        if key.strip() == "MILESTONES_CMD" and eq and value.strip():
            if command:
                wrong.append((number, "a second MILESTONES_CMD"))
            command = command or value.strip()
        elif key.strip() == "LANE" and eq:
            fields = [field.strip() for field in value.split("|")]
            missing = [name for name, field in zip(LANE_FIELDS[:4], fields + [""] * 4) if not field]
            if len(fields) != len(LANE_FIELDS):
                wrong.append((number, "a LANE has %d fields: %s" % (len(LANE_FIELDS), " | ".join(LANE_FIELDS))))
            elif missing:
                wrong.append((number, "LANE with no %s" % missing[0]))
            else:
                lanes.append(dict(zip(LANE_FIELDS, fields)))
        else:
            wrong.append((number, "not MILESTONES_CMD=... or LANE=...: %s" % cut(line.strip(), 40)))
    return command, lanes, wrong, source


def milestone_commands(elsewhere=None):
    """{project: the command that counts its milestones}: its REPORT_MILESTONES line, else the
    MILESTONES_CMD of its contract file. A contract read from the default branch and not from
    the checkout gives no command, since its files may not be there: such a project goes in
    elsewhere ({project: the branch}) when it is given."""
    commands = {}
    for line in os.environ.get("REPORT_MILESTONES", "").splitlines():
        name, tab, command = line.partition("\t")
        if tab and name.strip() and command.strip() and not name.strip().startswith("#"):
            commands[name.strip()] = command.strip()
    for name, folder in configured_projects().items():
        if name not in commands:
            command, _, _, source = contract_of(folder)
            if command and source is None:
                commands[name] = command
            elif command and elsewhere is not None:
                elsewhere[name] = source
    return commands


def not_in_checkout(branch):
    return "contract is on %s but not in this checkout" % branch


def lane_globs(folder):
    """{lane name: its where pattern} of the LANE lines of a project's contract file."""
    return dict((lane["name"], lane["where"]) for lane in contract_of(folder)[1]) if folder else {}


LANE_KEY = "lane:"


def lane_matches(where, report):
    """A lane's where pattern matches a branch the session worked on in the window, or the
    folder (or its name) of a worktree it worked in."""
    places = set(report["branches"]) | set(report["worktrees"]) \
        | set(os.path.basename(top.rstrip("/")) for top in report["worktrees"])
    return any(place and fnmatch.fnmatchcase(place, where) for place in places)


def check_contract(name, folder, labels, keys, out):
    """The contract file's own lines: every one parses, lane names differ, every lane: key the
    counter printed over the last week names a lane, and each lane's label is one the counter
    printed then (a warning when it is not: it may be early)."""
    command, lanes, wrong, source = contract_of(folder)
    declared = set(lane["name"] for lane in lanes)
    unknown = sorted(key for key in keys if key[len(LANE_KEY):] not in declared)
    if command is None and not lanes and not wrong and not unknown:
        return True
    out.append("contract of %s: %s%s" % (name, CONTRACT_FILE, " (%s)" % not_in_checkout(source) if source else ""))
    names = [lane["name"] for lane in lanes]
    twice = sorted(set(n for n in names if names.count(n) > 1))
    results = [("parses", not wrong, "%s" % some(len(lanes), "lane") if not wrong
                else "line %d: %s" % wrong[0]),
               ("lane names", not twice, "all differ" if not twice else "%s is there twice" % twice[0]),
               ("lane keys", not unknown, ("%s, each a declared lane" % some(len(keys), "lane: key") if keys
                                           else "the counter printed none") if not unknown
                else "%s names no LANE line" % unknown[0])]
    out += ["  %s  %s %s" % ("PASS" if ok else "FAIL", cell(rule, 13), why) for rule, ok, why in results]
    for lane in lanes:
        seen = lane["milestone label"] in labels
        out.append("  %s  %s %s: %s%s" % ("lane" if seen else "WARN", cell(lane["name"], 13), lane["goal"], lane["milestone label"],
                                         "" if seen else " (the counter printed no such label in the last %d days)" % CHECK_DAYS))
    return all(ok for _, ok, _ in results)


def configured_projects():
    """{project folder name: its main worktree} of BOARD_PROJECTS (else this repo)."""
    found = {}
    for root in project_roots():
        top = toplevel(root) if os.path.isdir(root) else None
        main = main_worktree(top) if top else root.rstrip("/")
        found.setdefault(os.path.basename(main), main)
    return found


def project_folder_of(name, reports):
    folder = configured_projects().get(name)
    for report in reports:
        cwd = report["row"].get("cwd")
        if not folder and report["row"]["home"] == name and cwd and toplevel(cwd):
            folder = main_worktree(toplevel(cwd))
    return folder


def run_counter(command, folder, since, until):
    """(output, None) or (None, why it failed): the project's command over [since, until)."""
    env = dict(os.environ, REPORT_SINCE_EPOCH=str(int(since)), REPORT_UNTIL_EPOCH=str(int(until)),
               REPORT_PROJECT_DIR=folder)
    timeout = int_setting("REPORT_MILESTONES_TIMEOUT", 20)
    try:
        done = subprocess.run(["sh", "-c", command], cwd=folder, env=env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
    except subprocess.TimeoutExpired:
        return None, "no answer in %ds" % timeout
    except OSError as error:
        return None, type(error).__name__
    if done.returncode:
        return None, "exit %d" % done.returncode
    return done.stdout.decode("utf-8", "replace"), None


def parse_counter(text):
    """(rows, bad): rows {key, label, count, detail} of KEY<TAB>LABEL<TAB>COUNT[<TAB>DETAIL]
    lines; bad the (line number, line) of the others. Blank lines are passed over."""
    rows, bad = [], []
    for number, line in enumerate(text.splitlines(), 1):
        if not line.strip():
            continue
        cells = line.split("\t")
        if len(cells) in (3, 4) and cells[0].strip() and cells[1].strip() and re.match(r"^\d+$", cells[2].strip()):
            rows.append({"key": cells[0].strip(), "label": " ".join(clean(cells[1]).split()),
                         "count": int(cells[2].strip()), "detail": cells[3].strip() if len(cells) == 4 else ""})
        else:
            bad.append((number, line))
    return rows, bad


def milestone_matches(key, report, globs=None):
    """A key names a session by its id (or the id it had), a worktree it worked in, a branch, or
    a lane of the project's contract (lane:<name>) whose where pattern matches one of those."""
    if key == "*":
        return False
    if key.startswith(LANE_KEY):
        where = (globs or {}).get(key[len(LANE_KEY):])
        return bool(where) and lane_matches(where, report)
    if len(key) >= NAME_PREFIX_MIN and any(i and i.startswith(key) for i in (report["id"], report["row"].get("was"))):
        return True
    return key in report["worktrees"] or os.path.realpath(key) in report["worktrees"] or key in report["branches"]


def add_up(rows):
    """[{label, count, items}] with each label once, in the order first seen."""
    summed = collections.OrderedDict()
    for row in rows:
        mark = summed.setdefault(row["label"], {"label": row["label"], "count": 0, "items": []})
        mark["count"] += row["count"]
        mark["items"] += [item.strip() for item in row["detail"].split(",") if item.strip()]
    return list(summed.values())


def milestones_for(reports, start, now, notes):
    """Run each project's command once and give every session its milestones and ms_state (ok,
    not supplied, not in checkout, unavailable, none). Returns the header's facts: the project
    rows, the lane rows, the projects that supply none, those whose contract is on the default
    branch alone, and the ones whose command failed."""
    elsewhere = {}
    commands, configured = milestone_commands(elsewhere), configured_projects()
    found = {"project": [], "lane": [], "missing": [], "elsewhere": [], "failed": []}
    for name in sorted(set(report["row"]["home"] for report in reports)):
        mine = [report for report in reports if report["row"]["home"] == name]
        if name not in commands:
            if name in elsewhere:
                found["elsewhere"].append((name, elsewhere[name]))
            elif name in configured:
                found["missing"].append(name)
            for report in mine if name in configured else []:
                report["ms_state"] = "not in checkout" if name in elsewhere else "not supplied"
            continue
        folder = project_folder_of(name, reports)
        globs = lane_globs(folder)
        output, failed = run_counter(commands[name], folder, start, now) if folder else (None, "no project folder")
        if failed:
            found["failed"].append((name, failed))
            for report in mine:
                report["ms_state"] = "unavailable"
            continue
        rows, bad = parse_counter(output)
        if bad:
            notes.append("milestones of %s: %s not read (team-report.sh milestones --check %s)" % (
                name, some(len(bad), "line"), name))
        unknown = sorted(set(row["key"] for row in rows if row["key"].startswith(LANE_KEY)
                             and row["key"][len(LANE_KEY):] not in globs))
        if unknown:
            notes.append("milestones of %s: %s names no LANE line of its %s (team-report.sh milestones --check %s)" % (
                name, unknown[0], CONTRACT_FILE, name))
        found["project"] += [(name, mark) for mark in add_up([row for row in rows if row["key"] == "*"])]
        for lane in globs:
            found["lane"] += [(name, lane, mark) for mark in add_up([row for row in rows if row["key"] == LANE_KEY + lane])]
        for report in mine:
            report["ms_state"] = "ok"
            report["milestones"] = add_up([row for row in rows if milestone_matches(row["key"], report, globs)])
    return found


def focus_count(report):
    return sum(m["count"] for m in report["milestones"] if m["label"].lower() == report["focus"].lower())


def milestone_brief(report, number="%d", items=False):
    """A session's milestones: its own Milestone: label first; NOT SUPPLIED or unavailable when
    the project gives none."""
    if report["ms_state"] == "not supplied":
        return "NOT SUPPLIED"
    if report["ms_state"] in ("unavailable", "not in checkout"):
        return report["ms_state"]
    if report["ms_state"] == "none":
        return "-"
    marks = sorted(report["milestones"], key=lambda m: m["label"].lower() != report["focus"].lower())
    if report["focus"] and not focus_count(report):
        marks.insert(0, {"label": report["focus"], "count": 0, "items": []})
    text = [(number + " %s") % (m["count"], m["label"])
            + (" (%s)" % cut(", ".join(m["items"]), MILESTONE_DETAIL) if items and m["items"] else "") for m in marks]
    return " \u00b7 ".join(text) or "none"


def milestone_header(team):
    """The header's lines about milestones: (label, text)."""
    found, lines = team["milestones"], []
    if found["project"]:
        lines.append(("Project milestones", "; ".join("%s: %d %s" % (name, mark["count"], mark["label"])
                                                    for name, mark in found["project"])))
    if found["lane"]:
        lines.append(("Lane milestones", "; ".join("%s %s: %d %s" % (name, lane, mark["count"], mark["label"])
                                                 for name, lane, mark in found["lane"])))
    if found["missing"]:
        lines.append(("milestones", "NOT SUPPLIED (%s)" % ", ".join(found["missing"])))
    for name, branch in found["elsewhere"]:
        lines.append(("milestones", "%s (%s)" % (not_in_checkout(branch), name)))
    if found["failed"]:
        lines.append(("milestones", "unavailable (%s)" % "; ".join("%s: %s" % item for item in found["failed"])))
    return lines


def check_milestones(name, command, folder, now, out):
    """Run a project's command by the rules of a counter; print a line per rule. True if all pass."""
    until = int(now)
    since, mid = until - 86400, until - 43200
    out.append("milestones of %s: %s (in %s)" % (name, command, folder))
    results = []
    first, failed = run_counter(command, folder, since, until)
    results.append(("runs", failed is None, failed or "exit 0 within %ds" % int_setting("REPORT_MILESTONES_TIMEOUT", 20)))
    if failed is None:
        rows, bad = parse_counter(first)
        results.append(("parses", not bad, "%s" % some(len(rows), "line") if not bad
                        else "line %d: %s" % (bad[0][0], cut(bad[0][1], 60))))
        again, failed = run_counter(command, folder, since, until)
        same = failed is None and sorted(again.splitlines()) == sorted(first.splitlines())
        results.append(("repeatable", same, "two runs over one window agree" if same
                        else failed or "two runs over one window differ"))
        halves = [run_counter(command, folder, a, b) for a, b in ((since, mid), (mid, until))]
        if any(error for _, error in halves):
            results.append(("additive", False, "a half window: " + next(error for _, error in halves if error)))
        else:
            totals = [collections.Counter() for _ in range(3)]
            for total, text in zip(totals, [first] + [text for text, _ in halves]):
                for row in parse_counter(text)[0]:
                    total[(row["key"], row["label"])] += row["count"]
            wrong = [k for k in set(totals[0]) | set(totals[1]) | set(totals[2]) if totals[0][k] != totals[1][k] + totals[2][k]]
            results.append(("additive", not wrong, "the window's counts are the sum of its halves' (split at %s)"
                            % stamp(mid) if not wrong else "%s %s: %d over the window, %d + %d over its halves" % (
                                wrong[0][0], wrong[0][1], totals[0][wrong[0]], totals[1][wrong[0]], totals[2][wrong[0]])))
        listed = [row for row in rows if row["detail"]]
        wrong = [row for row in listed if len([i for i in row["detail"].split(",") if i.strip()]) != row["count"]]
        results.append(("detail", not wrong, "%s with items, each as many as its count" % some(len(listed), "line")
                        if not wrong else "%s %s: count %d, %d items" % (
                            wrong[0]["key"], wrong[0]["label"], wrong[0]["count"],
                            len([i for i in wrong[0]["detail"].split(",") if i.strip()]))))
        empty, failed = run_counter(command, folder, until, until)
        zero = failed is None and not any(row["count"] for row in parse_counter(empty)[0])
        results.append(("empty window", zero, "nothing counted when since = until" if zero
                        else failed or "counts in a window of no time"))
    out += ["  %s  %s %s" % ("PASS" if ok else "FAIL", cell(rule, 13), why) for rule, ok, why in results]
    if failed is None or results[0][1]:
        out += days_table(command, folder, now)
    return all(ok for _, ok, _ in results)


def days_table(command, folder, now):
    """For a human's eye: each label's count on each of the last CHECK_DAYS days (local)."""
    today = time.mktime(time.localtime(now)[:3] + (0, 0, 0, 0, 0, -1))
    days, counts = [], collections.OrderedDict()
    for back in range(CHECK_DAYS - 1, -1, -1):
        begin = time.mktime(time.localtime(today - back * 86400 + 43200)[:3] + (0, 0, 0, 0, 0, -1))
        end = min(now, time.mktime(time.localtime(begin + 129600)[:3] + (0, 0, 0, 0, 0, -1)))
        days.append(time.strftime("%m-%d", time.localtime(begin)))
        text, failed = run_counter(command, folder, begin, end)
        rows = parse_counter(text)[0] if text else []
        whole = set(row["label"] for row in rows if row["key"] == "*")
        for row in rows:
            if row["key"] == "*" or row["label"] not in whole:
                counts.setdefault(row["label"], [0] * CHECK_DAYS)[len(days) - 1] += row["count"]
    width = max([len("LABEL")] + [len(label) for label in counts])
    lines = ["  last %d days (local), * rows where a label has them, else every key:" % CHECK_DAYS,
             "    " + cell("LABEL", width) + "".join(cell(day, 7, True) for day in days)]
    lines += ["    " + cell(label, width) + "".join(cell(str(n), 7, True) for n in per_day) for label, per_day in counts.items()]
    return lines if counts else lines[:1] + ["    (nothing counted)"]


def milestones_main(argv):
    parser = Parser(prog="team-report.sh milestones", allow_abbrev=False,
                    description="Check each project's milestone counter (REPORT_MILESTONES) by the rules of a counter.")
    parser.add_argument("--check", action="store_true", required=True, help="run the checks")
    parser.add_argument("project", nargs="?", help="only this project (its folder name)")
    parser.add_argument("--config", metavar="FILE", help="the board's config file (a sourced shell file)")
    opts = parser.parse_args(argv)
    elsewhere = {}
    commands = milestone_commands(elsewhere)
    if opts.project and opts.project not in commands and opts.project not in elsewhere:
        usage_error("no REPORT_MILESTONES line for %s, and no MILESTONES_CMD in its %s" % (opts.project, CONTRACT_FILE))
    if not commands and not elsewhere:
        usage_error("REPORT_MILESTONES names no project, and no project has a MILESTONES_CMD in its %s" % CONTRACT_FILE)
    out, passed = [], True
    for name in [opts.project] if opts.project else sorted(set(commands) | set(elsewhere)):
        folder = configured_projects().get(name)
        if name not in commands:
            out.append("milestones of %s: FAIL, its %s (update the checkout, or add a REPORT_MILESTONES line)"
                       % (name, not_in_checkout(elsewhere[name])))
            passed = False
            continue
        if not folder:
            out.append("milestones of %s: FAIL, no project folder (add it to BOARD_PROJECTS)" % name)
            passed = False
            continue
        passed = check_milestones(name, commands[name], folder, clock(), out) and passed
        week, _ = run_counter(commands[name], folder, clock() - CHECK_DAYS * 86400, clock())
        rows = parse_counter(week or "")[0]
        labels = set(row["label"] for row in rows)
        keys = set(row["key"] for row in rows if row["key"].startswith(LANE_KEY))
        passed = check_contract(name, folder, labels, keys, out) and passed
    print("\n".join(out))
    return 0 if passed else 1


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
            "no_output": int_setting("REPORT_NO_OUTPUT_TOKENS", 20000000),
            "tools": set(setting("REPORT_WRITE_TOOLS", WRITE_TOOLS).split())}


def session_report(session_id, transcript, subagents, entry, ended, start, now, rule, before=()):
    """One session: the board's row of it, and what it did in the window. before: the
    transcripts (path, mtime) of the sessions its process was in before this one, oldest first
    (resolve_registry's chain), read first."""
    row = session_row(session_id, transcript, entry, now)
    did = Activity(rule["tools"], rule["commands"])
    for path, mtime in list(before) + ([transcript] if transcript else []):
        if mtime >= start:
            did.read(path, start, rule["cap"], True)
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
    worktrees = set(top for top, _ in branches if top)
    worktrees |= set(os.path.realpath(top) for top in worktrees)
    return {"id": session_id, "row": row, "did": did, "ended": ended, "cost": did.cost(rule["short"]),
            "name": row["title"], "silent": now - max(written) if written else None,
            "places": [place for place, _ in places.most_common()],
            "worktrees": worktrees,
            "branches": set(b for _, b in places if b and b != "-") | ({row["branch"]} if row["branch"] != "-" else set()),
            "focus": did.milestone or did.said_milestone or late.milestone or late.said_milestone or "",
            "milestones": [], "ms_state": "none",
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


def other_report(row, ended, start, now, rule):
    """One session of another CLI (an adapter's row, agent_sessions.record_row) in the shape of
    session_report(). What the CLI does not record is None, and the formats print it as "?"."""
    did, tokens = Activity(rule["tools"], rule["commands"]), row["tokens"]
    did.turns, did.humans, did.peak = int(row["turns"] or 0), int(row["humans"] or 0), row["context"] or 0
    cost = dict.fromkeys(("calls", "tokens", "sub_calls", "sub_tokens", "wake_calls", "idle_wakes", "idle_calls",
                          "idle_tokens", "looks"), 0)
    cost["calls"], cost["tokens"] = (tokens or {}).get("calls") or 0, (tokens or {}).get("total") or 0
    top = toplevel(row["cwd"]) if row["cwd"] else None
    branch = row["branch"] if row["branch"] != "-" else (git(top, "symbolic-ref", "--short", "-q", "HEAD") if top else None)
    last = row["last_message"]
    return {"id": row["id"], "cli": row["cli"], "row": row, "did": did, "ended": ended, "cost": cost,
            "tokens_known": bool(tokens) and tokens.get("total") is not None,
            "calls_known": bool(tokens) and tokens.get("calls") is not None,
            "cut": bool(tokens and tokens.get("cut")),
            "name": row["title"], "silent": row["age"],
            "places": [(row["project"], row["branch"])] if row["cwd"] else [],
            "worktrees": set([top, os.path.realpath(top)]) if top else set(),
            "branches": set([branch]) if branch else set(), "focus": "", "milestones": [], "ms_state": "none",
            "commits": commits_since(top, branch, start) if top else None,
            "runs": runs_of(row["id"], [top] if top else [], start), "live_subs": 0,
            "context": row["context"], "over": bool(row["context"] and row["context"] > row["budget"]),
            "prs": [], "goal": (cut(row["goal"], GOAL_CHARS), "the human's Goal: line") if row["goal"] else None,
            "last": last, "last_age": row["last_message_age"], "needs": needs_you(last) if last else "",
            "turn_open": row["status"] == "busy", "recap": "", "recap_asks": False}


def judge_other(report, rule, start):
    """The verdict of another CLI's session, by the rules of judge(). One that needs a count the
    CLI does not record is not given: no output needs tokens and the human's messages, spinning
    by calls needs the calls that write, and idle-burn the scheduled wakes."""
    row, cost = report["row"], report["cost"]
    report["shown"] = to_show(report, start)
    shown = [some(n, what, many) for n, what, many, _ in report["shown"]]
    if row["status"] == "busy" and report["silent"] is not None and report["silent"] > rule["stale"]:
        return "stale", "busy, but nothing written for %s" % age(report["silent"])
    if report["tokens_known"] and cost["tokens"] > rule["no_output"] and not report["commits"] \
            and not any(m["count"] for m in report["milestones"]) and row["humans"] == 0:
        return "no output", "%s tokens in the window and no commit or milestone, and no message from you" % (
            volume(cost["tokens"]))
    if report["runs"]["held"]:
        return "spinning", "; ".join("target %s is %s" % item for item in sorted(report["runs"]["held"].items()))
    if row["status"] == "idle" and report["needs"]:
        asked = report["last_age"]
        return "waiting on you", "%s; its last message asks" % ("for %s" % age(asked) if asked is not None else "idle")
    wrote = not report["tokens_known"] and row["age"] is not None and row["age"] <= rule["hours"] * 3600
    if not (cost["calls"] or cost["tokens"] or wrote) and idle(report):
        return idle(report)
    if evidence(report):
        return "on track", ", ".join(shown)
    if report["calls_known"] and cost["calls"]:
        return no_evidence(report, some(cost["calls"], "call"))
    if report["tokens_known"] and cost["tokens"]:
        return no_evidence(report, "%s tokens" % volume(cost["tokens"]))
    if wrote:
        return no_evidence(report, "written %s ago (%s recorded no tokens for it)" % (age(row["age"]), row["cli"]))
    return "quiet", "nothing in the window"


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
        (sum(m["count"] for m in report["milestones"]), "milestone", None, "milestones"),
        (report["did"].writes, "call that writes", "calls that write", "write" if report["did"].writes == 1 else "writes")) if item[0]]


EVIDENCE = ("commit", "PR merged", "PR opened", "milestone")     # what makes a session on track: to_show's words


def evidence(report):
    """What makes a session on track, of what it has to show: commits, PRs opened or merged in
    the window, and milestones. Calls that write, passed runs and PRs whose state is not known
    are no evidence of their own."""
    return [item for item in report["shown"] if item[1] in EVIDENCE]


def no_evidence(report, done):
    """The reason of a session that did something (done: its calls, or that it wrote) and has
    no commit, PR opened or merged, or milestone to show for it."""
    other = [some(n, what, many) for n, what, many, _ in report["shown"] if what not in EVIDENCE]
    unknown = [text for text in ("PRs not read from %s" % report["cli"] if report.get("cli") else "",
                                 {"not supplied": "milestones NOT SUPPLIED", "not in checkout": "milestones not in this "
                                  "checkout", "unavailable": "milestones unavailable"}.get(report["ms_state"], "")) if text]
    return "no evidence", "%s, but no commit, PR opened or merged, or milestone in the window%s" % (
        ", ".join([done] + other), "".join("; " + text for text in unknown))


def idle(report):
    """(verdict, reason) of a live session that is idle or waits for a person and made no call
    in the window; None for any other."""
    row = report["row"]
    if report["ended"] or row["status"] not in ("idle", "waiting") or row["age"] is None:
        return None
    since = row["status_age"] if row["status_age"] is not None else report["silent"]
    return "idle", "%s%s, no call in the window" % (row["status"], " for %s" % age(since) if since is not None else "")


def delivered(report, start):
    """(opened, merged, unchecked): this session's linked PRs opened and merged in the window,
    and the ones whose state was not checked."""
    opened = sum(1 for pr in report["prs"] if (pr.get("created") or 0) >= start)
    merged = sum(1 for pr in report["prs"] if (pr.get("merged") or 0) >= start)
    return opened, merged, sum(1 for pr in report["prs"] if "state" not in pr)


def judge(report, rule, start):
    """(verdict, reason) by the first rule that matches."""
    if report.get("cli"):
        return judge_other(report, rule, start)
    row, did, cost, runs = report["row"], report["did"], report["cost"], report["runs"]
    report["shown"] = to_show(report, start)
    shown = [some(n, what, many) for n, what, many, _ in report["shown"]]
    if row["status"] == "busy" and report["silent"] is not None and report["silent"] > rule["stale"]:
        return "stale", "busy, but nothing written for %s" % age(report["silent"])
    if len(did.wakes) >= rule["wakes"] and cost["calls"] and cost["idle_calls"] * 100 >= rule["share"] * cost["calls"]:
        return "idle-burn", "%d of %s changed nothing and hold %d%% of its calls (%s tokens)" % (
            cost["idle_wakes"], some(len(did.wakes), "wake"), cost["idle_calls"] * 100 // cost["calls"],
            volume(cost["idle_tokens"]))
    if cost["tokens"] > rule["no_output"] and not report["prs"] and not report["commits"] \
            and not any(m["count"] for m in report["milestones"]) and not did.humans:
        return "no output", "%s tokens in the window and no PR, commit or milestone, and no message from you" % (
            volume(cost["tokens"]))
    if runs["held"]:
        return "spinning", "; ".join("target %s is %s" % item for item in sorted(runs["held"].items()))
    if cost["calls"] >= rule["spin"] and not shown:
        return "spinning", "%s and nothing to show: no PR, commit, passed run or call that writes" % some(cost["calls"], "call")
    if (row["status"] == "idle" or (row["status"] != "busy" and not report["turn_open"])) \
            and (report["needs"] or report["recap_asks"]):
        asked = report["last_age"] if report["needs"] else row["recap_age"]
        return "waiting on you", "%s; %s" % ("for %s" % age(asked) if asked is not None else "idle",
                                             "its last message asks" if report["needs"] else "its recap names an action for you")
    if not cost["calls"] and idle(report):
        return idle(report)
    if evidence(report):
        return "on track", ", ".join(shown)
    if cost["calls"]:
        return no_evidence(report, some(cost["calls"], "call"))
    return "quiet", "nothing in the window" if row["age"] is not None else "no transcript found"


def gather(opts, now):
    """Everything the report says, read once."""
    start, rule, notes = now - opts.hours * 3600, rules(), []
    rule["hours"] = opts.hours
    quota = [window for window in plan_windows(now, notes) if window["state"] != "unknown"]
    transcripts, sessions_dir = session_dirs()
    mains, subs, found = session_files(transcripts) if reads_claude() else ({}, {}, True)
    registry = resolve_registry(live_registry(sessions_dir), mains, transcripts, now, registry_named(sessions_dir), notes) \
        if reads_claude() else {}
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
            entry = (registry or {}).get(session) or {}
            reports.append(session_report(session, mains.get(session), subs.get(session, []), entry or None,
                                          ended, start, now, rule, [mains[s] for s in entry.get("chain") or [] if s in mains]))
        except Exception as error:  # the formats are not documented: one surprise must not take the report down
            notes.append("session %s could not be read: %s" % (session[:8], type(error).__name__))
    for row in adapter_rows(now, opts.hours * 3600, notes):
        live = row["age"] is not None and row["age"] <= rule["live"]
        if live or opts.all:
            reports.append(other_report(row, not live, start, now, rule))
    cli_labels(label_rows([report["row"] for report in reports], mains))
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

    milestones = milestones_for(reports, start, now, notes)
    for report in reports:
        report["verdict"], report["why"] = judge(report, rule, start)
        report["opened"], report["merged"], report["unchecked"] = delivered(report, start)
        if report["focus"] and report["ms_state"] == "ok" and not focus_count(report):
            report["why"] += "; its milestone \u201c%s\u201d did not move" % report["focus"]
    reports.sort(key=lambda r: (RANK[r["verdict"]], VERDICTS.index(r["verdict"]) if RANK[r["verdict"]] == 1 else 0,
                                -r["cost"]["tokens"], r["name"]))
    waste = max(reports, key=lambda r: r["cost"]["idle_tokens"]) if reports else None
    lane_facts = None
    if lanes.listed_projects():
        lane_facts = lanes.find(lanes.listed_projects(), start, now, launches_of=lane_launches,
                                prs_of=lane_pr_reader(skipped, rule["cache"]),
                                sessions=[(lane_who(r), sorted(r["worktrees"]) + [r["row"].get("cwd") or ""]) for r in reports])
        notes += lane_facts["notes"]
    claude = [r for r in reports if not r.get("cli")]
    team = {"now": now, "hours": opts.hours, "start": start, "budget": rule["budget"], "reports": reports, "notes": notes,
            "quota": quota, "milestones": milestones, "lanes": lane_facts,
            "waste": waste if waste and waste["cost"]["idle_tokens"] else None,
            "calls": sum(r["cost"]["calls"] for r in claude), "tokens": sum(r["cost"]["tokens"] for r in claude),
            "others": other_clis(), "by_cli": collections.OrderedDict()}
    for cli in (["claude"] if reads_claude() else []) + team["others"]:
        mine = [r for r in reports if r.get("cli", "claude") == cli]
        known = [r for r in mine if not r.get("cli") or r["tokens_known"]]
        team["by_cli"][cli] = {"sessions": len(mine), "unknown": len(mine) - len(known),
                               "calls": sum(r["cost"]["calls"] for r in known), "tokens": sum(r["cost"]["tokens"] for r in known)}
    return team


# ---------- what a session's block says ----------

def tag(report):
    return report["verdict"].upper()


def tally(team):
    counts = collections.Counter(report["verdict"] for report in team["reports"])
    return ", ".join("%d %s" % (counts[v], v) for v in VERDICTS if counts[v])


def context_line(team):
    over = sum(1 for report in team["reports"] if report["over"])
    if team["others"]:
        budgets = ", ".join("%s %dk" % (cli, (team["budget"] if cli == "claude" else context_budget(cli)) // 1000)
                            for cli in team["by_cli"])
        return "%d of %d sessions over their budget (%s)" % (over, len(team["reports"]), budgets)
    return "%d of %d sessions over %dk" % (over, len(team["reports"]), team["budget"] // 1000)


VOLUME_NOTE = "input side + output; a cache read counts in full"


def cost_total(team, bold=False):
    """The window's calls and tokens: one total, or with other CLIs one per CLI, never added
    together, each saying how many of its sessions recorded no tokens."""
    if not team["others"]:
        return "%s, %s tokens (%s)" % (some(team["calls"], "call"), volume(team["tokens"]), VOLUME_NOTE)
    parts = []
    for cli, total in team["by_cli"].items():
        parts.append("%s: %s, %s tokens%s" % (cli, some(total["calls"], "call"), volume(total["tokens"]),
                                             ", %d of %d sessions with no token data" % (total["unknown"], total["sessions"])
                                             if total["unknown"] else ""))
    return "; ".join(parts) + " (each CLI's own count, never added together; %s)" % VOLUME_NOTE


def tokens_cell(report):
    return volume(report["cost"]["tokens"]) if not report.get("cli") or report["tokens_known"] else "?"


def calls_cell(report):
    return "{:,}".format(report["cost"]["calls"]) if not report.get("cli") or report["calls_known"] else "?"


def merged_cell(report):
    return "?" if report.get("cli") else str(report["merged"])


def share(part, whole):
    return "%.1f %%" % (part * 100.0 / whole) if whole else "-"


def waste_line(team):
    waste = team["waste"]
    if not waste:
        return "none: no wake that changed nothing"
    return "%s: %s tokens (%s of the window) in %s that changed nothing" % (
        tidy(waste["name"]), volume(waste["cost"]["idle_tokens"]), share(waste["cost"]["idle_tokens"], team["tokens"]),
        some(waste["cost"]["idle_wakes"], "scheduled wake"))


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
    if row.get("parent"):
        parts.append("sub of %s" % row["parent"][:8])
    if row["was"]:
        parts.append("was %s" % row["was"][:8])
    if row["also_pids"]:
        parts.append("also pid %s" % ", ".join(str(pid) for pid in row["also_pids"]))
    places = ["%s %s" % place for place in report["places"][:PLACES_SHOWN]]
    more = len(report["places"]) - PLACES_SHOWN
    return ", ".join(parts) + ("; " + ", ".join(places) + (" and %d more" % more if more > 0 else "") if places else "")


def why_line(report, budget):
    return report["why"]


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
    if report.get("cli"):
        return "? (not read from %s)" % report["cli"]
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


def opened_cell(report):
    if report.get("cli"):
        return "?"
    return "%d+%d?" % (report["opened"], report["unchecked"]) if report["unchecked"] else str(report["opened"])


def commits_cell(report):
    return "?" if report["commits"] is None else str(report["commits"])


def delivered_line(report):
    """What the session delivered in the window: PRs, commits, milestones."""
    prs = "PRs %d opened, %d merged" % (report["opened"], report["merged"])
    if report.get("cli"):
        prs = "PRs ? (%s's links are not read)" % report["cli"]
    if report["unchecked"]:
        prs += " (%d not checked)" % report["unchecked"]
    marks = milestone_brief(report, items=True) if report["ms_state"] != "none" else "(no counter for this project)"
    return "%s; commits %s; milestones: %s" % (prs, commits_cell(report), marks)


def activity_line(report):
    did, runs = report["did"], report["runs"]
    parts = []
    if report.get("cli"):
        row, known = report["row"], lambda value: "?" if value is None else "{:,}".format(int(value))
        if runs["ledger"]:
            parts.append("runs: %d passed, %d failed" % (runs["pass"], runs["fail"]))
        return "; ".join(parts + ["calls that write ?", "turns %s" % known(row["turns"]),
                                  "messages from you %s" % known(row["humans"])])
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
    if report.get("cli"):
        window = report["row"]["context_window"]
        spent = "%s, %s tokens" % ("%s calls" % calls_cell(report) if report["calls_known"] else "calls ?",
                                    tokens_cell(report)) if report["tokens_known"] else "no token data"
        return "%s; context %s now%s" % (spent + (" (the window cut by REPORT_TAIL_MB)" if report["cut"] else ""),
                                          context_brief(report), " of %s" % volume(window) if window else "")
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


# ---------- lanes: what each worktree delivered, whoever worked in it ----------

def lane_label(lane):
    """project · worktree folder, or the folder alone when it starts with the project's name."""
    name = lane["name"]
    return name if name.lower().startswith(lane["project"].lower()) else "%s \u00b7 %s" % (lane["project"], name)


def lane_numbers(lane):
    """(commits, PRs opened, PRs merged, runs passed/total) of a lane as text: "?" for what
    was not read, "-" for runs when the project has no ledger."""
    prs, runs = lane["prs"], lane["runs"]
    return ("?" if lane["commits"] is None else str(len(lane["commits"])),
            "?" if prs is None else str(len(prs["opened"])), "?" if prs is None else str(len(prs["merged"])),
            "-" if runs is None else "%d/%d" % (runs["pass"], sum(runs.values())))


def lane_sessions(lane):
    return ", ".join(lane["sessions"]) or "-"


def lanes_line(team):
    """The header's line about lanes: what the lanes with work delivered together, each thing
    once; None when BOARD_PROJECTS names no project."""
    if team["lanes"] is None:
        return None
    total = team["lanes"]["totals"]
    if not total["lanes"]:
        return "no lane with work in the window"
    runs = "%d of %s passed" % (total["pass"], some(total["runs"], "run")) if total["runs_known"] else "runs - (no ledger)"
    return "%s with work: %s%s, %s, %s; lanes without a known session: %d" % (
        some(total["lanes"], "lane"), some(total["commits"], "commit"), "" if total["commits_known"] else " (+?)",
        "PRs %d opened, %d merged" % (total["opened"], total["merged"]) if total["prs_known"] else "PRs ?",
        runs, sum(1 for lane in team["lanes"]["lanes"] if not lane["sessions"]))


def lane_table(team):
    """A row per lane with work: LANE, BRANCH, COMMITS, PRS OPENED, PRS MERGED, RUNS (passed
    of all trials), SESSIONS, within WIDTH columns. Sessions that do not fit their column are
    counted there and named on the lines below the row."""
    rows = [(tidy(lane_label(lane)), tidy(lane["branch"] or "(detached)")) + lane_numbers(lane)
            + (tidy(lane_sessions(lane)), len(lane["sessions"])) for lane in team["lanes"]["lanes"]]
    fixed = sum(width + 2 for _, width in LANE_FIXED)
    label = min(max([len("LANE")] + [columns(row[0]) for row in rows]), LANE_LABEL)
    branch = min(max([len("BRANCH")] + [columns(row[1]) for row in rows]), LANE_BRANCH)
    room = WIDTH - fixed - label - branch - 4
    over = "  ".join([cell("", label), cell("", branch)]
                     + [cell(head.split(" ")[0] if len(head) > width else "", width, True) for head, width in LANE_FIXED])
    under = [head.split(" ", 1)[-1] if len(head) > width else head for head, width in LANE_FIXED]
    out = [over.rstrip(), "  ".join([cell("LANE", label), cell("BRANCH", branch)]
                                    + [cell(head, width, True) for head, (_, width) in zip(under, LANE_FIXED)] + ["SESSIONS"])]
    for row in rows:
        named = columns(row[6]) <= room
        out.append("  ".join([cell(row[0], label), cell(row[1], branch)]
                             + [cell(text, width, True) for text, (_, width) in zip(row[2:6], LANE_FIXED)]
                             + [row[6] if named else clip(some(row[7], "session") + ":", room)]).rstrip())
        out += [] if named else ["    " + line for line in textwrap.wrap(row[6], WIDTH - 4)]
    return out


def lanes_markdown(team):
    out = ["", "| Project | Lane | Branch | Commits | PRs opened | PRs merged | Runs | Sessions |",
           "|:--|:--|:--|--:|--:|--:|--:|:--|"]
    for lane in team["lanes"]["lanes"]:
        out.append("| %s | %s | `%s` | `%s` | `%s` | `%s` | `%s` | %s |" % tuple(
            [tidy(lane["project"]).replace("|", "\\|"), tidy(lane["name"]).replace("|", "\\|"),
             tidy(lane["branch"] or "(detached)")] + list(lane_numbers(lane))
            + [tidy(lane_sessions(lane)).replace("|", "\\|")]))
    return out


def lanes_embed(team):
    """The Discord card of the lanes with work, a line each; None with no lane with work."""
    if team["lanes"] is None or not team["lanes"]["lanes"]:
        return None
    lines = []
    for lane in team["lanes"]["lanes"]:
        commits, opened, merged, runs = lane_numbers(lane)
        lines.append(cut("**%s** `%s` \u00b7 %s commits \u00b7 %s opened \u00b7 %s merged \u00b7 runs %s \u00b7 %s" % (
            lane_label(lane), lane["branch"] or "(detached)", commits, opened, merged, runs,
            lane_sessions(lane) if lane["sessions"] else "no known session"), EMBED_LANE))
    title = "Lanes \u00b7 %d with work" % len(lines)
    more = "and %d more in the full report"
    kept = []
    for line in lines:
        if len("\n".join(kept + [line])) > EMBED_LANES - len(title) - len(more):
            break
        kept.append(line)
    if len(kept) < len(lines):
        kept.append(more % (len(lines) - len(kept)))
    return {"title": title, "description": "\n".join(kept), "color": EMBED_COLOURS["grey"]}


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
    if report["verdict"] in ("waiting on you", "no output", "no evidence"):
        return "amber"
    return "grey" if report["verdict"] in QUIET else "green"


def context_brief(report):
    return volume(report["context"]) if report["context"] is not None else "?"


def table(team, colour):
    """A row per session: SESSION, VERDICT, TOKENS, CALLS, CTX, PRS OPENED, PRS MERGED, COMMITS,
    MILESTONES, the numbers to the right, within WIDTH columns. A name too long for its column
    goes on to the next lines; MILESTONES is what is cut."""
    rows = [(tidy(r["name"]), r["verdict"].upper(), tokens_cell(r), calls_cell(r),
             context_brief(r) + ("!" if r["over"] else ""), opened_cell(r), merged_cell(r), commits_cell(r),
             milestone_brief(r), tone(r)) for r in team["reports"]]
    room = WIDTH - sum(width + 2 for _, width in TABLE_FIXED) - 2      # for the first and the last column
    name = min(max([len("SESSION")] + [columns(row[0]) for row in rows]), room - TABLE_MILESTONES)
    marks = room - name

    def line(cells, paint=""):
        verdict = cell(cells[1], TABLE_FIXED[0][1])
        if paint:
            verdict = paint + verdict + "\033[0m"
        numbers = [cell(text, width, True) for text, (_, width) in zip(cells[2:8], TABLE_FIXED[1:])]
        names = textwrap.wrap(cells[0], name) or [""]
        names = names[:1] + [clip(" ".join(names[1:]), name)] if len(names) > 2 else names
        text = "  ".join([cell(names[0], name), verdict] + numbers + [clip(cells[8], marks)])
        return [text if paint else text.rstrip()] + [rest for rest in names[1:]]

    heads = [head for head, _ in TABLE_FIXED[1:]]
    over = "  ".join([cell("", name), cell("", TABLE_FIXED[0][1])]
                     + [cell(head.split(" ")[0] if len(head) > width else "", width, True) for head, width in TABLE_FIXED[1:]])
    under = [head.split(" ", 1)[-1] if len(head) > width else head for head, width in TABLE_FIXED[1:]]
    return [over.rstrip()] + line(["SESSION", "VERDICT"] + under + ["MILESTONES"])[:1] \
        + [text for row in rows for text in line(row, ANSI[row[9]] if colour else "")]


def as_text(team, colour=False):
    out = [clip("TEAM REPORT   %s   last %gh   %d session(s)" % (stamp(team["now"]), team["hours"], len(team["reports"])), WIDTH)]
    out += ["QUOTA " + quota_line(window, team["now"], WIDTH - len("QUOTA ")) for window in team["quota"]]
    out += field("verdicts", tally(team) or "no session") + field("cost", cost_total(team), 3 if team["others"] else 2)
    out += field("waste", waste_line(team)) + field("context", context_line(team))
    for label, text in milestone_header(team):
        out.append(clip("  %s: %s" % (label, text), WIDTH))
    if lanes_line(team):
        out += field("lanes", lanes_line(team))
    if team["reports"]:
        out += [""] + table(team, colour)
    if team["lanes"] and team["lanes"]["lanes"]:
        out += [""] + lane_table(team)
    for report in team["reports"]:
        out += ["", clip("%s   %s" % (tag(report), tidy(report["name"])), WIDTH)]
        out += field("why", why_line(report, team["budget"])) + field("state", state_line(report))
        out += field("goal", goal_text(report), 3) + field(*said_line(report), most=3)
        if report["needs"]:
            out += field("needs you", report["needs"])
        if report["row"]["link"]:
            out += field("link", report["row"]["link"])
        out += field("delivered", delivered_line(report), 3) + field("activity", activity_line(report))
        out += field("PRs", prs_line(report)) + field("cost", cost_line(report), 3)
        if cap_note(report, team):
            out += field("note", cap_note(report, team))
    if team["notes"]:
        out += [""] + [line for note in team["notes"] for line in field("note", note)]
    return "\n".join(out)


def as_markdown(team):
    out = ["# Team report, %s" % stamp(team["now"]), "",
           "Last %g hours, %d session(s): %s." % (team["hours"], len(team["reports"]), tally(team) or "none"), ""]
    out += ["- Quota: %s" % tidy(quota_line(window, team["now"])) for window in team["quota"]]
    out += ["- Cost: %s" % cost_total(team),
            "- Largest waste: %s" % waste_line(team), "- Context: %s" % context_line(team)]
    out += ["- %s: %s" % (label[0].upper() + label[1:], text) for label, text in milestone_header(team)]
    if lanes_line(team):
        out.append("- Lanes: %s" % lanes_line(team))
    if team["reports"]:
        out += ["", "| Session | Verdict | Tokens | Calls | Ctx | PRs opened | PRs merged | Commits | Milestones |",
                "|:--|:--|--:|--:|--:|--:|--:|--:|:--|"]
    for report in team["reports"]:
        ctx = "`%s%s`" % (context_brief(report), "!" if report["over"] else "")
        out.append("| %s | **%s** | `%s` | `%s` | %s | `%s` | `%s` | `%s` | %s |" % (
            tidy(report["name"]).replace("|", "\\|"), report["verdict"].upper(), tokens_cell(report),
            calls_cell(report), "**%s**" % ctx if report["over"] else ctx, opened_cell(report),
            merged_cell(report), commits_cell(report), milestone_brief(report, "`%d`").replace("|", "\\|")))
    if team["lanes"] and team["lanes"]["lanes"]:
        out += lanes_markdown(team)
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
        out += ["- Delivered: %s" % delivered_line(report), "- Activity: %s" % activity_line(report),
                "- PRs: %s" % ("%d linked" % len(report["prs"]) if report["prs"]
                               else "not read from %s" % report["cli"] if report.get("cli") else "none linked")]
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
    over = sum(1 for report in team["reports"] if report["over"])
    spent = "%s, %s tokens" % (some(team["calls"], "call"), volume(team["tokens"]))
    if team["others"]:
        spent = ", ".join("%s %s tokens" % (cli, volume(total["tokens"]) + ("+?" if total["unknown"] else ""))
                          for cli, total in team["by_cli"].items())
    total = team["lanes"]["totals"] if team["lanes"] else None
    delivered = "; lanes %d: %s, %s opened, %s merged" % (
        total["lanes"], some(total["commits"], "commit"), total["opened"] if total["prs_known"] else "?",
        total["merged"] if total["prs_known"] else "?") if total else ""
    return "team report %s, last %gh: %s, %s; %s%s%s%s" % (
        day(team), team["hours"], some(len(team["reports"]), "session"), spent, tally(team) or "no session", "; context %s" % context_line(team) if over else "",
        delivered, "; quota " + quota if quota else "")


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
        lines.append(re.sub(r" (ok|FAST|RUNAWAY|CRITICAL|STALE)$", r" **\1**", line))
    counts = collections.Counter(report["verdict"] for report in reports)
    lines.append(" \u00b7 ".join(["**%d** %s" % (counts[v], v) for v in VERDICTS if counts[v]]) or "no session")
    if reports:
        lines.append("context: " + re.sub(r"^(\d+)", r"**\1**", context_line(team)))
    lines += ["%s: %s" % (label, re.sub(r"(NOT SUPPLIED|\d+)", r"**\1**", text)) for label, text in milestone_header(team)]
    if lanes_line(team):
        lines.append("lanes: " + re.sub(r"^(\d+)", r"**\1**", lanes_line(team)))
    states = set(window["state"] for window in team["quota"])
    tones = set(tone(report) for report in reports)
    if states & {"critical", "runaway"} or "red" in tones:
        colour = "red"
    else:
        colour = "amber" if "fast" in states or "amber" in tones else "green"
    waste = sum(report["cost"]["idle_tokens"] for report in reports)
    return {"title": "Team report \u00b7 %s \u00b7 last %gh" % (day(team), team["hours"]),
            "description": "\n".join(clip(line, 400) for line in lines),
            "color": EMBED_COLOURS[colour],
            "fields": [embed_field("Sessions", "**%d**" % len(reports)),
                       embed_field("Calls", " \u00b7 ".join("%s **%s**" % (cli, "{:,}".format(total["calls"]))
                                                             for cli, total in team["by_cli"].items())
                                   if team["others"] else "**%s**" % "{:,}".format(team["calls"])),
                       embed_field("Tokens", " \u00b7 ".join("%s **%s**%s" % (cli, volume(total["tokens"]),
                                                                              "+?" if total["unknown"] else "")
                                                              for cli, total in team["by_cli"].items())
                                   if team["others"] else "**%s**" % volume(team["tokens"])),
                       embed_field("Waste", "**%s** \u00b7 %s" % (volume(waste), share(waste, team["tokens"]))
                                   if waste else "none")]}


def session_embed(report):
    did, cost = report["did"], report["cost"]
    about = report["goal"][0] if report["goal"] else report["recap"] or report["last"] or "(no goal stated)"
    context = "**%s%s**" % (context_brief(report), "!" if report["over"] else "")
    if did.peak and did.peak != report["context"]:
        context += " \u00b7 peak %s" % volume(did.peak)
    fields = [embed_field("Verdict", "**%s**" % report["verdict"].upper()),
              embed_field("Tokens", "**%s** \u00b7 %s" % (tokens_cell(report), some(cost["calls"], "call")
                                                           if not report.get("cli") or report["calls_known"] else "calls ?")),
              embed_field("Context", context),
              embed_field("PRs", "**%s** opened \u00b7 **%s** merged" % (opened_cell(report), merged_cell(report))),
              embed_field("Commits", "**%s**" % commits_cell(report)),
              embed_field("Milestones", milestone_brief(report, "**%d**").replace("NOT SUPPLIED", "**NOT SUPPLIED**"))]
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
    lines = ["%s: **%s**" % (cut(report["name"], EMBED_LABEL), tag(report)) for report in folded]
    lines += [cut(report["name"], EMBED_LABEL) + ": " + report["verdict"] for report in quiet]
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
    quiet = [report for report in team["reports"] if report["verdict"] in QUIET]
    busy = [report for report in team["reports"] if report["verdict"] not in QUIET]
    busy.sort(key=lambda r: (EMBED_ORDER.index(r["verdict"]) if r["verdict"] in EMBED_ORDER
                             else len(EMBED_ORDER) + (0 if r["verdict"] == "on track" else 1),
                             -r["cost"]["tokens"], r["name"]))
    embeds = [summary_embed(team)]
    cards = [session_embed(report) for report in busy]
    lane_card = lanes_embed(team)       # always sent, last: its room is kept from the sessions
    most = EMBEDS_MAX - (1 if lane_card else 0)
    room = EMBEDS_CHARS - (embed_chars(lane_card) if lane_card else 0)
    for own in range(min(len(cards), most - 1), -1, -1):
        folded = busy[own:]
        used = sum(embed_chars(embed) for embed in embeds + cards[:own])
        if used > room:
            continue
        if not folded and not quiet:
            embeds += cards[:own]
            break
        last = last_embed(folded, quiet, room - used) if own < most - 1 else None
        if last:
            embeds += cards[:own] + [last]
            break
    return {"embeds": embeds + ([lane_card] if lane_card else []), "allowed_mentions": {"parse": []}}


def as_names(team):
    """A line per session for the names file: id prefix, label, where the label is from, the
    project, and the start of the goal."""
    return "\n".join("\t".join((report["id"][:8], tidy(report["name"]), report["row"]["label_source"], report["row"]["home"],
                                cut(report["goal"][0], NAME_GOAL) if report["goal"] else ""))
                     for report in sorted(team["reports"], key=lambda r: (r["row"]["home"], r["name"])))


def last_human(team):
    """When the human last wrote to any session of the report; None when never in the window."""
    times = [report["did"].last_human for report in team["reports"] if report["did"].last_human is not None]
    return max(times) if times else None


def send(team, away=None):
    """Post the digest through notify.sh: the Discord message as a file, the line on stdin.
    What notify.sh answered, as lines. With away (hours): nothing is sent when the human wrote
    to a session within that long, and at most one such digest goes out per that long."""
    notify = os.environ.get("TEAM_REPORT_NOTIFY") or ""
    if not os.path.isfile(notify):
        return ["team-report: not sent, no notify.sh beside this script"]
    half = "am" if time.localtime(team["now"]).tm_hour < 12 else "pm"
    key = "team-report-%s-%s" % (time.strftime("%Y-%m-%d", time.localtime(team["now"])), half)
    quiet = []
    if away is not None:
        wrote = last_human(team)
        if wrote is not None and team["now"] - wrote < away * 3600:
            return ["team-report: not sent, you wrote to a session %.1f h ago (--if-away %g)"
                    % (max(0.0, team["now"] - wrote) / 3600, away)]
        key, quiet = "team-report-away", ["--quiet-min", str(max(1, int(away * 60) - 5))]
    body = None
    try:
        handle, body = tempfile.mkstemp(prefix="team-report.", suffix=".json")
        with os.fdopen(handle, "w", encoding="utf-8") as f:
            json.dump(as_embeds(team), f)
        done = subprocess.run(["sh", notify, "send", "--kind", "info", "--project", "team", "--key", key] + quiet
                              + ["--discord-json", body, "-"],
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
    if sys.argv[1:2] == ["milestones"]:
        return milestones_main(sys.argv[2:])
    parser = Parser(prog="team-report.sh", allow_abbrev=False,
                    description="For each agent session: its goal, what it has to show, what it cost, and a verdict.")
    parser.add_argument("--hours", type=float, default=24.0, metavar="N", help="the window, back from now (default 24)")
    parser.add_argument("command", nargs="?", choices=("names",),
                        help="names: one line per session (id, label, source, project, goal), for the names file")
    parser.add_argument("--format", choices=("text", "markdown", "digest"), default="text",
                        help="text (default), markdown (the full report), digest (one line; what --send posts)")
    parser.add_argument("--send", action="store_true", help="also post the digest through notify.sh")
    parser.add_argument("--if-away", type=float, metavar="N",
                        help="with --send: only when you wrote to no session in the last N hours, once per N hours")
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
    if opts.if_away is not None and not (opts.send and 0 < opts.if_away <= opts.hours):
        parser.error("--if-away goes with --send and needs a number above 0, at most --hours")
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
        print("\n".join(send(team, opts.if_away)))
    return 0


sys.exit(main())
