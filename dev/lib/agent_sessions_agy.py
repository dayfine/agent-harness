#!/usr/bin/env python3
# harness: reusable
"""agent_sessions_agy.py -- the adapter for Google's Antigravity CLI (agy): its conversations
and its plan's quota as the common record of agent_sessions.py ("other agent CLIs"), for the
board and the team report. Used when BOARD_CLIS names agy. Standard library only.

What Antigravity keeps (checked on agy 1.6.1; not a documented interface, so every field is
read as optional and a surprise costs a field, never the board):
  <BOARD_AGY_DIR>/brain/<conversation id>/.system_generated/logs/transcript_full.jsonl, one
  per conversation. Each line is one step: {step_index, source (USER_EXPLICIT, MODEL, SYSTEM),
  type, status (DONE, RUNNING, ERROR), created_at, content} and by type:
    USER_INPUT        a prompt; source USER_EXPLICIT when the human typed it
    PLANNER_RESPONSE  a model call: model, input_tokens (cached ones NOT included),
                      cache_read_tokens, output_tokens, tool_calls [{name, args}]
    CHECKPOINT        a compaction: the same three counts
    GENERIC           a tool's result;  SYSTEM_MESSAGE, ERROR_MESSAGE
  No line holds the working folder. It is taken from the tool calls: the newest file path
  (args.Path) that lies in a git repository. A conversation that touched no file has none.
Nothing else under the folder is read: never the token file, never the databases.

Quota: `agy usage` prints one line per window, tab-separated: models, "<Window> Limit
Remaining", "N%" or "disabled", the reset time. It is asked at most every BOARD_AGY_USAGE_SEC
seconds (600; 0 never asks) and each answer is kept in <state>/agy-usage.tsv, so the board has
a history to take a pace from. BOARD_AGY_BIN names the program (agy).

sessions(now, window) and quota(now) are the adapter's contract (agent_sessions.py says what
the record and a reading hold). A transcript's last TAIL_BYTES give its state; its lines back
to the window's start (at most REPORT_TAIL_MB from its end) give the window's tokens.
"""
import json, os, re, sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import agent_sessions as shared  # noqa: E402

TAIL_BYTES = 1024 * 1024        # read from a transcript's end for its state, context and goal
HEAD_BYTES = 64 * 1024          # read from its start for when it began
QUOTA_DAYS = 8                  # usage answers kept this long
CREATED = re.compile(rb'"created_at":\s*"([^"]{10,40})"')
CALLS = ("PLANNER_RESPONSE", "CHECKPOINT")
GOAL = re.compile(r"(?mi)^[ \t>*_#-]*Goal:[*_]*[ \t]*(\S.*)$|^/goal[ \t]+(\S.*)$")
WINDOWS = {"five hour": ("5h", 5 * 3600), "weekly": ("week", 7 * 86400), "daily": ("day", 86400)}
ID = re.compile(r"^[0-9A-Za-z][0-9A-Za-z_-]{5,80}$")


def home():
    return os.path.expanduser(shared.setting("BOARD_AGY_DIR", "~/.gemini/antigravity-cli"))


def number(value):
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) and value == value else None


def text(value):
    return value if isinstance(value, str) else ""


def transcripts(since):
    """(conversation id, path, mtime) of each transcript written at or after since, newest first."""
    brain, found = os.path.join(home(), "brain"), []
    try:
        names = os.listdir(brain)
    except OSError:
        return found
    for name in names:
        if not ID.match(name):
            continue
        path = os.path.join(brain, name, ".system_generated", "logs", "transcript_full.jsonl")
        try:
            mtime = os.path.getmtime(path)
        except OSError:
            continue
        if mtime >= since:
            found.append((name, path, mtime))
    return sorted(found, key=lambda item: -item[2])


def parsed(raw):
    try:
        entry = json.loads(raw)
    except ValueError:
        return None
    return entry if isinstance(entry, dict) else None


def read_tail(path, size):
    """The whole lines of a file's last size bytes, and whether its start was left out."""
    with open(path, "rb") as f:
        start = max(0, f.seek(0, os.SEEK_END) - size)
        f.seek(start)
        lines = f.read(size).split(b"\n")
    return (lines[1:] if start else lines), bool(start)


def folder_of(calls):
    """The git repository of the newest file path in these tool calls, else ""."""
    tried = set()
    for call in calls:
        args = call.get("args") if isinstance(call, dict) else None
        path = text(args.get("Path")) if isinstance(args, dict) else ""
        folder = os.path.dirname(path) if os.path.isabs(path) else ""
        if not folder or folder in tried:
            continue
        tried.add(folder)
        if len(tried) > 8:
            break
        if os.path.isdir(folder):
            root = shared.toplevel(folder)
            if root:
                return root
    return ""


def tail_facts(path, mtime):
    """What a conversation's last TAIL_BYTES say: its state and since when, the latest context,
    cwd, goal and last message, and the time of its newest line. busy: its newest step is a
    prompt, a tool call, a tool result or still RUNNING; idle: a model answer with no tool
    call, or an error."""
    facts = {"state": "unknown", "state_since": None, "context": None, "cwd": "", "goal": "",
             "last_message": "", "last_message_time": None, "last_activity": None}
    try:
        lines, _ = read_tail(path, TAIL_BYTES)
    except OSError:
        return facts
    calls = []
    for raw in reversed(lines):
        entry = parsed(raw) if raw.strip() else None
        if entry is None:
            continue
        when, kind = shared.parse_time(entry.get("created_at")), entry.get("type")
        if facts["last_activity"] is None and when is not None:
            facts["last_activity"] = min(mtime, when)
        tools = entry.get("tool_calls") if isinstance(entry.get("tool_calls"), list) else []
        if facts["state"] == "unknown" and kind in ("USER_INPUT", "PLANNER_RESPONSE", "GENERIC", "ERROR_MESSAGE"):
            answered = kind == "PLANNER_RESPONSE" and not tools and entry.get("status") != "RUNNING"
            facts["state"] = "idle" if answered or kind == "ERROR_MESSAGE" else "busy"
            facts["state_since"] = when
        if kind == "PLANNER_RESPONSE":
            sent, cached = number(entry.get("input_tokens")), number(entry.get("cache_read_tokens"))
            if facts["context"] is None and sent is not None:
                facts["context"] = sent + (cached or 0)
            if not facts["last_message"] and not tools and text(entry.get("content")).strip():
                facts["last_message"], facts["last_message_time"] = text(entry.get("content")), when
            calls.extend(tools)
        if kind == "USER_INPUT" and not facts["goal"]:
            found = GOAL.search(text(entry.get("content")))
            if found:
                facts["goal"] = (found.group(1) or found.group(2)).strip(" *_")
    facts["cwd"] = folder_of(calls)
    return facts


def started(path):
    """The time of a transcript's first line, else None."""
    try:
        with open(path, "rb") as f:
            found = CREATED.search(f.read(HEAD_BYTES))
    except OSError:
        return None
    return shared.parse_time(found.group(1).decode("ascii", "replace")) if found else None


def window_tokens(path, start):
    """The tokens of the model calls a conversation made at or after start: {input (cached ones
    included, as the other adapters count), cache_read, cache_write (None: not recorded),
    output, total, calls, cut}, the prompts in the window (turns) and those the human typed
    (humans). tokens is None when the transcript holds no counts at all."""
    cap = shared.int_setting("REPORT_TAIL_MB", 64) * 1024 * 1024
    try:
        lines, cut = read_tail(path, cap)
    except OSError:
        return None, None, None
    tokens = dict.fromkeys(("input", "cache_read", "output", "total", "calls"), 0)
    turns = humans = 0
    seen = False
    for raw in lines:
        if b'"USER_INPUT"' not in raw and b'"input_tokens"' not in raw:
            continue
        entry = parsed(raw)
        if entry is None:
            continue
        when, kind = shared.parse_time(entry.get("created_at")), entry.get("type")
        counted = kind in CALLS and number(entry.get("input_tokens")) is not None
        seen = seen or counted
        if when is None or when < start:
            continue
        if kind == "USER_INPUT":
            turns += 1
            humans += entry.get("source") == "USER_EXPLICIT"
        elif counted:
            sent, cached = entry["input_tokens"], number(entry.get("cache_read_tokens")) or 0
            out = number(entry.get("output_tokens")) or 0
            tokens["input"] += sent + cached
            tokens["cache_read"] += cached
            tokens["output"] += out
            tokens["total"] += sent + cached + out
            tokens["calls"] += 1
    if not seen:
        return None, turns, humans
    tokens.update(cache_write=None, cut=cut)
    return tokens, turns, humans


def sessions(now, window):
    """The common record of every Antigravity conversation whose transcript was written within
    window seconds: cli, id, parent ("": not recorded), cwd (see the module's note), branch,
    started, last_activity, state, state_since, tokens, turns, humans, context, context_window
    (None), goal, title ("") , last_message and last_message_time. [] with no folder."""
    records = []
    for ident, path, mtime in transcripts(now - window):
        facts = tail_facts(path, mtime)
        tokens, turns, humans = window_tokens(path, now - window)
        branch = shared.git(facts["cwd"], "symbolic-ref", "-q", "--short", "HEAD") if facts["cwd"] else ""
        records.append({"cli": "agy", "id": ident, "parent": "", "cwd": facts["cwd"],
                        "branch": text(branch).strip(), "started": started(path),
                        "last_activity": facts["last_activity"] if facts["last_activity"] is not None else mtime,
                        "state": facts["state"], "state_since": facts["state_since"], "tokens": tokens,
                        "turns": turns, "humans": humans, "context": facts["context"],
                        "context_window": None, "goal": facts["goal"], "title": "",
                        "last_message": facts["last_message"],
                        "last_message_time": facts["last_message_time"]})
    return records


def usage_log():
    return os.path.join(shared.STATE_DIR, "agy-usage.tsv")


def plan_name(models):
    """"agy" for the Gemini models' quota, else "agy <the other models, in short>"."""
    short = re.sub(r"[^a-z0-9]+", "-", models.lower()).strip("-")
    short = re.sub(r"-?models?$", "", short)
    return "agy" if short in ("", "gemini") else "agy " + short[:24]


def parse_usage(output, now):
    """The readings in `agy usage`'s output, as rows (epoch, plan, window, length, pct used, resets)."""
    rows = []
    for line in output.splitlines():
        cells = [cell.strip() for cell in line.split("\t")]
        if len(cells) < 4:
            continue
        named = re.match(r"(?i)^(.*?) limit remaining$", cells[1])
        left = re.match(r"^(\d+(?:\.\d+)?)%$", cells[2])
        resets = shared.parse_time(cells[3])
        if not named or not left or resets is None or named.group(1).lower() not in WINDOWS:
            continue
        name, length = WINDOWS[named.group(1).lower()]
        rows.append((now, plan_name(cells[0]), name, length, 100.0 - float(left.group(1)), resets))
    return rows


def ask_usage(now):
    """Ask `agy usage` when the last answer is older than BOARD_AGY_USAGE_SEC; append what it says."""
    every = shared.int_setting("BOARD_AGY_USAGE_SEC", 600)
    path = usage_log()
    try:
        fresh = now - os.path.getmtime(path) < every
    except OSError:
        fresh = False
    if every <= 0 or fresh:
        return
    code, output, _ = shared.run([shared.setting("BOARD_AGY_BIN", "agy"), "usage"], timeout=20)
    rows = parse_usage(output, now) if code == 0 else []
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "a") as f:      # touched even with no rows, so a failing agy is not asked each time
            for row in rows:
                f.write("\t".join("%s" % cell for cell in row) + "\n")
        os.utime(path, None)
    except OSError:
        pass


def quota(now):
    """The plan's usage readings of the last QUOTA_DAYS days: {plan, window, length, epoch, pct,
    resets} per window per answer of `agy usage`."""
    ask_usage(now)
    readings = []
    try:
        with open(usage_log()) as f:
            lines = f.read().splitlines()
    except OSError:
        return readings
    for line in lines:
        cells = line.split("\t")
        if len(cells) != 6:
            continue
        try:
            epoch, length, pct, resets = float(cells[0]), float(cells[3]), float(cells[4]), float(cells[5])
        except ValueError:
            continue
        if now - QUOTA_DAYS * 86400 <= epoch <= now:
            readings.append({"plan": cells[1], "window": cells[2], "length": length, "epoch": epoch,
                             "pct": pct, "resets": resets})
    return readings
