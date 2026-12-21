#!/usr/bin/env python3
# harness: reusable
"""agent_sessions_codex.py -- the adapter for OpenAI's Codex CLI: its sessions and its plan's
quota as the common record of agent_sessions.py ("other agent CLIs"), for the board and the
team report. Used when BOARD_CLIS names codex. Standard library only.

What Codex keeps (checked on codex-cli 0.175.0; not a documented interface, so every field is
read as optional and a surprise costs a field, never the board):
  <BOARD_CODEX_DIR>/sessions/YYYY/MM/DD/rollout-<time>-<id>.jsonl, one per session (a
  subagent has its own). Each line is {"timestamp", "type", "payload"}:
    session_meta   the first line: id, cwd, git {branch, ...}, timestamp, parent_thread_id
                   (a subagent's parent), agent_nickname. A forked session has a second one,
                   its parent's, further down: only the first line is read for it.
    turn_context   cwd and model of a turn
    event_msg      payload.type task_started (turn_attribution.turn_trigger: user, remote_...,
                   queue), task_complete (last_agent_message), turn_aborted, and token_count:
                   info {total_token_usage, last_token_usage, model_context_window} (info may
                   be null) and rate_limits {limit_id, primary, secondary}, each window
                   {used_percent, window_minutes, resets_at} or null
    response_item  payload.type message with role user: the prompts (read for a Goal: line)
  <BOARD_CODEX_DIR>/session_index.jsonl: {id, thread_name, updated_at} per line, the title.
A usage is {input_tokens (cached ones included), cached_input_tokens, cache_write_input_tokens,
output_tokens (reasoning included), total_tokens}. Nothing else under the folder is read: never
auth.json, never the databases.

sessions(now, window) and quota(now) are the adapter's contract (agent_sessions.py says what
the record and a reading hold). Files can reach hundreds of megabytes: a session's first line,
its last TAIL_BYTES and, for the tokens of the window, the lines back to the window's start
(at most REPORT_TAIL_MB) are read.
"""
import json, os, re, sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import agent_sessions as shared  # noqa: E402

TAIL_BYTES = 1024 * 1024        # read from a session's end for its state, context and goal
HEAD_BYTES = 1024 * 1024        # a first line longer than this is not parsed
QUOTA_TAIL = 2 * 1024 * 1024    # read from a session's end for its quota readings
QUOTA_DAYS = 8                  # sessions written this far back give quota readings
TOKEN_LINES = re.compile(rb'"(?:token_count|task_started)"')
# The lines of a tail worth parsing: by the start of the line, where the record's type is.
TAIL_LINES = re.compile(rb'"type":\s*"(?:event_msg|turn_context)"|"role":\s*"user"')
GOAL = re.compile(r"(?mi)^[ \t>*_#-]*Goal:[*_]*[ \t]*(\S.*)$|^/goal[ \t]+(\S.*)$")
HUMAN_TRIGGERS = ("user", "remote")     # a turn the human started (remote_android, ...)
NAMED = {300: "5h", 1440: "day", 10080: "week"}


def home():
    return os.path.expanduser(shared.setting("BOARD_CODEX_DIR", os.environ.get("CODEX_HOME") or "~/.codex"))


def number(value):
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) and value == value else None


def text(value):
    return value if isinstance(value, str) else ""


def rollouts(since):
    """[(path, mtime)] of every session file written at or after since, newest first."""
    found = []
    for folder, _, names in os.walk(os.path.join(home(), "sessions")):
        for name in names:
            if name.startswith("rollout-") and name.endswith(".jsonl"):
                path = os.path.join(folder, name)
                try:
                    mtime = os.stat(path).st_mtime
                except OSError:
                    continue
                if mtime >= since:
                    found.append((path, mtime))
    return sorted(found, key=lambda item: -item[1])


def parsed(raw):
    try:
        entry = json.loads(raw.decode("utf-8", "replace") if isinstance(raw, bytes) else raw)
    except ValueError:
        return None
    return entry if isinstance(entry, dict) else None


def payload(entry):
    return entry["payload"] if isinstance(entry.get("payload"), dict) else {}


def session_meta(path):
    """The payload of a session file's first line when it is the session_meta; {} otherwise."""
    try:
        with open(path, "rb") as f:
            first = f.readline(HEAD_BYTES)
    except OSError:
        return {}
    entry = parsed(first) if first.endswith(b"\n") else None
    return payload(entry) if entry and entry.get("type") == "session_meta" else {}


def titles():
    """{session id: thread name} from session_index.jsonl, the latest line of an id winning."""
    names = {}
    try:
        with open(os.path.join(home(), "session_index.jsonl"), "rb") as f:
            for raw in f:
                entry = parsed(raw)
                if entry and text(entry.get("id")) and text(entry.get("thread_name")):
                    names[entry["id"]] = entry["thread_name"]
    except OSError:
        pass
    return names


def usage(info, key):
    """A usage of a token_count's info as the record's token counts; None when there is none."""
    found = info.get(key) if isinstance(info, dict) else None
    if not isinstance(found, dict):
        return None
    get = lambda name: number(found.get(name))
    tokens = {"input": None, "cache_read": get("cached_input_tokens"), "cache_write": get("cache_write_input_tokens"),
              "output": get("output_tokens"), "total": get("total_tokens")}
    if get("input_tokens") is not None:
        tokens["input"] = max(0, get("input_tokens") - (tokens["cache_read"] or 0))
    if tokens["total"] is None and get("input_tokens") is not None and tokens["output"] is not None:
        tokens["total"] = get("input_tokens") + tokens["output"]
    return tokens


def tail_facts(path, mtime):
    """What a session's last TAIL_BYTES say: its state and since when, the latest context, the
    model's window, cwd, goal and last message, and the time of its newest line."""
    facts = {"state": "unknown", "state_since": None, "context": None, "context_window": None, "cwd": "",
             "goal": "", "last_message": "", "last_message_time": None, "last_activity": None}
    try:
        with open(path, "rb") as f:
            start = max(0, f.seek(0, os.SEEK_END) - TAIL_BYTES)
            f.seek(start)
            lines = f.read(TAIL_BYTES).split(b"\n")
    except OSError:
        return facts
    lines = lines[1:] if start else lines
    for raw in reversed(lines):
        stamp = shared.TIMESTAMP.search(raw[:200]) if facts["last_activity"] is None else None
        if stamp and shared.parse_time(stamp.group(1).decode("ascii")) is not None:
            facts["last_activity"] = min(mtime, shared.parse_time(stamp.group(1).decode("ascii")))
        if not TAIL_LINES.search(raw[:300]):
            continue
        entry = parsed(raw)
        if entry is None:
            continue
        when = shared.parse_time(entry.get("timestamp"))
        kind, body = entry.get("type"), payload(entry)
        event = body.get("type")
        if kind == "event_msg" and event in ("task_started", "task_complete", "turn_aborted") \
                and facts["state_since"] is None:
            facts["state"], facts["state_since"] = ("busy" if event == "task_started" else "idle"), when
            if facts["context_window"] is None:
                facts["context_window"] = number(body.get("model_context_window"))
        if kind == "event_msg" and event == "task_complete" and not facts["last_message"]:
            facts["last_message"], facts["last_message_time"] = text(body.get("last_agent_message")), when
        if kind == "event_msg" and event == "token_count" and facts["context"] is None \
                and isinstance(body.get("info"), dict):
            last = usage(body["info"], "last_token_usage")
            if last and last["input"] is not None:
                facts["context"] = last["input"] + (last["cache_read"] or 0)
            facts["context_window"] = number(body["info"].get("model_context_window")) or facts["context_window"]
        if kind == "turn_context" and not facts["cwd"]:
            facts["cwd"] = text(body.get("cwd"))
        if kind == "response_item" and event == "message" and body.get("role") == "user" and not facts["goal"]:
            said = "\n".join(text(part.get("text")) for part in body.get("content") or [] if isinstance(part, dict))
            found = GOAL.search(said)
            if found:
                facts["goal"] = (found.group(1) or found.group(2)).strip(" *_")
    return facts


def window_tokens(path, start):
    """The tokens of the calls a session made at or after start: {input, cache_read,
    cache_write, output, total, calls, cut} and how many turns the human started (humans) and
    turns in all; tokens is None when the session's file holds no token counts at all."""
    cap = shared.int_setting("REPORT_TAIL_MB", 64) * 1024 * 1024
    try:
        offset, cut = shared.window_start(path, start, cap)
        before, totals, calls, turns, humans, seen = None, [], 0, 0, 0, False
        for when, entry in shared.entries_from(path, offset, 0, TOKEN_LINES):
            body = payload(entry)
            if body.get("type") == "task_started":
                if when is not None and when >= start:
                    turns += 1
                    trigger = text((body.get("turn_attribution") or {}).get("turn_trigger")
                                   if isinstance(body.get("turn_attribution"), dict) else "")
                    humans += trigger.startswith(HUMAN_TRIGGERS)
                continue
            if body.get("type") != "token_count" or not isinstance(body.get("info"), dict):
                continue
            total = usage(body["info"], "total_token_usage")
            if total is None:
                continue
            seen = True
            if when is None or when < start:
                before = total
            else:
                totals.append(total)
    except OSError:
        return None, None, None
    if not seen:
        return None, turns, humans
    tokens = dict.fromkeys(("input", "cache_read", "cache_write", "output", "total"), 0)
    known = set()
    previous = before
    if previous is None and offset and totals:
        previous = totals.pop(0)    # the file reaches back before the window: its count so far is no call of it
    for total in totals:
        grew = False
        for key in tokens:
            if total[key] is None:
                continue
            known.add(key)
            base = previous[key] if previous and previous[key] is not None and previous[key] <= total[key] else 0
            grew = grew or total[key] > base
            tokens[key] += total[key] - base
        calls += grew
        previous = total
    for key in ("input", "cache_read", "cache_write", "output", "total"):
        if key not in known and totals:
            tokens[key] = None
    tokens.update(calls=calls, cut=cut)
    return tokens, turns, humans


def sessions(now, window):
    """The common record of every Codex session whose file was written within window seconds:
    cli, id, parent, cwd, branch, started, last_activity, state (busy: a task started and not
    yet complete; idle: its last task completed or was aborted; unknown: no task in its tail),
    state_since, tokens (over the window, None when the file has no token counts), turns and
    humans (turns started in the window, and those the human started), context, context_window,
    goal, title, last_message and last_message_time. [] with no Codex folder."""
    records, names = [], None
    for path, mtime in rollouts(now - window):
        meta = session_meta(path)
        found = re.search(r"([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.jsonl$", path)
        ident = text(meta.get("id")) or (found.group(1) if found else os.path.basename(path)[:-len(".jsonl")])
        facts = tail_facts(path, mtime)
        tokens, turns, humans = window_tokens(path, now - window)
        git = meta.get("git") if isinstance(meta.get("git"), dict) else {}
        cwd = facts["cwd"] or text(meta.get("cwd"))
        if names is None:
            names = titles()
        record = {"cli": "codex", "id": ident, "parent": text(meta.get("parent_thread_id")), "cwd": cwd,
                  "branch": text(git.get("branch")) if cwd == text(meta.get("cwd")) else "",
                  "started": shared.parse_time(meta.get("timestamp")),
                  "last_activity": facts["last_activity"] if facts["last_activity"] is not None else mtime,
                  "state": facts["state"], "state_since": facts["state_since"], "tokens": tokens,
                  "turns": turns, "humans": humans, "context": facts["context"],
                  "context_window": facts["context_window"], "goal": facts["goal"],
                  "title": names.get(ident) or text(meta.get("agent_nickname")),
                  "last_message": facts["last_message"], "last_message_time": facts["last_message_time"]}
        records.append(record)
    return records


def window_name(minutes):
    if minutes in NAMED:
        return NAMED[minutes]
    return "%gh" % (minutes / 60.0) if minutes < 1440 else "%gd" % (minutes / 1440.0)


def quota(now):
    """The plan's usage readings in the sessions written in the last QUOTA_DAYS days: one per
    window of each rate_limits record, {plan, window, length, epoch, pct, resets}. The plan is
    "codex" for the limit id codex, else "codex <limit id>"."""
    readings = []
    for path, _ in rollouts(now - QUOTA_DAYS * 86400):
        try:
            with open(path, "rb") as f:
                start = max(0, f.seek(0, os.SEEK_END) - QUOTA_TAIL)
                f.seek(start)
                lines = f.read(QUOTA_TAIL).split(b"\n")
        except OSError:
            continue
        for raw in lines[1:] if start else lines:
            if b'"rate_limits"' not in raw:
                continue
            entry = parsed(raw)
            limits = payload(entry).get("rate_limits") if entry else None
            when = shared.parse_time(entry.get("timestamp")) if entry else None
            if not isinstance(limits, dict) or when is None or when > now:
                continue
            limit = re.sub(r"[^A-Za-z0-9_-]+", "", text(limits.get("limit_id")))[:20]
            plan = "codex" if limit in ("", "codex") else "codex " + limit
            for slot in ("primary", "secondary"):
                window = limits.get(slot)
                if not isinstance(window, dict):
                    continue
                minutes, pct, resets = (number(window.get(key)) for key in ("window_minutes", "used_percent", "resets_at"))
                if minutes and minutes > 0 and pct is not None and resets is not None:
                    readings.append({"plan": plan, "window": window_name(minutes), "length": minutes * 60,
                                     "epoch": when, "pct": pct, "resets": resets})
    return readings
