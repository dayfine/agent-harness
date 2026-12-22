#!/usr/bin/env python3
# harness: reusable
"""agent_sessions.py -- the one reader of the agent CLI's session files, for the scripts that
show the human where things stand: status_board.py and team_report.py import it.

The config is read by dev/lib/agent-sessions.sh (agent_sessions_conf), which the .sh entry
points source before they run their .py. Standard library only. A program that imports it
sets agent_sessions.PROG, the name its messages start with. The module holds what both need,
once:
  settings   setting, int_setting, usage_error, Parser, project_roots, session_dirs
  text       clean, columns, clip, cell, age, parse_time, since
  commands   run, git, read_tsv
  ledger     main_worktree, scarce_conf, scarce_settings, ledger_path: where
             dev/lib/scarce-run.sh keeps a project's config and ledger
  quota      quota_windows: the plan's week and 5-hour windows from the quota log, each
             with its pace, its projected end and a state; quota_line, quota_brief,
             quota_paces: the same window in words
  sessions   live_registry, session_files, session_row, subagent_row, running_sessions:
             the live registry and the last 256 KB of each transcript;
             resolve_registry: the session a live process is in now, when its entry
             kept an old id (after a clear, a resume or a hand-over); toplevel,
             repo_name: the project a session works in;
             label_rows: the label each session is shown under (a names file, a
             "Name: ..." line the human typed, else its title), with its project;
             window_start, entries_from: the lines of a transcript written since a
             moment, read from its end with a byte cap
  other CLIs board_clis, other_clis, reads_claude: the CLIs BOARD_CLIS lists; adapter_rows,
             record_row, nest_rows, cli_labels: their sessions as the board's rows;
             plan_windows: every plan's quota windows (see "other agent CLIs" below)

The board's variables (dev/status-board.conf.example says what each is for):
  BOARD_PROJECTS BOARD_SESSION_WINDOW_MIN BOARD_CONTEXT_BUDGET BOARD_TRANSCRIPTS_DIR
  BOARD_SESSIONS_DIR BOARD_ATTENTION_FILE BOARD_PR_AUTHOR BOARD_GH_CACHE_SEC BOARD_HANDOFF_GLOB
  BOARD_QUOTA_LOG BOARD_QUOTA_CRITICAL_HOURS BOARD_QUOTA_CRITICAL_PCT BOARD_CLIS
  BOARD_CODEX_DIR BOARD_CONTEXT_BUDGET_<CLI>
and REPORT_NAMES_FILE, the file that gives sessions their names (see "session names" below).

The registry and transcript formats are not a documented interface and may change: every
field is read as optional.
"""
import argparse, collections, glob, importlib, json, os, re, shutil, signal, subprocess, sys, time, unicodedata
from datetime import datetime, timezone

PROG = "agent-sessions"     # the caller sets its own name
USAGE_ERROR = 4

HOME = os.path.expanduser("~")
STATE_DIR = os.path.join(os.environ.get("XDG_STATE_HOME") or os.path.join(HOME, ".local", "state"),
                         "agent-harness")
GH = os.environ.get("GH") or "gh"


# ---------- settings ----------

def usage_error(message):
    sys.stderr.write("%s: %s\n" % (PROG, message))
    sys.exit(USAGE_ERROR)


class Parser(argparse.ArgumentParser):
    def error(self, message):
        self.print_usage(sys.stderr)
        usage_error(message)


def setting(name, default):
    value = os.environ.get(name, "")
    return value if value.strip() else default


def int_setting(name, default):
    try:
        return int(setting(name, str(default)))
    except ValueError:
        usage_error("%s must be a whole number" % name)


def project_roots():
    roots = []
    for line in os.environ.get("BOARD_PROJECTS", "").splitlines():
        root = os.path.expanduser(line.strip())
        if root and not root.startswith("#") and root not in roots:
            roots.append(root)
    return roots or [os.environ.get("STATUS_BOARD_SELF_ROOT") or os.getcwd()]


def session_dirs():
    """(transcripts folder, live registry folder) of the agent CLI, as the config names them."""
    claude_home = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(HOME, ".claude")
    return (setting("BOARD_TRANSCRIPTS_DIR", os.path.join(claude_home, "projects")),
            setting("BOARD_SESSIONS_DIR", os.path.join(claude_home, "sessions")))


# ---------- text ----------

def clean(text):
    """One line with no control characters: nothing read from a file or GitHub moves the cursor."""
    return "".join(" " if ord(c) < 32 or ord(c) == 127 else c for c in str(text))


def columns(text):
    return sum(0 if unicodedata.combining(c) else 2 if unicodedata.east_asian_width(c) in "WF" else 1
               for c in text)


def clip(text, width):
    text = clean(text)
    if columns(text) <= width:
        return text
    out, used = [], 0
    for c in text:
        w = columns(c)
        if used + w > width - 2:
            break
        out.append(c)
        used += w
    return "".join(out) + ".."


def cell(text, width, right=False):
    text = clip(text, width)
    fill = " " * (width - columns(text))
    return fill + text if right else text + fill


def age(seconds):
    if seconds is None:
        return "?"
    s = max(0, int(seconds))
    if s < 60:
        return "%ds" % s
    if s < 3600:
        return "%dm" % (s // 60)
    if s < 86400:
        return "%dh%02dm" % (s // 3600, s % 3600 // 60)
    return "%dd%02dh" % (s // 86400, s % 86400 // 3600)


def parse_time(text):
    """Epoch seconds from an ISO-8601 time or an epoch number; None when it is neither."""
    text = (text or "").strip() if isinstance(text, str) else ""
    if not text:
        return None
    if re.fullmatch(r"\d{9,11}", text):
        return float(text)
    try:
        moment = datetime.fromisoformat(text[:-1] + "+00:00" if text.endswith("Z") else text)
    except ValueError:
        return None
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=timezone.utc)
    return moment.timestamp()


def since(now, text):
    then = parse_time(text)
    return None if then is None else now - then


# ---------- commands and files ----------

def run(cmd, cwd=None, timeout=15):
    """(exit code, stdout, stderr); the code is None when the command could not run or timed out."""
    try:
        done = subprocess.run(cmd, cwd=cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, timeout=timeout)
    except subprocess.TimeoutExpired:
        return None, "", "timed out"
    except OSError as error:
        return None, "", error.strerror or "could not run"
    return done.returncode, done.stdout.decode("utf-8", "replace"), done.stderr.decode("utf-8", "replace")


def git(root, *args):
    if not shutil.which("git"):
        return None
    code, out, _ = run(["git", "-C", root] + list(args))
    return out.strip() if code == 0 else None


def read_tsv(path):
    """Rows of a TSV with a header line as dicts; None when there is no such file."""
    rows, header = [], None
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                cells = line.rstrip("\n").split("\t")
                if header is None:
                    header = cells
                else:
                    rows.append(dict(zip(header, cells)))
    except OSError:
        return None
    return rows


# ---------- scarce-run ledger ----------
# The functions of this block are the only ones that know where dev/lib/scarce-run.sh keeps its
# config and ledger; keep them in step with that script (_load_conf). What it writes there is
# read by each caller with read_tsv().

def main_worktree(root):
    """The main worktree of root's repository, whose folder names the default ledger and whose
    config a linked worktree falls back to; root itself when it is not in a repository."""
    common = git(root, "rev-parse", "--git-common-dir")
    return os.path.dirname(os.path.abspath(os.path.join(root, common))) if common else root.rstrip("/")


def scarce_conf(root):
    """The config scarce-run.sh reads in this project: the file SCARCE_RUN_CONF names, else
    dev/scarce-run.conf of this worktree, else that of the main worktree. None with no file."""
    named = os.environ.get("SCARCE_RUN_CONF")
    places = [os.path.join(root, named)] if named else \
        [os.path.join(top, "dev", "scarce-run.conf") for top in (root, main_worktree(root))]
    return next((place for place in places if os.path.isfile(place)), None)


PRINT_SETTINGS = r"""SCARCE_REPO_ROOT=$2; . "$1" >/dev/null 2>&1; shift 2
for v in "$@"; do eval "printf '%s\\n' \"\${$v:-}\""; done"""


def scarce_settings(root, names):
    """{name: value} of variables as dev/lib/scarce-run.sh sees them in this project: what its
    config file sets (the file wins over the environment), else the environment, else ""."""
    conf, values = scarce_conf(root), dict((name, os.environ.get(name, "")) for name in names)
    if conf:
        code, out, _ = run(["sh", "-c", PRINT_SETTINGS, "sh", conf, root] + list(names), cwd=root, timeout=5)
        lines = out.split("\n")
        if code == 0 and len(lines) > len(names):
            values = dict((name, lines[i].strip()) for i, name in enumerate(names))
    return values


def ledger_path(root, ledger=None):
    """A project's scarce-run ledger: SCARCE_LEDGER as scarce_settings() gives it (pass it as
    ledger when it is already known), else <state dir>/<main worktree's folder
    name>/scarce-runs.tsv."""
    if ledger is None:
        ledger = scarce_settings(root, ("SCARCE_LEDGER",))["SCARCE_LEDGER"]
    if ledger:
        return os.path.join(root, os.path.expanduser(ledger))
    return os.path.join(STATE_DIR, os.path.basename(main_worktree(root)), "scarce-runs.tsv")


# ---------- plan quota ----------
# The plan's two usage windows, read from the log a status line script appends to, about one
# row a minute while a session is open. A TSV with the header
#   epoch  five_hour_pct  five_hour_resets  seven_day_pct  seven_day_resets
# Percentages are 0-100, reset times are epoch seconds, and any field may be empty.
# quota_windows() is the one place that turns the log into a pace and a state; quota_line(),
# quota_brief() and quota_paces() are its words on the board, in the report and in an alert.

QUOTA_WINDOWS = (("week", "seven_day", 7 * 86400), ("5h", "five_hour", 5 * 3600))
QUOTA_TAIL = 64 * 1024      # bytes read from the log's end: about a day of rows
QUOTA_STALE = 30 * 60       # a newest reading older than this is shown with its age, not projected
QUOTA_RECENT = 3600         # the recent pace is over the rows of the hour before the newest
QUOTA_SPAN = 600            # a pace needs this much time behind it: two rows this far apart for the
                            # recent one, a reading this long after the window's start for the other
QUOTA_COVER = 0.8           # the share of the runaway stretch the log must cover for its pace to count
QUOTA_SAME_RESET = 60       # reset times this close are one window
QUOTA_MARK = {"ok": "ok", "fast": "FAST", "runaway": "RUNAWAY", "critical": "CRITICAL", "stale": "STALE"}


def quota_number(text):
    try:
        value = float(text)
    except (TypeError, ValueError):
        return None
    return value if value == value and abs(value) != float("inf") else None


def quota_rows(path, now):
    """The log's last rows up to now, oldest first, as {column: number or None}; [] with no log."""
    try:
        with open(path, "rb") as f:
            header = [name.strip() for name in f.readline().decode("utf-8-sig", "replace").split("\t")]
            f.seek(max(0, f.seek(0, os.SEEK_END) - QUOTA_TAIL))
            f.readline()    # the header, or the rest of a row that the seek cut
            lines = f.read().decode("utf-8", "replace").splitlines()
    except OSError:
        return []
    rows = [dict(zip(header, (quota_number(value) for value in line.split("\t")))) for line in lines]
    return sorted((row for row in rows if row.get("epoch") is not None and row["epoch"] <= now),
                  key=lambda row: row["epoch"])


def quota_window(name, kind, length, rows, now, critical_hours, critical_pct, runaway_x=4, runaway_hours=3):
    """One window from its readings; quota_windows() says what the keys are. Several sessions
    write the log, each the reading of its own last call, so an idle one writes an old, lower
    percentage between fresh rows. Inside one window the percentage only rises: the window is
    the one with the latest reset time, a row of it counts as the highest reading up to it, and
    used is the highest of all. How fresh the reading is comes from the newest row's time."""
    points = [(row["epoch"], row[kind + "_pct"], row[kind + "_resets"]) for row in rows
              if row.get(kind + "_pct") is not None and row.get(kind + "_resets") is not None]
    window = {"name": name, "state": "unknown", "length": length}
    if not points:
        return window
    read, resets, inside = points[-1][0], max(p[2] for p in points), []
    for when, pct, reset in points:
        if abs(reset - resets) <= QUOTA_SAME_RESET:
            inside.append((when, max(pct, inside[-1][1] if inside else pct)))
    used = inside[-1][1]
    start = resets - length
    window.update(used=used, resets=resets, start=start, read=read, age=now - read, reset=resets <= now,
                  elapsed=min(1.0, max(0.0, (now - start) / length)), pace=None, recent=None, end=None,
                  recent_end=None, out=None, by="window", sustained=None, sustained_hours=None)
    if window["reset"]:
        window.update(state="ok", last=used, used=0.0)
        return window
    if now - read > QUOTA_STALE:
        window["state"] = "stale"
        return window
    if read - start >= QUOTA_SPAN:
        window["pace"] = used / ((read - start) / 3600.0)
    # The recent pace is measured inside this window only: a row from before a reset is left out.
    first = next((p for p in inside if p[0] >= read - QUOTA_RECENT), None)
    if first and read - first[0] >= QUOTA_SPAN:
        window["recent"] = max(0.0, used - first[1]) / ((read - first[0]) / 3600.0)
    # A runaway is judged over a longer stretch than the last hour: the readings are whole
    # percents, so one hour holds one to four steps and its pace is off by about a point. The
    # stretch is runaway_hours, at most half the window, and the log must cover most of it.
    span = min(runaway_hours * 3600.0, length / 2.0)
    back = next((p for p in inside if p[0] >= read - span), None)
    if back and read - back[0] >= QUOTA_COVER * span:
        window["sustained"] = max(0.0, used - back[1]) / ((read - back[0]) / 3600.0)
        window["sustained_hours"] = span / 3600.0
    for pace, end in (("pace", "end"), ("recent", "recent_end")):
        if window[pace]:
            window[end] = read + max(0.0, 100.0 - used) / window[pace] * 3600.0
    early = sorted((window[end], by) for end, by in (("end", "window"), ("recent_end", "recent"))
                   if window[end] is not None and window[end] < resets)
    if used >= critical_pct or (early and early[0][0] - now <= critical_hours * 3600):
        window["state"] = "critical"
        if early:
            window["out"], window["by"] = early[0]
    elif window["sustained"] is not None and window["sustained"] >= runaway_x * 100.0 / (length / 3600.0) and early:
        window["state"] = "runaway"
        window["out"], window["by"] = early[0]
    elif window["end"] is not None and window["end"] < resets:
        window["state"], window["out"] = "fast", window["end"]
    else:
        window["state"] = "ok"
    return window


def quota_windows(now):
    """The plan's windows, the week first, each a dict with name, length (seconds) and state:
      unknown   no log, or no row with this window's percentage and reset time: no other key
      stale     the newest reading is older than QUOTA_STALE: the reading, no pace
      ok        at the pace of the whole window so far, 100% comes at or after the reset; also a
                window whose reset time has passed (reset is True, used is 0, last is what the
                reading said)
      fast      at that pace, 100% comes before the reset
      runaway   the pace over the last BOARD_QUOTA_RUNAWAY_HOURS (3, at most half the window) is
                at least BOARD_QUOTA_RUNAWAY_X (4) times the even pace (100% over the window's
                length), and 100% comes before the reset at the window's or the last hour's
                pace; it ranks between fast and critical. One fast hour is not enough: the
                readings are whole percents, so an hour's pace is off by about a point
      critical  100% comes within BOARD_QUOTA_CRITICAL_HOURS (12) and before the reset, at
                that pace or at the last hour's; or used is at or above BOARD_QUOTA_CRITICAL_PCT (90)
    With a reading: used (percent, the highest reading of the window), resets and start (epoch; start is resets - length), read
    (when the newest row was logged) and age, elapsed (the share of the window that has passed,
    0-1), pace and recent (percent per hour over the whole window so far, and over the rows of
    the last hour; each needs QUOTA_SPAN behind it and is None before that), end and
    recent_end (when 100% comes at each pace; None when never), and out with by: the projected
    end that decides the state when it is before the reset, and the pace it comes from
    (window or recent)."""
    path = os.path.expanduser(setting("BOARD_QUOTA_LOG", os.path.join(STATE_DIR, "quota-log.tsv")))
    rows = quota_rows(path, now)
    return [quota_window(name, kind, length, rows, now, *quota_settings()) for name, kind, length in QUOTA_WINDOWS]


def quota_settings():
    """(critical hours, critical percent, runaway times, runaway hours): the rule of every plan."""
    return (int_setting("BOARD_QUOTA_CRITICAL_HOURS", 12), int_setting("BOARD_QUOTA_CRITICAL_PCT", 90),
            int_setting("BOARD_QUOTA_RUNAWAY_X", 4), int_setting("BOARD_QUOTA_RUNAWAY_HOURS", 3))


def about(seconds):
    """A projected span, no finer than it is known: 45m, 3h20m, 22h, 6d."""
    s = max(0, int(seconds))
    if s < 3600:
        return "%dm" % (s // 60)
    if s < 10 * 3600:
        return "%dh%02dm" % (s // 3600, s % 3600 // 60)
    return "%dh" % (s / 3600.0 + 0.5) if s < 2 * 86400 else "%dd" % (s / 86400.0 + 0.5)


def percent(value):
    return ("%.1f" % value).rstrip("0").rstrip(".") + "%"


def quota_paces(window):
    """The paces that are known, the one behind the projection first: 'pace 2.5%/h', 'last hour 4.0%/h'."""
    order = (("pace", "pace"), ("last hour", "recent"))
    if window["by"] == "recent":
        order = (("last hour", "recent"), ("window", "pace"))
    paces = ["%s %s%%/h" % (label, ("%.1f" if window[key] < 10 else "%.0f") % window[key])
             for label, key in order if window[key] is not None]
    hours = window.get("sustained_hours")
    if window["state"] == "runaway" and hours and hours * 3600 != QUOTA_RECENT:
        paces.append("last %gh %s%%/h" % (hours, ("%.1f" if window["sustained"] < 10 else "%.0f") % window["sustained"]))
    return paces


def quota_outlook(window, now):
    left = about(window["resets"] - now)
    if window["used"] >= 100:
        return "used up, resets in %s" % left
    if window["out"] is None:
        known = window["pace"] is not None or window["recent"] is not None
        return ("lasts to the reset in %s" if known else "no pace yet, resets in %s") % left
    return "out in ~%s, %s before reset" % (about(window["out"] - now), about(window["resets"] - window["out"]))


def quota_line(window, now, room=1000):
    """One window as one line with its state last, for example
    'week 21% used, 5% elapsed, pace 2.5%/h (last hour 4.0%/h): out in ~32h, 5d before reset  FAST'.
    The second pace is left out when the line would be wider than room. None with no reading."""
    if window["state"] == "unknown":
        return None
    name = window["name"]
    if window["reset"]:
        return "%s 0%% used: the window reset %s ago, no reading since (last %s, %s ago)" % (
            name, age(now - window["resets"]), percent(window["last"]), age(window["age"]))
    if window["state"] == "stale":
        return "%s %s used %s ago, no newer reading  STALE" % (name, percent(window["used"]), age(window["age"]))
    paces = quota_paces(window)
    head = "%s %s used, %d%% elapsed%s" % (name, percent(window["used"]), 100 * window["elapsed"] + 0.5,
                                         ", " + paces[0] if paces else "")
    tail = ": %s  %s" % (quota_outlook(window, now), QUOTA_MARK[window["state"]])
    line = head + (" (%s)" % paces[1] if len(paces) > 1 else "") + tail
    return line if columns(line) <= room else head + tail


def quota_brief(window, now):
    """A fast, runaway or critical window in a few words: 'week FAST: 21% used, out in ~32h, 5d before reset'."""
    return "%s %s: %s used, %s" % (window["name"], QUOTA_MARK[window["state"]], percent(window["used"]),
                                   quota_outlook(window, now))


# ---------- sessions ----------
# Everything that reads Claude Code's session files is in this block and uses only the standard
# library and git(). running_sessions() is the board's entry point and returns plain dicts; a
# per-session report takes session_files(), live_registry() and session_row() for the same
# rows, and window_start() with entries_from() for what a session did since a moment. Neither
# format is documented: read every field as optional.
#   transcripts  <dir>/<project>/<session>.jsonl, and a session's subagents in
#                <dir>/<project>/<session>/subagents/agent-<id>.jsonl (+ agent-<id>.meta.json)
#   registry     <dir>/<pid>.json, one per running session: pid, sessionId, cwd, name, kind,
#                status (busy, idle, shell), statusUpdatedAt and startedAt in epoch milliseconds,
#                bridgeSessionId when Remote Control is on; data may follow the JSON object

TAIL_BYTES = 256 * 1024     # how much of a transcript's end is read
STALE_AFTER = 3600          # a busy session with no write for this long is marked STALE
USAGE_KEYS = ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens")
# What is wanted from a transcript, and the bytes a line must hold to be worth parsing for it.
WANTED = {"cwd": b'"cwd"', "branch": b'"gitBranch"', "context": b'"usage"', "custom_title": b'"customTitle"',
          "ai_title": b'"aiTitle"', "agent_name": b'"agentName"', "recap": b'"away_summary"',
          "pr": b'"pr-link"', "pending": b'"turn_duration"'}


# A session with Remote Control on has a bridgeSessionId in its registry entry; its page:
REMOTE_PAGE = "https://claude.ai/code/"
REMOTE_ID = re.compile(r"^session_[A-Za-z0-9]+$")


def tail_lines(path):
    """The lines in the last TAIL_BYTES of a file, newest first. Transcripts reach hundreds of
    megabytes, so the whole file is never read."""
    with open(path, "rb") as f:
        start = max(0, f.seek(0, os.SEEK_END) - TAIL_BYTES)
        f.seek(start)
        lines = f.read(TAIL_BYTES).split(b"\n")
    return reversed(lines[1:] if start else lines)


def transcript_facts(path):
    """The latest value of each WANTED fact in a transcript's tail; None for one not found.
    context is input + cache read + cache creation tokens of the latest assistant line with usage.
    (A user line with isMeta true is a scheduled or injected prompt, not the human.)"""
    facts = dict.fromkeys(WANTED)
    try:
        lines = list(tail_lines(path))
    except OSError:
        return facts
    for raw in lines:
        if not any(facts[fact] is None and marker in raw for fact, marker in WANTED.items()):
            continue
        try:
            entry = json.loads(raw.decode("utf-8", "replace"))
        except ValueError:
            continue
        if not isinstance(entry, dict):
            continue
        kind, subtype = entry.get("type"), entry.get("subtype")
        for fact, key in (("cwd", "cwd"), ("branch", "gitBranch"), ("custom_title", "customTitle"),
                          ("ai_title", "aiTitle"), ("agent_name", "agentName")):
            if facts[fact] is None and isinstance(entry.get(key), str):
                facts[fact] = entry[key]
        message = entry.get("message")
        usage = message.get("usage") if isinstance(message, dict) else None
        if facts["context"] is None and kind == "assistant" and isinstance(usage, dict):
            total = sum(v for v in (usage.get(k) for k in USAGE_KEYS) if isinstance(v, (int, float)))
            if total > 0:
                facts["context"] = int(total)
        if facts["recap"] is None and kind == "system" and subtype == "away_summary" \
                and isinstance(entry.get("content"), str):
            facts["recap"] = (entry["content"], parse_time(entry.get("timestamp")))
        if facts["pr"] is None and kind == "pr-link" and isinstance(entry.get("prNumber"), int):
            facts["pr"] = entry["prNumber"]
        if facts["pending"] is None and kind == "system" and subtype == "turn_duration" \
                and isinstance(entry.get("pendingBackgroundAgentCount"), int):
            facts["pending"] = entry["pendingBackgroundAgentCount"]
    return facts


_toplevels = {}


def toplevel(cwd):
    """The root of the git worktree a directory is in; None when it is in none, or is gone."""
    if cwd not in _toplevels:
        _toplevels[cwd] = git(cwd, "rev-parse", "--show-toplevel") if os.path.isdir(cwd) else None
    return _toplevels[cwd]


def repo_name(cwd):
    """The name of the git repo a directory is in, else the directory's own name."""
    if not cwd:
        return "?"
    return os.path.basename((toplevel(cwd) or cwd).rstrip("/")) or "?"


def process_alive(pid):
    try:
        os.kill(pid, 0)
    except PermissionError:
        return True
    except OSError:
        return False
    return True


def registry_entries(sessions_dir):
    """Every registry entry with a pid and a session id, alive or not; None with no folder."""
    try:
        names = os.listdir(sessions_dir)
    except OSError:
        return None
    entries = []
    for name in names:
        if not name.endswith(".json"):
            continue
        try:
            with open(os.path.join(sessions_dir, name), encoding="utf-8", errors="replace") as f:
                entry = json.JSONDecoder().raw_decode(f.read().lstrip())[0]    # data may follow the object
        except (OSError, ValueError):
            continue
        if not isinstance(entry, dict):
            continue
        pid, session = entry.get("pid"), entry.get("sessionId")
        if isinstance(pid, int) and pid > 0 and isinstance(session, str):
            entries.append(entry)
    return entries


def live_registry(sessions_dir):
    """{session id: registry entry} for every entry whose process is alive; None with no folder."""
    entries = registry_entries(sessions_dir)
    if entries is None:
        return None
    return {entry["sessionId"]: entry for entry in entries if process_alive(entry["pid"])}


def registry_named(sessions_dir):
    """The session ids every registry entry names, live or not."""
    return set(entry["sessionId"] for entry in registry_entries(sessions_dir) or [])


# ---------- which session a live process is in ----------
# A registry entry can keep an old sessionId while its process has moved on to another session
# (after a clear, a resume, or a hand-over to a background session). An entry is in doubt when
# its own transcript is missing, was last written more than RESOLVE_SLACK before the entry's
# last update (updatedAt, statusUpdatedAt), or is silent for STALE_AFTER while the entry says
# busy (then (b) takes only a transcript written within STALE_AFTER: one still going). Its
# current session is then, by the first rule that finds one:
#   (a) the session its transcript's continued-in records lead to, followed repeatedly;
#   (b) its successors, followed repeatedly: a transcript in the same project folder whose
#       first derived-from record (in its first HEAD_BYTES) names the session as the one it
#       came from (after a clear, a resume or a fork), and that no registry entry whose
#       process is gone names; of two, the most recently written;
#   (c) the most recently written transcript in the same project folder, with the same cwd,
#       written after the entry's last update and begun after the entry's own transcript's last
#       write (RESOLVE_SLACK allowed), that no other registry entry claims: a live one (after
#       this resolution too) or one whose process is gone (its session has ended).
# A transcript no registry entry names that (b) or (c) gives to two entries goes to neither,
# with a note. Two entries that come to the same session otherwise are one: the one whose kind
# is not the plain terminal (PLAIN_KIND) is kept and the other's pid noted. With nothing found
# the entry stays. A moved entry keeps, in "chain", the sessions it went through (its own
# first), so that a report can read their lines in its window too.

RESOLVE_SLACK = 300         # seconds a registry update may run ahead of its transcript's last write
RESOLVE_HOPS = 10           # continued-in records followed at most
PLAIN_KIND = "interactive"
CONTINUED = b'"continued-in"'
HEAD_BYTES = 64 * 1024      # read from a transcript's start for the cwd it began in


def entry_updated(entry):
    """Epoch seconds of a registry entry's last update; None when it gives none."""
    values = [entry.get(key) for key in ("updatedAt", "statusUpdatedAt")]
    values = [v / 1000.0 for v in values if isinstance(v, (int, float)) and not isinstance(v, bool)]
    return max(values) if values else None


def continued_in(path):
    """The session a transcript says it went on in (its latest continued-in record); None."""
    try:
        lines = list(tail_lines(path))
    except OSError:
        return None
    for raw in lines:
        if CONTINUED not in raw:
            continue
        try:
            entry = json.loads(raw.decode("utf-8", "replace"))
        except ValueError:
            continue
        if isinstance(entry, dict) and entry.get("type") == "continued-in" \
                and isinstance(entry.get("continuedInSessionId"), str) and entry["continuedInSessionId"]:
            return entry["continuedInSessionId"]
    return None


DERIVED = b'"derived-from"'
_derived = {}


def derived_from(path, session):
    """The sessions a transcript says it came from: the ids of its first derived-from record
    in its first HEAD_BYTES other than its own (empty when it has none)."""
    if path not in _derived:
        found = set()
        try:
            with open(path, "rb") as f:
                head = f.read(HEAD_BYTES)
        except OSError:
            head = b""
        for raw in head.split(b"\n") if DERIVED in head else []:
            if DERIVED not in raw:
                continue
            try:
                entry = json.loads(raw.decode("utf-8", "replace"))
            except ValueError:
                continue
            if isinstance(entry, dict) and entry.get("type") == "derived-from" and isinstance(entry.get("sessions"), list):
                found = set(item["id"] for item in entry["sessions"] if isinstance(item, dict)
                            and isinstance(item.get("id"), str) and item["id"] and item["id"] != session)
                break
        _derived[path] = found
    return _derived[path]


def transcript_start(path):
    """(began, cwds): the time of a transcript's first line that has one (None if none in its
    first HEAD_BYTES) and the cwds it began and ends in."""
    found, began = set(), None
    try:
        with open(path, "rb") as f:
            head = f.read(HEAD_BYTES)
    except OSError:
        head = b""
    head = head[:head.rfind(b"\n") + 1] if len(head) == HEAD_BYTES else head
    began = first_time(head)
    for raw in head.split(b"\n"):
        if b'"cwd"' not in raw:
            continue
        try:
            entry = json.loads(raw.decode("utf-8", "replace"))
        except ValueError:
            continue
        if isinstance(entry, dict) and isinstance(entry.get("cwd"), str):
            found.add(entry["cwd"])
            break
    latest = transcript_facts(path)["cwd"]
    if latest:
        found.add(latest)
    return began, found


def project_folder(transcripts, mains, session, cwd):
    """The folder a session's transcripts are in: its own transcript's, else the one the CLI
    names after the cwd."""
    if session in mains:
        return os.path.dirname(mains[session][0])
    return os.path.join(transcripts, re.sub(r"[^A-Za-z0-9]", "-", cwd)) if cwd and transcripts else None


def last_activity(path, mtime):
    """When a transcript last had a line with a time. A live process also appends bookkeeping
    lines with none (bridge-session, cost-state) to the transcript its registry entry names, so
    the file's mtime alone says nothing of where it works."""
    try:
        for raw in tail_lines(path):
            found = TIMESTAMP.search(raw) if b'"timestamp"' in raw else None
            when = parse_time(found.group(1).decode("ascii")) if found else None
            if when is not None:
                return min(mtime, when)
    except OSError:
        pass
    return mtime


def in_doubt(entry, own, now):
    """Why a live entry's session is in doubt: "moved" (no transcript, or none written since the
    entry's last update), "silent" (busy, nothing written for STALE_AFTER); None."""
    if own is None:
        return "moved"
    updated = entry_updated(entry)
    if updated is not None and own[1] + RESOLVE_SLACK < updated:
        return "moved"
    return "silent" if entry.get("status") == "busy" and now - own[1] > STALE_AFTER else None


def resolve_registry(registry, mains, transcripts, now, named=(), notes=None):
    """{session id: registry entry} with each live entry under the session its process is in
    now (see above). A moved entry is a copy with "was" (the id it had), "chain" (the sessions
    it went through, that one first) and "sessionId" the new one; a kept entry that another came
    to has "also_pids". registry may be None. named holds the session ids of every registry
    entry, live or not (registry_named). A transcript two entries would take is said in notes
    (a list), when given."""
    if not registry:
        return registry
    times = {}

    def own(session):
        """(path, last activity) of a session's transcript; None with none."""
        if session in mains and session not in times:
            times[session] = (mains[session][0], last_activity(*mains[session]))
        return times.get(session)

    ended = set(named) - set(registry)
    offered = {}        # session -> (the transcript it would go to, the sessions on the way)
    for session, entry in registry.items():
        if session not in mains or not in_doubt(entry, own(session), now):
            continue
        folder, bar = os.path.dirname(mains[session][0]), own(session)[1] - RESOLVE_SLACK
        later = [(mtime, other) for other, (path, mtime) in mains.items()
                 if other not in ended and mtime > bar and os.path.dirname(path) == folder]
        current, chain = session, [session]
        while len(chain) <= RESOLVE_HOPS:       # rules (a) and (b), a hop at a time
            following = continued_in(mains[current][0])
            if not following or following == current or following not in mains or following in chain:
                children = sorted((mtime, other) for mtime, other in later
                                  if other not in chain and current in derived_from(mains[other][0], other))
                following = children[-1][1] if children else None
            if not following:
                break
            current = following
            chain.append(current)
        if current != session:
            offered[session] = (current, chain[:-1])
    moved, chains = {}, {}
    claimed = set(registry) | set(named) | set(target for target, _ in offered.values())
    doubtful = [s for s, e in registry.items() if s not in offered and in_doubt(e, own(s), now)]
    for session in doubtful:
        entry = registry[session]
        cwd = entry.get("cwd") if isinstance(entry.get("cwd"), str) else ""
        folder = project_folder(transcripts, mains, session, cwd)
        stopped = own(session)[1] - RESOLVE_SLACK if session in mains else None
        after = max(entry_updated(entry) or 0, now - STALE_AFTER if in_doubt(entry, own(session), now) == "silent" else 0,
                    stopped + RESOLVE_SLACK if stopped is not None else 0)
        candidates = sorted(((own(other)[1], other) for other, (path, mtime) in mains.items()
                             if other not in claimed and mtime > after and os.path.dirname(path) == folder),
                            reverse=True)
        for written, other in candidates:
            if written <= after:
                continue
            began, cwds = transcript_start(mains[other][0])
            if cwd and cwd in cwds and (stopped is None or (began is not None and began >= stopped)):
                offered[session] = (other, [session])
                break
    takers = collections.Counter(target for target, _ in offered.values() if target not in registry)
    for session, (target, chain) in sorted(offered.items()):
        if takers[target] > 1:
            if notes is not None and session == min(s for s, (t, _) in offered.items() if t == target):
                notes.append("transcript %s may hold %d live sessions (%s); given to none" % (
                    target[:8], takers[target], ", ".join(s[:8] for s, (t, _) in sorted(offered.items()) if t == target)))
            continue
        moved[session], chains[session] = target, chain
    resolved = {}
    for session, entry in registry.items():
        current = moved.get(session, session)
        if current != session:
            entry = dict(entry, sessionId=current, was=session, chain=chains.get(session, [session]))
            entry.pop("name", None)         # the name was the old session's
        if current in resolved:
            kept, other = resolved[current], entry
            if (kept.get("kind") == PLAIN_KIND) > (other.get("kind") == PLAIN_KIND) \
                    or (kept.get("kind") == PLAIN_KIND) == (other.get("kind") == PLAIN_KIND) and kept.get("was") \
                    and not other.get("was"):     # the plain terminal's last; then the entry that moved
                kept, other = other, kept
            kept = dict(kept, also_pids=kept.get("also_pids", []) + [other.get("pid")] + other.get("also_pids", []))
            if other.get("was") and not kept.get("was"):
                kept["was"] = other["was"]
            entry = kept
        resolved[current] = entry
    return resolved


def session_row(session_id, transcript, entry, now):
    """One session as the board shows it, from its transcript (path, mtime) and registry entry;
    either may be None. link is the session's Remote Control page, "" when it has none. The
    last three fields before it are for the team report. label_rows() adds
    label, label_source and home."""
    facts = transcript_facts(transcript[0]) if transcript else dict.fromkeys(WANTED)
    entry = entry or {}
    text = lambda value: value if isinstance(value, str) else ""
    millis = lambda value: now - value / 1000.0 if isinstance(value, (int, float)) else None
    row = {"id": session_id, "subs": [], "type": "",
           "age": now - transcript[1] if transcript else None,
           "context": facts["context"],
           "project": repo_name(facts["cwd"] or text(entry.get("cwd"))),
           "branch": facts["branch"] or "-",
           "title": text(entry.get("name")) or facts["custom_title"] or facts["ai_title"] or facts["agent_name"]
                    or session_id[:8],
           "status": text(entry.get("status")), "status_age": millis(entry.get("statusUpdatedAt")),
           "kind": text(entry.get("kind")), "pr": facts["pr"], "pending": facts["pending"] or 0,
           "recap": facts["recap"][0] if facts["recap"] else "",
           "recap_age": now - facts["recap"][1] if facts["recap"] and facts["recap"][1] else None,
           "cwd": facts["cwd"] or text(entry.get("cwd")), "up": millis(entry.get("startedAt")),
           "transcript_title": facts["custom_title"] or facts["ai_title"] or ""}
    row["was"] = text(entry.get("was"))
    row["also_pids"] = [pid for pid in entry.get("also_pids") or [] if isinstance(pid, int)]
    bridge = text(entry.get("bridgeSessionId"))
    row["link"] = REMOTE_PAGE + bridge if REMOTE_ID.match(bridge) else ""
    row["stale"] = row["status"] == "busy" and row["age"] is not None and row["age"] > STALE_AFTER
    return row


def subagent_row(path, mtime, now):
    row = session_row(os.path.basename(path)[len("agent-"):-len(".jsonl")], (path, mtime), None, now)
    row["title"] = ""
    try:
        with open(path[:-len(".jsonl")] + ".meta.json", encoding="utf-8", errors="replace") as f:
            meta = json.load(f)
        if isinstance(meta, dict):
            row["type"] = meta["agentType"] if isinstance(meta.get("agentType"), str) else ""
            row["title"] = meta["description"] if isinstance(meta.get("description"), str) else ""
    except (OSError, ValueError):
        pass
    return row


def session_files(transcripts):
    """(mains, subs, found): {session id: (path, mtime)} for every <project>/<session>.jsonl under
    the transcripts folder, and {session id: [(path, mtime)]} for the subagent transcripts of
    each. found is False with no such folder."""
    mains, subs = {}, {}
    try:
        project_dirs = [e.path for e in os.scandir(transcripts) if e.is_dir()]
    except OSError:
        return mains, subs, False
    for project_dir in project_dirs:
        try:
            entries = list(os.scandir(project_dir))
        except OSError:
            continue
        for entry in entries:
            try:
                if entry.name.endswith(".jsonl") and entry.is_file():
                    session, mtime = entry.name[:-len(".jsonl")], entry.stat().st_mtime
                    if session not in mains or mtime > mains[session][1]:
                        mains[session] = (entry.path, mtime)
                elif entry.is_dir():
                    for agent in os.scandir(os.path.join(entry.path, "subagents")):
                        if agent.name.startswith("agent-") and agent.name.endswith(".jsonl"):
                            subs.setdefault(entry.name, []).append((agent.path, agent.stat().st_mtime))
            except OSError:
                continue
    return mains, subs, True


def running_sessions(transcripts, sessions_dir, window, now):
    """(rows, registry found). A row per main session that is alive in the registry, or whose
    transcript (or a subagent's) was written within window seconds; its subagents written within
    the window are in row["subs"]. Most recently written first. rows is None with no transcripts
    folder and no registry."""
    mains, every_sub, found = session_files(transcripts)
    registry = resolve_registry(live_registry(sessions_dir), mains, transcripts, now, registry_named(sessions_dir))
    subs = {}
    for session, files in every_sub.items():
        recent = [(path, mtime) for path, mtime in files if now - mtime <= window]
        if recent:
            subs[session] = recent
    if registry is None and not found:
        return None, False
    shown = set(subs) | set(registry or {}) | {s for s, (_, mtime) in mains.items() if now - mtime <= window}
    rows = []
    for session in shown:
        row = session_row(session, mains.get(session), (registry or {}).get(session), now)
        row["subs"] = sorted((subagent_row(p, m, now) for p, m in subs.get(session, [])), key=lambda r: r["age"])
        if session not in mains and row["subs"] and row["project"] == "?":
            row["project"], row["branch"] = row["subs"][0]["project"], row["subs"][0]["branch"]
        rows.append(row)
    newest = lambda r: min([a for a in [r["age"]] + [s["age"] for s in r["subs"]] if a is not None] or [float("inf")])
    rows.sort(key=newest)
    label_rows(rows, mains)
    return rows, registry is not None


# ---------- session names ----------
# The label a session is shown under, on the board and in the team report. The first of:
#   file   REPORT_NAMES_FILE (default ${XDG_CONFIG_HOME:-~/.config}/agent-harness/session-names.tsv):
#          lines "SESSION-ID-PREFIX<TAB>LABEL", "#" comments and blank lines allowed, a prefix of
#          at least NAME_PREFIX_MIN characters; the longest prefix that matches wins. A session
#          its process moved to (resolve_registry) also matches by the id it had
#   typed  the latest "Name: ..." (at most NAME_MAX characters) that the human typed as, or as
#          the first line of, a message in the session
#   title  the session's title (the CLI's own, which goes stale)
# The project (the folder name of the main worktree of the session's directory) goes in front
# unless the label starts with it, and two sessions that end up with the same text both get
# the first NAME_ID characters of their session id. label_rows() does all of it.
# A transcript is read once for its typed name: where the reading stopped is kept in
# STATE_DIR/session-names-cache.json, and a later run reads only what was written since.

NAME_MAX = 40
NAME_FILE_MAX = 60          # characters kept of a label from the names file
NAME_PREFIX_MIN = 6
NAME_ID = 4
NAME_LINE = re.compile(r"\A\s*Name:[ \t]*(\S[^\r\n]*?)[ \t]*(?:\r?\n|\Z)")
NAME_BYTES = re.compile(rb'"type":\s*"user"')
NOT_THE_HUMAN = ("scheduled", "peer", "task_notification", "task-notification")


def names_file():
    return os.path.expanduser(setting("REPORT_NAMES_FILE", os.path.join(
        os.environ.get("XDG_CONFIG_HOME") or os.path.join(HOME, ".config"), "agent-harness", "session-names.tsv")))


def file_names():
    """[(session id prefix, label)] of the names file; [] with no file."""
    names = []
    try:
        with open(names_file(), encoding="utf-8", errors="replace") as f:
            for line in f:
                prefix, _, label = line.rstrip("\r\n").partition("\t")
                prefix, label = prefix.strip(), " ".join(clean(label).split())
                if len(prefix) >= NAME_PREFIX_MIN and not prefix.startswith("#") and label:
                    names.append((prefix, label[:NAME_FILE_MAX]))
    except OSError:
        pass
    return names


def typed_name_in(entry):
    """The name a transcript line gives its session: the human's message that is, or starts
    with, a line "Name: ..."; None for any other line."""
    if entry.get("type") != "user" or entry.get("isMeta") is True or entry.get("isCompactSummary") \
            or entry.get("isSidechain") is True or entry.get("turnOrigin") in NOT_THE_HUMAN:
        return None
    if isinstance(entry.get("origin"), dict) and entry["origin"].get("kind") in NOT_THE_HUMAN:
        return None
    message = entry.get("message")
    content = message.get("content") if isinstance(message, dict) else None
    if isinstance(content, list):
        if any(isinstance(block, dict) and block.get("type") == "tool_result" for block in content):
            return None
        content = next((block["text"] for block in content if isinstance(block, dict)
                        and block.get("type") == "text" and isinstance(block.get("text"), str)), None)
    found = NAME_LINE.match(content) if isinstance(content, str) else None
    name = " ".join(clean(found.group(1)).split()) if found else ""
    return name if name and len(name) <= NAME_MAX else None


def typed_name(path, known):
    """(name, offset): the latest typed name in a transcript, read from where the last run
    stopped. known is that run's {"path", "offset", "name"} or None."""
    name, offset = "", 0
    try:
        size = os.path.getsize(path)
        if known and known.get("path") == path and isinstance(known.get("offset"), int) and 0 <= known["offset"] <= size:
            name, offset = str(known.get("name") or ""), known["offset"]
        with open(path, "rb") as f:
            f.seek(offset)
            for raw in f:
                if not raw.endswith(b"\n"):
                    break           # a line still being written: read it next time
                offset += len(raw)
                if b"Name:" not in raw or not NAME_BYTES.search(raw):
                    continue
                try:
                    entry = json.loads(raw)
                except ValueError:
                    continue
                name = (typed_name_in(entry) if isinstance(entry, dict) else None) or name
    except OSError:
        pass
    return name, offset


_projects = {}


def project_name(cwd):
    """The folder name of the main worktree of the repository a directory is in, so that every
    worktree of a project carries the project's name; the directory's own name outside git."""
    if not cwd:
        return "?"
    if cwd not in _projects:
        top = toplevel(cwd)
        _projects[cwd] = os.path.basename((main_worktree(top) if top else cwd).rstrip("/")) or "?"
    return _projects[cwd]


def label_rows(rows, transcripts):
    """Give each session row its label, label_source (file, typed or title) and home (its
    project's name). transcripts is {session id: (path, mtime)}."""
    cache_path = os.path.join(STATE_DIR, "session-names-cache.json")
    try:
        with open(cache_path, encoding="utf-8") as f:
            cache = json.load(f)
    except (OSError, ValueError):
        cache = {}
    cache = cache if isinstance(cache, dict) else {}
    names, seen = file_names(), {}
    for row in rows:
        session, name, source = row["id"], "", "title"
        if session in transcripts:
            known = cache.get(session) if isinstance(cache.get(session), dict) else None
            typed, offset = typed_name(transcripts[session][0], known)
            seen[session] = {"path": transcripts[session][0], "offset": offset, "name": typed}
            if typed:
                name, source = typed, "typed"
        matches = [(len(prefix), label) for prefix, label in names
                   if any(id_ and id_.startswith(prefix) for id_ in (session, row.get("was")))]
        if matches:
            name, source = max(matches)[1], "file"
        name = name or " ".join(clean(row["title"]).split()) or session[:8]
        home = project_name(row.get("cwd")) if row.get("cwd") else row["project"]
        row["home"], row["label_source"] = home, source
        row["label"] = name if home == "?" or name.lower().startswith(home.lower()) else "%s \u00b7 %s" % (home, name)
    counts = {}
    for row in rows:
        counts[row["label"].lower()] = counts.get(row["label"].lower(), 0) + 1
    for row in rows:
        if counts[row["label"].lower()] > 1:
            row["label"] = "%s (%s)" % (row["label"], row["id"][:NAME_ID])
    if any(cache.get(session) != entry for session, entry in seen.items()):
        cache.update(seen)
        cache = {session: entry for session, entry in cache.items()
                 if isinstance(entry, dict) and os.path.isfile(str(entry.get("path")))}
        try:
            os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
            with open(cache_path + ".%d" % os.getpid(), "w", encoding="utf-8") as f:
                json.dump(cache, f)
            os.replace(cache_path + ".%d" % os.getpid(), cache_path)
        except OSError:
            pass
    return rows


WINDOW_STEP = 1024 * 1024   # bytes read per step back through a transcript
PROBE_LINE = 64 * 1024      # a longer line is not parsed only to learn its time
TIMESTAMP = re.compile(rb'"timestamp":\s*"(\d{4}-\d\d-\d\dT[0-9:.]+(?:Z|[+-]\d\d:\d\d)?)"')


def first_time(chunk):
    """The time of the first line in a run of whole lines that carries one; None for none. A
    short line is parsed, so that a time nested in its content is not taken for its own."""
    for raw in chunk.split(b"\n"):
        if b'"timestamp"' not in raw:
            continue
        if len(raw) <= PROBE_LINE:
            try:
                entry = json.loads(raw)
            except ValueError:
                continue
            when = parse_time(entry.get("timestamp")) if isinstance(entry, dict) else None
        else:
            found = TIMESTAMP.search(raw)
            when = parse_time(found.group(1).decode("ascii")) if found else None
        if when is not None:
            return when
    return None


def window_start(path, start, cap):
    """(offset, cut): where to begin reading a transcript for the lines written at or after
    start (epoch seconds). The file is walked back from its end one step at a time until a step
    begins before start, so only the window is read, however large the file. cut is True when
    cap bytes were walked and the lines were still inside the window: the caller then sees less
    than the whole window."""
    with open(path, "rb") as f:
        size = pos = f.seek(0, os.SEEK_END)
        while pos > 0:
            low = max(0, pos - WINDOW_STEP)
            f.seek(low)
            chunk = f.read(pos - low)
            if low:
                chunk = chunk[chunk.find(b"\n") + 1:] if b"\n" in chunk else b""
            when = first_time(chunk)
            if when is not None and when < start:
                return low, False
            if low and size - low >= cap:
                return low, True
            pos = low
    return 0, False


def entries_from(path, offset, start, wanted=None, unwanted=None):
    """The parsed lines of a transcript from a byte offset on that were written at or after
    start, oldest first, as (time, entry). A line with no timestamp takes the time of the line
    before it (None before the first that has one). wanted and unwanted are compiled patterns
    over the raw line: only a line that matches wanted and not unwanted is parsed, so a caller
    pays for the record types it reads and not for megabytes of tool output."""
    with open(path, "rb") as f:
        f.seek(offset)
        if offset:
            f.readline()
        when = None
        for raw in f:
            if (wanted is not None and not wanted.search(raw)) or (unwanted is not None and unwanted.search(raw)):
                continue
            try:
                entry = json.loads(raw)
            except ValueError:
                continue
            if not isinstance(entry, dict):
                continue
            stamp = parse_time(entry.get("timestamp"))
            when = stamp if stamp is not None else when
            if when is None or when >= start:
                yield when, entry


# ---------- other agent CLIs ----------
# Everything above reads Claude Code ("claude", built in). Another agent CLI is read by an
# adapter: a module agent_sessions_<cli>.py beside this file with two functions,
#   sessions(now, window)  a list of records: the CLI's sessions written within window seconds
#   quota(now)             a list of readings: the plan's usage windows
# A record is a dict and every field is optional: cli, id, parent (the session that started
# it), cwd, branch, started and last_activity (epoch seconds), state (busy, idle, waiting or
# unknown) and state_since, tokens (over the window: input, cache_read, cache_write, output,
# total and calls, any of them None when the CLI does not record it; the whole of it None
# when the CLI records no tokens for the session), turns and humans (turns in the window, and
# those the human started), context (tokens the latest call read), context_window (the model's
# limit), goal, title, last_message and last_message_time. A reading is a dict: plan (the
# plan's name, as the quota line names it), window (its length in words: 5h, week), length
# (seconds), epoch (when it was read), pct (0-100) and resets (epoch). An adapter returns []
# rather than raise; one that is missing or raises costs a note, never the board.
# BOARD_CLIS lists the CLIs a machine uses (default claude). Token counts of different CLIs
# are never added together: each is its own vendor's count.

CLI_NAME = re.compile(r"^[a-z][a-z0-9_]{0,31}$")
CLI_STATES = ("busy", "idle", "waiting")
_adapters = {}


def board_clis():
    """The CLIs of BOARD_CLIS (spaces or commas between them), in order; default ["claude"]."""
    names = []
    for name in re.split(r"[\s,]+", setting("BOARD_CLIS", "claude").strip().lower()):
        if name and name not in names:
            names.append(name)
    return names or ["claude"]


def other_clis():
    return [name for name in board_clis() if name != "claude"]


def reads_claude():
    return "claude" in board_clis()


def context_budget(cli):
    """The context budget of one CLI's sessions: BOARD_CONTEXT_BUDGET_<CLI>, else BOARD_CONTEXT_BUDGET."""
    return int_setting("BOARD_CONTEXT_BUDGET_" + cli.upper(), int_setting("BOARD_CONTEXT_BUDGET", 150000))


def adapter(cli):
    """(the adapter module of a CLI, None), or (None, why there is none)."""
    if cli not in _adapters:
        module = "agent_sessions_" + cli
        if not CLI_NAME.match(cli):
            _adapters[cli] = (None, "BOARD_CLIS: %s is not a CLI name" % clip(cli, 20))
        else:
            try:
                _adapters[cli] = (importlib.import_module(module), None)
            except ImportError as error:
                _adapters[cli] = (None, "no adapter for %s (dev/lib/%s.py)" % (cli, module)
                                  if getattr(error, "name", None) == module else
                                  "the %s adapter did not load: %s" % (cli, type(error).__name__))
            except Exception as error:  # an adapter is best effort: it must not take the board down
                _adapters[cli] = (None, "the %s adapter did not load: %s" % (cli, type(error).__name__))
    return _adapters[cli]


def adapter_call(cli, function, notes, *args):
    """The dicts an adapter's function returns; [] and a note when it is missing or fails."""
    module, why = adapter(cli)
    if module is None:
        if why not in notes:
            notes.append(why)
        return []
    try:
        found = getattr(module, function)(*args)
    except Exception as error:  # the CLI's formats are not documented: a surprise costs a note
        notes.append("%s %s could not be read: %s" % (cli, function, type(error).__name__))
        return []
    return [item for item in found if isinstance(item, dict)] if isinstance(found, list) else []


def record_number(record, key):
    value = record.get(key)
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) and value == value else None


def record_row(cli, record, now):
    """One adapter record as a row of the board (the keys of session_row()), with cli, parent,
    budget, tokens (the record's, None when unknown), turns, humans and the record's last
    message. A field the record lacks is None or "", which the board prints as "?" or leaves out."""
    text = lambda key: record[key] if isinstance(record.get(key), str) else ""
    ago = lambda key: now - record_number(record, key) if record_number(record, key) is not None else None
    session, cwd, state = text("id") or "?", text("cwd"), text("state")
    context = record_number(record, "context")
    tokens = record.get("tokens") if isinstance(record.get("tokens"), dict) else None
    row = {"id": session, "cli": cli, "subs": [], "type": "", "age": ago("last_activity"),
           "context": int(context) if context is not None else None,
           "context_window": record_number(record, "context_window"),
           "project": repo_name(cwd), "branch": text("branch") or "-",
           "title": text("title") or session[:8], "status": state if state in CLI_STATES else "",
           "status_age": ago("state_since"), "kind": cli, "pr": None, "pending": 0, "recap": "", "recap_age": None,
           "cwd": cwd, "up": ago("started"), "transcript_title": text("title"), "was": "", "also_pids": [],
           "link": "", "parent": text("parent"), "budget": context_budget(cli), "tokens": tokens,
           "turns": record_number(record, "turns"), "humans": record_number(record, "humans"),
           "goal": text("goal"), "last_message": text("last_message"),
           "last_message_age": ago("last_message_time")}
    row["stale"] = row["status"] == "busy" and row["age"] is not None and row["age"] > STALE_AFTER
    return row


def adapter_rows(now, window, notes):
    """The rows of every other CLI's sessions written within window seconds, unlabelled."""
    return [record_row(cli, record, now) for cli in other_clis()
            for record in adapter_call(cli, "sessions", notes, now, window)]


def cli_labels(rows):
    """Put its CLI in front of the label of each adapter row (after label_rows())."""
    for row in rows:
        if row.get("cli"):
            row["label"] = "%s \u00b7 %s" % (row["cli"], row["label"])
    return rows


def nest_rows(rows):
    """Adapter rows with a parent among the rows go under it, as its subagents."""
    by_id = dict((row["id"], row) for row in rows if row.get("cli"))
    kept = []
    for row in rows:
        parent = by_id.get(row.get("parent")) if row.get("cli") else None
        if parent is not None and parent is not row:
            parent["subs"].append(dict(row, title=row["transcript_title"] or row["id"][:8]))
        else:
            kept.append(row)
    for row in kept:
        row["subs"].sort(key=lambda sub: sub["age"] if sub["age"] is not None else float("inf"))
    return kept


def plan_windows(now, notes=None):
    """Every plan's quota windows: Claude's from the quota log (when BOARD_CLIS lists claude),
    then each other CLI's from its adapter's readings, the longest window first, by the same
    rule (quota_window). With another CLI listed, every window's name starts with its plan
    ("claude week", "codex 5h"); key is the name that --quota-alert puts in its key, which for
    Claude's windows stays "week" and "5h"."""
    notes = [] if notes is None else notes
    windows = quota_windows(now) if reads_claude() else []
    if other_clis():
        for window in windows:
            window["key"], window["name"] = window["name"], "claude " + window["name"]
    for cli in other_clis():
        groups = {}
        for reading in adapter_call(cli, "quota", notes, now):
            epoch, pct, resets, length = (quota_number(reading.get(key)) for key in ("epoch", "pct", "resets", "length"))
            if None in (epoch, pct, resets, length) or length <= 0 or epoch > now:
                continue
            plan = " ".join(clean(reading.get("plan") or cli).split())[:30]
            name = "%s %s" % (plan, " ".join(clean(reading.get("window") or about(length)).split())[:10])
            groups.setdefault((length, name), []).append({"epoch": epoch, "x_pct": pct, "x_resets": resets})
        for (length, name), rows in sorted(groups.items(), key=lambda group: (-group[0][0], group[0][1])):
            window = quota_window(name, "x", length, sorted(rows, key=lambda row: row["epoch"]), now, *quota_settings())
            window["key"] = re.sub(r"[^A-Za-z0-9]+", "-", name).strip("-")
            windows.append(window)
    return windows
