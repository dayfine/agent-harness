#!/bin/sh
# harness: reusable
# agent-sessions.sh -- the one reader of the agent CLI's session files, for the scripts that
# show the human where things stand: status-board.sh and team-report.sh.
#
# Not run on its own. A script in this folder sources it and gets two functions.
#
#   agent_sessions_conf PROG "MORE_VARS" "$@"
#       Find the board's config: --config FILE or --config=FILE among the arguments, else
#       STATUS_BOARD_CONF, else ${XDG_CONFIG_HOME:-~/.config}/agent-harness/board.conf. Source it
#       and export the BOARD_* variables below and MORE_VARS. A variable that is set in the
#       environment wins over the file. A named file that does not exist is a usage error
#       (exit 4, message "PROG: ..."); a missing default file is not. Also exports
#       STATUS_BOARD_SELF_ROOT, the repo this folder is in, which is the one project when
#       BOARD_PROJECTS is empty.
#
#   agent_sessions_py
#       Print a python3 module, standard library only. The caller puts it in front of its own
#       python and runs both as one program:
#           exec python3 -I - "$@" <<EOF
#           $(agent_sessions_py)
#           $(own_py)
#           EOF
#       and sets PROG, the name its messages start with. The module holds what both scripts
#       need, once:
#         settings   setting, int_setting, usage_error, Parser, project_roots, session_dirs
#         text       clean, columns, clip, cell, age, parse_time, since
#         commands   run, git, read_tsv
#         ledger     main_worktree, scarce_conf, scarce_settings, ledger_path: where
#                    dev/lib/scarce-run.sh keeps a project's config and ledger
#         quota      quota_windows: the plan's week and 5-hour windows from the quota log, each
#                    with its pace, its projected end and a state; quota_line, quota_brief,
#                    quota_paces: the same window in words
#         sessions   live_registry, session_files, session_row, subagent_row, running_sessions:
#                    the live registry and the last 256 KB of each transcript; toplevel,
#                    repo_name: the project a session works in;
#                    window_start, entries_from: the lines of a transcript written since a
#                    moment, read from its end with a byte cap
#
# The board's variables (dev/status-board.conf.example says what each is for):
#   BOARD_PROJECTS BOARD_SESSION_WINDOW_MIN BOARD_CONTEXT_BUDGET BOARD_TRANSCRIPTS_DIR
#   BOARD_SESSIONS_DIR BOARD_ATTENTION_FILE BOARD_PR_AUTHOR BOARD_GH_CACHE_SEC BOARD_HANDOFF_GLOB
#   BOARD_QUOTA_LOG BOARD_QUOTA_CRITICAL_HOURS BOARD_QUOTA_CRITICAL_PCT
#
# The registry and transcript formats are not a documented interface and may change: every
# field is read as optional.

BOARD_VARS="BOARD_PROJECTS BOARD_SESSION_WINDOW_MIN BOARD_CONTEXT_BUDGET BOARD_TRANSCRIPTS_DIR
BOARD_SESSIONS_DIR BOARD_ATTENTION_FILE BOARD_PR_AUTHOR BOARD_GH_CACHE_SEC BOARD_HANDOFF_GLOB
BOARD_QUOTA_LOG BOARD_QUOTA_CRITICAL_HOURS BOARD_QUOTA_CRITICAL_PCT"

agent_sessions_conf() {
  prog=$1
  conf_vars="$BOARD_VARS $2"
  shift 2
  conf=""
  named=0
  prev=""
  for arg in "$@"; do
    [ "$prev" = --config ] && { conf=$arg; named=1; }
    case $arg in
      --config=*) conf=${arg#--config=}; named=1 ;;
    esac
    prev=$arg
  done
  if [ "$named" -eq 0 ] && [ -n "${STATUS_BOARD_CONF:-}" ]; then
    conf=$STATUS_BOARD_CONF
    named=1
  fi
  [ "$named" -eq 1 ] || conf=${XDG_CONFIG_HOME:-${HOME:-}/.config}/agent-harness/board.conf
  case $conf in
    */*) ;;
    *) conf=./$conf ;;
  esac

  if [ -f "$conf" ]; then
    # A variable already in the environment wins over the file: keep it, source, put it back.
    for v in $conf_vars; do eval "[ -z \"\${$v+x}\" ] || _env_$v=\$$v"; done
    # shellcheck disable=SC1090  # the config is the user's file
    . "$conf"
    for v in $conf_vars; do eval "[ -z \"\${_env_$v+x}\" ] || $v=\$_env_$v"; done
  elif [ "$named" -eq 1 ]; then
    echo "$prog: no config file at $conf" >&2
    exit 4
  fi
  for v in $conf_vars; do
    # shellcheck disable=SC2163  # exporting the variable that $v names is the point
    export "$v"
  done
  STATUS_BOARD_SELF_ROOT=$(cd "$(dirname "$0")/../.." && pwd)
  export STATUS_BOARD_SELF_ROOT
}

agent_sessions_py() {
  cat <<'PY'
import argparse, glob, json, os, re, shutil, signal, subprocess, sys, time, unicodedata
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
QUOTA_SAME_RESET = 60       # reset times this close are one window
QUOTA_MARK = {"ok": "ok", "fast": "FAST", "critical": "CRITICAL", "stale": "STALE"}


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


def quota_window(name, kind, length, rows, now, critical_hours, critical_pct):
    """One window from its newest reading; quota_windows() says what the keys are."""
    points = [(row["epoch"], row[kind + "_pct"], row[kind + "_resets"]) for row in rows
              if row.get(kind + "_pct") is not None and row.get(kind + "_resets") is not None]
    window = {"name": name, "state": "unknown", "length": length}
    if not points:
        return window
    read, used, resets = points[-1]
    start = resets - length
    window.update(used=used, resets=resets, start=start, read=read, age=now - read, reset=resets <= now,
                  elapsed=min(1.0, max(0.0, (now - start) / length)), pace=None, recent=None, end=None,
                  recent_end=None, out=None, by="window")
    if window["reset"]:
        window.update(state="ok", last=used, used=0.0)
        return window
    if now - read > QUOTA_STALE:
        window["state"] = "stale"
        return window
    if read - start >= QUOTA_SPAN:
        window["pace"] = used / ((read - start) / 3600.0)
    # The recent pace is measured inside this window only: a row from before a reset is left out.
    first = next(p for p in points if p[0] >= read - QUOTA_RECENT and abs(p[2] - resets) <= QUOTA_SAME_RESET)
    if read - first[0] >= QUOTA_SPAN:
        window["recent"] = max(0.0, used - first[1]) / ((read - first[0]) / 3600.0)
    for pace, end in (("pace", "end"), ("recent", "recent_end")):
        if window[pace]:
            window[end] = read + max(0.0, 100.0 - used) / window[pace] * 3600.0
    early = sorted((window[end], by) for end, by in (("end", "window"), ("recent_end", "recent"))
                   if window[end] is not None and window[end] < resets)
    if used >= critical_pct or (early and early[0][0] - now <= critical_hours * 3600):
        window["state"] = "critical"
        if early:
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
      critical  100% comes within BOARD_QUOTA_CRITICAL_HOURS (12) and before the reset, at
                that pace or at the last hour's; or used is at or above BOARD_QUOTA_CRITICAL_PCT (90)
    With a reading: used (percent), resets and start (epoch; start is resets - length), read
    (when the reading was logged) and age, elapsed (the share of the window that has passed,
    0-1), pace and recent (percent per hour over the whole window so far, and over the rows of
    the last hour; each needs QUOTA_SPAN behind it and is None before that), end and
    recent_end (when 100% comes at each pace; None when never), and out with by: the projected
    end that decides the state when it is before the reset, and the pace it comes from
    (window or recent)."""
    path = os.path.expanduser(setting("BOARD_QUOTA_LOG", os.path.join(STATE_DIR, "quota-log.tsv")))
    hours, pct = int_setting("BOARD_QUOTA_CRITICAL_HOURS", 12), int_setting("BOARD_QUOTA_CRITICAL_PCT", 90)
    rows = quota_rows(path, now)
    return [quota_window(name, kind, length, rows, now, hours, pct) for name, kind, length in QUOTA_WINDOWS]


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
    return ["%s %s%%/h" % (label, ("%.1f" if window[key] < 10 else "%.0f") % window[key])
            for label, key in order if window[key] is not None]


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
    """A fast or critical window in a few words: 'week FAST: 21% used, out in ~32h, 5d before reset'."""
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
#                status (busy, idle, shell), statusUpdatedAt and startedAt in epoch milliseconds

TAIL_BYTES = 256 * 1024     # how much of a transcript's end is read
STALE_AFTER = 3600          # a busy session with no write for this long is marked STALE
USAGE_KEYS = ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens")
# What is wanted from a transcript, and the bytes a line must hold to be worth parsing for it.
WANTED = {"cwd": b'"cwd"', "branch": b'"gitBranch"', "context": b'"usage"', "custom_title": b'"customTitle"',
          "ai_title": b'"aiTitle"', "agent_name": b'"agentName"', "recap": b'"away_summary"',
          "pr": b'"pr-link"', "pending": b'"turn_duration"'}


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


def live_registry(sessions_dir):
    """{session id: registry entry} for every entry whose process is alive; None with no folder."""
    try:
        names = os.listdir(sessions_dir)
    except OSError:
        return None
    live = {}
    for name in names:
        if not name.endswith(".json"):
            continue
        try:
            with open(os.path.join(sessions_dir, name), encoding="utf-8", errors="replace") as f:
                entry = json.load(f)
        except (OSError, ValueError):
            continue
        if not isinstance(entry, dict):
            continue
        pid, session = entry.get("pid"), entry.get("sessionId")
        if isinstance(pid, int) and pid > 0 and isinstance(session, str) and process_alive(pid):
            live[session] = entry
    return live


def session_row(session_id, transcript, entry, now):
    """One session as the board shows it, from its transcript (path, mtime) and registry entry;
    either may be None. The last three fields are for the team report."""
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
    registry = live_registry(sessions_dir)
    mains, every_sub, found = session_files(transcripts)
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
    return rows, registry is not None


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
PY
}
