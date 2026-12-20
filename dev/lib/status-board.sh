#!/bin/sh
# harness: reusable
# status-board.sh -- one screen: what needs you, what is running, where each PR stands.
#
# The pull view for the human; dev/lib/notify.sh is the push (.agents/rules/human-status.md).
# It reads files, git and gh only, so a look at the board costs no agent tokens.
#
# Usage:
#   status-board.sh [--watch SECONDS] [--digest] [--no-gh] [--plain] [--config FILE]
#     --watch N   redraw every N seconds until Ctrl-C (one write per frame, no flicker)
#     --digest    plain text of at most 1,500 characters: the NEEDS YOU items and one count
#                 line per other section, to post with notify.sh:
#                   status-board.sh --digest | notify.sh send --kind info --key board-digest -
#     --no-gh     no GitHub calls: the PRS section is skipped
#     --plain     no colour (also when NO_COLOR is set or the output is not a terminal)
#     --config    config file (default ${XDG_CONFIG_HOME:-~/.config}/agent-harness/board.conf,
#                 or STATUS_BOARD_CONF)
#
# Sections. One whose source is absent is one "skipped" line, never an error.
#   NEEDS YOU       open items of the attention file (notify.sh), targets parked in a
#                   project's scarce-run ledger, and PRs that are ready (not draft) with green
#                   checks. Oldest first.
#   RUNNING         Scarce launches not yet closed. Agent sessions: every session in the live
#                   registry (BOARD_SESSIONS_DIR) whose process is alive, and every session
#                   whose transcript was written in the last BOARD_SESSION_WINDOW_MIN minutes,
#                   with its subagents under it. Per session: context size (OVER above the
#                   budget), time since the last write, status and its age (STALE: busy with
#                   no write for an hour), project, branch, PR, name, and the latest recap
#                   the session wrote for an absent user. Only the last 256 KB of a transcript
#                   is read. The registry and transcript formats are not documented and may
#                   change: every field is optional, and a missing one is a "?" or a blank.
#   PROJECTS        branch of each root, newest handoff doc by the date in its name and its
#                   age (the rule of session-brief.sh), linked worktrees.
#   PRS             open PRs by BOARD_PR_AUTHOR per project: #N draft|ready ci:ok|fail|run|none
#                   age title. gh answers are cached for BOARD_GH_CACHE_SEC seconds.
#   SCARCE TARGETS  the output of "dev/lib/scarce-run.sh status" for each project that has
#                   that script and its config.
#
# Config: a shell file that is sourced (dev/status-board.conf.example). With none, the board
# covers the repo this script lives in. A variable set in the environment wins over the file.
#   BOARD_PROJECTS            project roots, absolute, one per line
#   BOARD_SESSION_WINDOW_MIN  minutes a session counts as running after its last write (15)
#   BOARD_CONTEXT_BUDGET      context tokens above which a session is marked OVER (150000)
#   BOARD_TRANSCRIPTS_DIR     session transcripts (default ~/.claude/projects)
#   BOARD_SESSIONS_DIR        live session registry (default ~/.claude/sessions)
#   BOARD_ATTENTION_FILE      attention file (default: NOTIFY_ATTENTION_FILE, else
#                             ${XDG_STATE_HOME:-~/.local/state}/agent-harness/attention.tsv)
#   BOARD_PR_AUTHOR           whose PRs to list (@me)
#   BOARD_GH_CACHE_SEC        seconds a gh answer is reused (120)
#   BOARD_HANDOFF_GLOB        handoff docs, relative to a project root
#                             (dev/notes/next-session-priorities-*.md)
#
# Scarce-run ledger of a project, found as dev/lib/scarce-run.sh finds it: SCARCE_LEDGER from
# its dev/scarce-run.conf (or the file SCARCE_RUN_CONF names; a linked worktree falls back to
# the main worktree's config), else ${XDG_STATE_HOME:-~/.local/state}/agent-harness/<main
# worktree's folder name>/scarce-runs.tsv.
#
# Other environment: GH (the gh executable, default gh), HANDOFF_TZ (the zone that defines
# "today" for handoff age, default UTC), STATUS_BOARD_NOW (epoch seconds, for tests).
#
# Needs python3. git and gh are optional: what needs a missing one is skipped with a reason.
# Exit codes: 0 whenever the board was drawn, also with skipped sections; 4 usage error;
# 1 no python3.

set -u

SELF_ROOT=$(cd "$(dirname "$0")/../.." && pwd)
BOARD_VARS="BOARD_PROJECTS BOARD_SESSION_WINDOW_MIN BOARD_CONTEXT_BUDGET BOARD_TRANSCRIPTS_DIR
BOARD_SESSIONS_DIR BOARD_ATTENTION_FILE BOARD_PR_AUTHOR BOARD_GH_CACHE_SEC BOARD_HANDOFF_GLOB"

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
  for v in $BOARD_VARS; do eval "[ -z \"\${$v+x}\" ] || _env_$v=\$$v"; done
  # shellcheck disable=SC1090  # the config is the user's file
  . "$conf"
  for v in $BOARD_VARS; do eval "[ -z \"\${_env_$v+x}\" ] || $v=\$_env_$v"; done
elif [ "$named" -eq 1 ]; then
  echo "status-board: no config file at $conf" >&2
  exit 4
fi
for v in $BOARD_VARS; do
  # shellcheck disable=SC2163  # exporting the variable that $v names is the point
  export "$v"
done
STATUS_BOARD_SELF_ROOT=$SELF_ROOT
export STATUS_BOARD_SELF_ROOT

command -v python3 >/dev/null 2>&1 || { echo "status-board: python3 not found" >&2; exit 1; }

exec python3 -I - "$@" <<'PY'
import argparse, glob, json, os, re, shutil, signal, subprocess, sys, time, unicodedata
from datetime import datetime, timezone

WIDTH = 100                 # columns; lines are cut to fit, never wrapped
PR_FIELDS = "number,title,isDraft,statusCheckRollup,updatedAt,headRefName,reviewDecision"
PR_ROWS = 10                # PR lines per project
STATUS_ROWS = 12            # lines of one project's scarce-run status
SUB_ROWS = 5                # subagent lines per session, most recently written first
DETAIL = " " * 23           # indent of a session's second line, under its name
DIGEST_MAX = 1500           # characters of --digest
USAGE_ERROR = 4

HOME = os.path.expanduser("~")
STATE_DIR = os.path.join(os.environ.get("XDG_STATE_HOME") or os.path.join(HOME, ".local", "state"),
                         "agent-harness")
GH = os.environ.get("GH") or "gh"


def usage_error(message):
    sys.stderr.write("status-board: %s\n" % message)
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


def open_attention_items(path):
    """Open needs-you items of the attention file, oldest first; None with no file."""
    rows = read_tsv(path)
    if rows is None:
        return None
    items = {}
    for row in rows:
        key, event = row.get("key", ""), row.get("event")
        if event == "open" and key not in items:
            items[key] = row
        elif event == "resolve":
            items.pop(key, None)
    return list(items.values())


# The next three functions are the only ones that know where dev/lib/scarce-run.sh keeps its
# config and ledger and what it writes there; keep them in step with that script (_load_conf).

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


def ledger_path(root):
    """A project's scarce-run ledger: SCARCE_LEDGER as its config sets it (the file wins over
    the environment), else <state dir>/<main worktree's folder name>/scarce-runs.tsv."""
    conf, ledger = scarce_conf(root), os.environ.get("SCARCE_LEDGER", "")
    if conf:
        code, out, _ = run(["sh", "-c", 'SCARCE_REPO_ROOT=$2; . "$1" >/dev/null 2>&1; printf %s "${SCARCE_LEDGER:-}"',
                            "sh", conf, root], cwd=root, timeout=5)
        ledger = out.strip() if code == 0 else ledger
    if ledger:
        return os.path.join(root, os.path.expanduser(ledger))
    return os.path.join(STATE_DIR, os.path.basename(main_worktree(root)), "scarce-runs.tsv")


def ledger_state(path):
    """(open launches, parked targets) of a ledger; None with no file. A launch has one open
    line per target and is open until the close line of its id; a target is parked from its
    park line (no id, no resource) to its next unpark line."""
    rows = read_tsv(path)
    if rows is None:
        return None
    launches, parked = {}, {}
    for row in rows:
        event = row.get("event")
        if event == "open":
            launch = launches.setdefault(row.get("id"), {"time": row.get("time"), "resource": row.get("resource"),
                                                         "kind": row.get("kind"), "targets": []})
            launch["targets"].append(row.get("target") or "-")
        elif event == "close":
            launches.pop(row.get("id"), None)
        elif event == "park":
            parked.setdefault(row.get("target"), row)
        elif event == "unpark":
            parked.pop(row.get("target"), None)
    return list(launches.values()), list(parked.values())


# ---------- sessions ----------
# Everything that reads Claude Code's session files is in this block and uses only the standard
# library and git(); running_sessions() is its one entry point and returns plain dicts. A
# per-session report can take the block whole. Neither format is documented: read every field
# as optional.
#   transcripts  <dir>/<project>/<session>.jsonl, and a session's subagents in
#                <dir>/<project>/<session>/subagents/agent-<id>.jsonl (+ agent-<id>.meta.json)
#   registry     <dir>/<pid>.json, one per running session: pid, sessionId, cwd, name, kind,
#                status (busy, idle, shell), statusUpdatedAt and startedAt in epoch milliseconds

TAIL_BYTES = 256 * 1024     # how much of a transcript's end is read
STALE_AFTER = 3600          # a busy session with no write for this long is marked STALE
RECAP_CHARS = 100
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


_repo_names = {}


def repo_name(cwd):
    """The name of the git repo a directory is in, else the directory's own name."""
    if not cwd:
        return "?"
    if cwd not in _repo_names:
        top = git(cwd, "rev-parse", "--show-toplevel") if os.path.isdir(cwd) else None
        _repo_names[cwd] = os.path.basename((top or cwd).rstrip("/")) or "?"
    return _repo_names[cwd]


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
    either may be None."""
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
           "recap_age": now - facts["recap"][1] if facts["recap"] and facts["recap"][1] else None}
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


def running_sessions(transcripts, sessions_dir, window, now):
    """(rows, registry found). A row per main session that is alive in the registry, or whose
    transcript (or a subagent's) was written within window seconds; its subagents written within
    the window are in row["subs"]. Most recently written first. rows is None with no transcripts
    folder and no registry."""
    registry = live_registry(sessions_dir)
    mains, subs = {}, {}    # session id -> (path, mtime); session id -> [(path, mtime)]
    found = False
    try:
        project_dirs = [e.path for e in os.scandir(transcripts) if e.is_dir()]
        found = True
    except OSError:
        project_dirs = []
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
                            mtime = agent.stat().st_mtime
                            if now - mtime <= window:
                                subs.setdefault(entry.name, []).append((agent.path, mtime))
            except OSError:
                continue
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


# ---------- projects and PRs ----------

def newest_handoff(root, pattern):
    """(date, path) of the newest handoff doc by the first YYYY-MM-DD in its file name; of two
    with one date the longer name wins, as in session-brief.sh. None when there is none."""
    best = None
    for path in glob.glob(os.path.join(root, pattern)):
        found = re.search(r"\d{4}-\d{2}-\d{2}", os.path.basename(path))
        rank = (found.group(0) if found else "0000-00-00", path[:-3] if path.endswith(".md") else path)
        if best is None or rank > best[0]:
            best = (rank, path)
    return None if best is None else (best[0][0], best[1])


def today(now):
    zone = timezone.utc
    if os.environ.get("HANDOFF_TZ"):
        try:
            from zoneinfo import ZoneInfo
            zone = ZoneInfo(os.environ["HANDOFF_TZ"])
        except Exception:
            zone = timezone.utc
    return datetime.fromtimestamp(now, zone).date()


def project_row(root, now):
    row = {"name": os.path.basename(root.rstrip("/")) or root, "root": root, "branch": None,
           "handoff": None, "handoff_days": None, "worktrees": None, "missing": not os.path.isdir(root)}
    if row["missing"]:
        return row
    row["branch"] = git(root, "symbolic-ref", "--short", "-q", "HEAD")
    if row["branch"] is None:
        sha = git(root, "rev-parse", "--short", "HEAD")
        row["branch"] = "detached@" + sha if sha else None
    listing = git(root, "worktree", "list", "--porcelain")
    if listing is not None:
        row["worktrees"] = max(0, sum(1 for line in listing.splitlines() if line.startswith("worktree ")) - 1)
    doc = newest_handoff(root, setting("BOARD_HANDOFF_GLOB", "dev/notes/next-session-priorities-*.md"))
    if doc:
        row["handoff"] = doc[0]
        try:
            row["handoff_days"] = (today(now) - datetime.strptime(doc[0], "%Y-%m-%d").date()).days
        except ValueError:
            pass
    return row


def repo_slug(root):
    """owner/repo of the origin remote (host/owner/repo off github.com); None when there is none."""
    url = git(root, "remote", "get-url", "origin")
    found = re.match(r"(?:https?://|ssh://)?(?:[^@/]+@)?([^/:]+)[:/]+(.+?)(?:\.git)?/?$", url or "")
    if not found or "/" not in found.group(2):
        return None
    host, path = found.group(1), found.group(2)
    return path if host == "github.com" else "%s/%s" % (host, path)


FAILED = {"FAILURE", "ERROR", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE"}


def ci_state(rollup):
    """ok, fail, run or none from a PR's statusCheckRollup (check runs and commit statuses)."""
    if not isinstance(rollup, list) or not rollup:
        return "none"
    running = False
    for check in rollup:
        if not isinstance(check, dict):
            continue
        state = (check.get("conclusion") or check.get("state") or "").upper()
        if state in FAILED:
            return "fail"
        if state in ("", "PENDING", "EXPECTED") and (check.get("status") or "").upper() != "COMPLETED":
            running = True
    return "run" if running else "ok"


def open_prs(slug, author, cache_sec):
    """(PRs, None), or (None, why not). An answer is reused for cache_sec seconds, so a short
    --watch interval does not become that many API calls."""
    cache_dir = os.path.join(STATE_DIR, "board-cache")
    cache = os.path.join(cache_dir, re.sub(r"[^A-Za-z0-9._-]+", "_", "%s~%s" % (slug, author)) + ".json")
    try:
        if time.time() - os.path.getmtime(cache) < cache_sec:
            with open(cache, encoding="utf-8") as f:
                return json.load(f), None
    except (OSError, ValueError):
        pass
    code, out, err = run([GH, "pr", "list", "--repo", slug, "--author", author, "--state", "open",
                          "--json", PR_FIELDS, "--limit", "50"], timeout=30)
    if code is None:
        return None, "gh " + err
    if code != 0:
        return None, "gh error: " + (err.strip().splitlines() or ["exit %d" % code])[0]
    try:
        prs = json.loads(out)
    except ValueError:
        prs = None
    if not isinstance(prs, list):
        return None, "gh printed no JSON list"
    try:
        os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
        os.makedirs(cache_dir, mode=0o700, exist_ok=True)
        scratch = "%s.%d.tmp" % (cache, os.getpid())
        with open(scratch, "w", encoding="utf-8") as f:
            json.dump(prs, f)
        os.replace(scratch, cache)
    except OSError:
        pass
    return prs, None


def project_roots():
    roots = []
    for line in os.environ.get("BOARD_PROJECTS", "").splitlines():
        root = os.path.expanduser(line.strip())
        if root and not root.startswith("#") and root not in roots:
            roots.append(root)
    return roots or [os.environ.get("STATUS_BOARD_SELF_ROOT") or os.getcwd()]


# ---------- the board ----------

def gather(opts, now):
    """Everything the board shows, read once."""
    board = {"needs": [], "unchecked": [], "launches": [], "ledgers": 0, "parked": 0, "prs": [],
             "prs_skipped": None, "scarce": []}
    board["projects"] = [project_row(root, now) for root in project_roots()]
    live = [p for p in board["projects"] if not p["missing"]]

    attention = setting("BOARD_ATTENTION_FILE",
                        setting("NOTIFY_ATTENTION_FILE", os.path.join(STATE_DIR, "attention.tsv")))
    items = open_attention_items(attention)
    if items is None:
        board["unchecked"].append("no attention file yet")
    for item in items or []:
        board["needs"].append({"age": since(now, item.get("time")), "tag": "ask", "key": item.get("key", ""),
                               "project": item.get("project") or "-", "text": item.get("text", "")})

    for project in live:
        state = ledger_state(ledger_path(project["root"]))
        if state is None:
            continue
        board["ledgers"] += 1
        for launch in state[0]:
            board["launches"].append({"age": since(now, launch["time"]), "project": project["name"],
                                      "resource": launch["resource"] or "-", "kind": launch["kind"] or "-",
                                      "target": " ".join(launch["targets"])})
        for park in state[1]:
            board["parked"] += 1
            where = "/".join(x for x in (park.get("resource"), park.get("target")) if x)
            board["needs"].append({"age": since(now, park.get("time")), "tag": "parked", "key": "",
                                   "project": project["name"],
                                   "text": where + (": " + park["note"] if park.get("note") else "")})

    if opts.no_gh:
        board["prs_skipped"] = "--no-gh"
    elif not shutil.which(GH):
        board["prs_skipped"] = "gh not found"
    elif not shutil.which("git"):
        board["prs_skipped"] = "git not found"
    else:
        author, cache_sec, asked = setting("BOARD_PR_AUTHOR", "@me"), int_setting("BOARD_GH_CACHE_SEC", 120), set()
        for project in live:
            slug = repo_slug(project["root"])
            if slug in asked:
                continue
            asked.add(slug)
            entry = {"project": project["name"], "slug": slug, "prs": [], "skipped": None}
            board["prs"].append(entry)
            if slug is None:
                entry["skipped"] = "no origin remote"
                continue
            prs, why = open_prs(slug, author, cache_sec)
            if prs is None:
                entry["skipped"] = why
                continue
            for pr in prs:
                if not isinstance(pr, dict):
                    continue
                review = {"APPROVED": "approved", "CHANGES_REQUESTED": "changes asked"}.get(pr.get("reviewDecision"), "")
                row = {"number": pr.get("number"), "draft": bool(pr.get("isDraft")), "review": review,
                       "ci": ci_state(pr.get("statusCheckRollup")), "age": since(now, pr.get("updatedAt")),
                       "title": pr.get("title") or ""}
                entry["prs"].append(row)
                if not row["draft"] and row["ci"] == "ok":
                    board["needs"].append({"age": row["age"], "tag": "pr", "key": "", "project": project["name"],
                                           "text": "#%s ready, checks green: %s" % (row["number"], row["title"])})
    if board["prs_skipped"]:
        board["unchecked"].append("ready PRs not checked: %s" % board["prs_skipped"])
    board["needs"].sort(key=lambda need: -(need["age"] if need["age"] is not None else 0))

    claude_home = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(HOME, ".claude")
    board["window"] = int_setting("BOARD_SESSION_WINDOW_MIN", 15)
    board["budget"] = int_setting("BOARD_CONTEXT_BUDGET", 150000)
    try:
        board["sessions"], board["registry"] = running_sessions(
            setting("BOARD_TRANSCRIPTS_DIR", os.path.join(claude_home, "projects")),
            setting("BOARD_SESSIONS_DIR", os.path.join(claude_home, "sessions")), board["window"] * 60, now)
        board["sessions_skipped"] = "no transcripts directory and no session registry"
    except Exception as error:  # the formats are not documented: a surprise there must not take the board down
        board["sessions"], board["registry"] = None, False
        board["sessions_skipped"] = "could not read the session files: %s" % type(error).__name__

    if not opts.digest:
        for project in live:
            script = os.path.join(project["root"], "dev", "lib", "scarce-run.sh")
            if os.path.isfile(script) and scarce_conf(project["root"]):
                code, out, err = run(["sh", script, "status"], cwd=project["root"])
                lines = [line for line in out.splitlines() if line.strip()]
                if code != 0:
                    lines.append("(status %s)" % ("exited %d" % code if code is not None else err))
                board["scarce"].append({"project": project["name"], "lines": lines})
    return board


def session_counts(board):
    """(main sessions, subagents, over budget, stale)."""
    sessions = board["sessions"] or []
    subs = [sub for row in sessions for sub in row["subs"]]
    over = sum(1 for row in sessions + subs if row["context"] is not None and row["context"] > board["budget"])
    return len(sessions), len(subs), over, sum(1 for row in sessions if row["stale"])


def context_cells(row, budget):
    if row["context"] is None:
        return cell("?", 5, True) + "     "
    return cell("%dk" % round(row["context"] / 1000.0), 5, True) + (" OVER" if row["context"] > budget else "     ")


def status_cell(row):
    if not row["status"]:
        return "-"
    return row["status"] + (" STALE" if row["stale"] else " " + age(row["status_age"]))


def screen(board, opts, now):
    """The board as (style, text) lines."""
    out = []

    def add(text="", style=""):
        out.append((style, text))

    stamp = time.strftime("%Y-%m-%d %H:%M:%S %Z", time.localtime(now))
    every = "   every %ds, Ctrl-C to leave" % opts.watch if opts.watch else ""
    add("STATUS BOARD   %s   %d project(s)%s" % (stamp, len(board["projects"]), every), "title")
    add()

    needs = board["needs"]
    add("NEEDS YOU (%d)" % len(needs), "hot" if needs else "head")
    for need in needs:
        tail = "  [%s]" % clip(need["key"], 30) if need["key"] else ""
        left = "  %s  %s %s " % (cell(age(need["age"]), 6, True), cell(need["tag"], 6), cell(need["project"], 20))
        add(left + clip(need["text"], WIDTH - columns(left) - columns(tail)) + tail)
    if not needs:
        add("  nothing is waiting for you")
    if board["unchecked"]:
        add("  (%s)" % "; ".join(board["unchecked"]), "dim")
    add()

    add("RUNNING", "head")
    if not board["ledgers"]:
        add("  launches: skipped (no scarce-run ledger in these projects)", "dim")
    elif not board["launches"]:
        add("  launches: none open")
    else:
        add("  launches: %d open" % len(board["launches"]))
        for launch in sorted(board["launches"], key=lambda l: -(l["age"] or 0)):
            add("    %s  %s %s %s %s" % (cell(age(launch["age"]), 6, True), cell(launch["project"], 20),
                                         cell(launch["resource"], 16), cell(launch["target"], 30), launch["kind"]))
    if board["sessions"] is None:
        add("  sessions: skipped (%s)" % board["sessions_skipped"], "dim")
    elif not board["sessions"]:
        add("  sessions: none alive, none written in the last %d min" % board["window"])
    else:
        mains, subs, over, stale = session_counts(board)
        add("  sessions: %d main (alive%s or written in the last %d min), %d sub%s%s"
            % (mains, "" if board["registry"] else ": no registry", board["window"], subs,
               ", %d OVER %dk" % (over, board["budget"] // 1000) if over else "",
               ", %d STALE" % stale if stale else ""))
        add("      CTX         AGE  %s NAME, then project, branch and PR" % cell("STATUS", 11), "dim")
        for row in board["sessions"]:
            add("    %s %s  %s %s" % (context_cells(row, board["budget"]), cell(age(row["age"]), 6, True),
                                      cell(status_cell(row), 11), row["title"]))
            where = [row["project"], row["branch"], "main(bg)" if row["kind"] == "bg" else "main",
                     "PR#%d" % row["pr"] if row["pr"] else "", "agents:%d" % row["pending"] if row["pending"] else ""]
            add(DETAIL + "  ".join(x for x in where if x), "dim")
            if row["recap"]:
                add("%srecap %s ago: %s" % (DETAIL, age(row["recap_age"]), clip(row["recap"], RECAP_CHARS)), "dim")
            for sub in row["subs"][:SUB_ROWS]:
                moved = "" if (sub["project"], sub["branch"]) == (row["project"], row["branch"]) else \
                    "  (%s %s)" % (sub["project"], sub["branch"])
                add("    %s %s    - sub%s%s%s" % (context_cells(sub, board["budget"]), cell(age(sub["age"]), 6, True),
                                                  " " + sub["type"] if sub["type"] else "",
                                                  ": " + sub["title"] if sub["title"] else "", moved))
            if len(row["subs"]) > SUB_ROWS:
                add("%s.. and %d more subagents" % (DETAIL, len(row["subs"]) - SUB_ROWS), "dim")
    add()

    add("PROJECTS", "head")
    for project in board["projects"]:
        if project["missing"]:
            add("  %s skipped (no such directory)" % cell(project["name"], 22), "dim")
            continue
        if project["handoff"] is None:
            handoff = "handoff none"
        else:
            days = project["handoff_days"]
            handoff = "handoff %s (%s)" % (project["handoff"], "%dd" % days if days is not None else "?")
        trees = "worktrees %d" % project["worktrees"] if project["worktrees"] is not None else "not a git repo"
        add("  %s %s %s %s" % (cell(project["name"], 22), cell(project["branch"] or "-", 30), cell(handoff, 26), trees))
    add()

    if board["prs_skipped"]:
        add("PRS: skipped (%s)" % board["prs_skipped"], "dim")
    else:
        add("PRS", "head")
        for entry in board["prs"]:
            if entry["skipped"]:
                add("  %s: skipped (%s)" % (entry["project"], entry["skipped"]), "dim")
                continue
            add("  %s (%s): %d open" % (entry["project"], entry["slug"], len(entry["prs"])))
            for pr in entry["prs"][:PR_ROWS]:
                add("    %s %s %s %s  %s%s" % (cell("#%s" % pr["number"], 6), "draft" if pr["draft"] else "ready",
                                               cell("ci:" + pr["ci"], 7), cell(age(pr["age"]), 6, True),
                                               "[%s] " % pr["review"] if pr["review"] else "", pr["title"]))
            if len(entry["prs"]) > PR_ROWS:
                add("    .. and %d more" % (len(entry["prs"]) - PR_ROWS), "dim")
    add()

    if not board["scarce"]:
        add("SCARCE TARGETS: skipped (no project has dev/lib/scarce-run.sh and its config)", "dim")
    else:
        add("SCARCE TARGETS", "head")
        for entry in board["scarce"]:
            add("  %s" % entry["project"])
            for line in entry["lines"][:STATUS_ROWS]:
                add("    " + line.rstrip())
            if len(entry["lines"]) > STATUS_ROWS:
                add("    .. and %d more lines" % (len(entry["lines"]) - STATUS_ROWS), "dim")
    return out


STYLES = {"title": "1", "head": "1", "hot": "1;31", "dim": "2"}
MARKS = (("OVER", "1;31"), ("STALE", "1;31"), ("ci:fail", "31"), ("ci:ok", "32"), ("ci:run", "33"))


def paint(lines, width, colour):
    """Lines cut to width; colour goes on after the cut, so it never changes a line's length."""
    painted = []
    for style, text in lines:
        text = clip(text, width)
        if colour and style:
            text = "\033[%sm%s\033[0m" % (STYLES[style], text)
        elif colour:
            for mark, code in MARKS:
                text = re.sub(r"(?<![\w:])%s(?![\w:])" % re.escape(mark), "\033[%sm%s\033[0m" % (code, mark), text, count=1)
        painted.append(text)
    return painted


def digest(board, now):
    """NEEDS YOU and one count line per other section, in at most DIGEST_MAX characters."""
    needs = board["needs"]
    head = ["status board %s" % time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime(now)), "NEEDS YOU (%d)" % len(needs)]
    items = ["- %s %s %s: %s" % (age(n["age"]), n["tag"], clip(n["project"], 24), clip(n["text"], 140)) for n in needs]
    if board["sessions"] is None:
        sessions = "sessions skipped"
    else:
        mains, subs, over, stale = session_counts(board)
        sessions = "%d session(s), %d subagent(s)%s%s" % (mains, subs, ", %d over budget" % over if over else "",
                                                          ", %d stale" % stale if stale else "")
    projects = [p for p in board["projects"] if not p["missing"]]
    dated = [p for p in projects if p["handoff_days"] is not None]
    oldest = max(dated, key=lambda p: p["handoff_days"]) if dated else None
    if board["prs_skipped"]:
        prs = "skipped (%s)" % board["prs_skipped"]
    else:
        rows = [pr for entry in board["prs"] for pr in entry["prs"]]
        prs = "%d open, %d ready, %d failing" % (len(rows), sum(1 for r in rows if not r["draft"]),
                                                 sum(1 for r in rows if r["ci"] == "fail"))
    handoff = ", oldest handoff %dd (%s)" % (oldest["handoff_days"], clip(oldest["name"], 24)) if oldest else ""
    tail = ["RUNNING: %d open launch(es), %s" % (len(board["launches"]), sessions),
            "PROJECTS: %d%s" % (len(projects), handoff),
            "PRS: " + prs,
            "SCARCE TARGETS: %d parked in %d ledger(s)" % (board["parked"], board["ledgers"])]

    def text(shown):
        more = ["- and %d more on the board" % (len(items) - shown)] if shown < len(items) else []
        return "\n".join(head + items[:shown] + more + tail)

    shown = len(items)
    while shown > 0 and len(text(shown)) > DIGEST_MAX:
        shown -= 1
    return text(shown)[:DIGEST_MAX]


def clock():
    return float(os.environ["STATUS_BOARD_NOW"]) if os.environ.get("STATUS_BOARD_NOW") else time.time()


def frame(opts, colour, rows=None):
    now = clock()
    width = WIDTH
    if sys.stdout.isatty():
        width = max(40, min(WIDTH, shutil.get_terminal_size().columns - 1))
    lines = screen(gather(opts, now), opts, now)
    if rows and len(lines) > rows:
        hidden = len(lines) - rows + 1
        lines = lines[:rows - 1] + [("dim", ".. %d more lines: make the window taller, or run without --watch" % hidden)]
    return paint(lines, width, colour)


def watch(opts, colour):
    """Redraw until INT or TERM. A frame is built whole, then written once from the top-left with
    each line erased to its end, so a redraw never shows a half-drawn screen."""
    stop = []
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, lambda *_: stop.append(True))
    terminal = sys.stdout.isatty()
    first = True
    while not stop:
        if terminal:
            lines = frame(opts, colour, max(5, shutil.get_terminal_size().lines - 1))
            sys.stdout.write(("\033[2J" if first else "") + "\033[H" + "".join(l + "\033[K\n" for l in lines) + "\033[J")
        else:
            sys.stdout.write("\n".join(frame(opts, colour)) + "\n\n")
        sys.stdout.flush()
        first = False
        wake = time.time() + opts.watch
        while not stop and time.time() < wake:
            time.sleep(0.2)
    return 0


def main():
    parser = Parser(prog="status-board.sh", allow_abbrev=False,
                    description="One screen: what needs you, what is running, where each PR stands.")
    parser.add_argument("--watch", type=int, metavar="SECONDS", help="redraw every SECONDS until Ctrl-C")
    parser.add_argument("--digest", action="store_true", help="short plain text to post with notify.sh")
    parser.add_argument("--no-gh", action="store_true", help="no GitHub calls; the PRS section is skipped")
    parser.add_argument("--plain", action="store_true", help="no colour")
    parser.add_argument("--config", metavar="FILE", help="config file (a sourced shell file)")
    opts = parser.parse_args()
    if opts.watch is not None and opts.watch < 1:
        parser.error("--watch needs a whole number of seconds, 1 or more")
    if opts.watch and opts.digest:
        parser.error("--watch and --digest do not go together")
    for name in ("BOARD_SESSION_WINDOW_MIN", "BOARD_CONTEXT_BUDGET", "BOARD_GH_CACHE_SEC"):
        int_setting(name, 0)
    os.environ.update({"GIT_OPTIONAL_LOCKS": "0", "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1"})
    if hasattr(signal, "SIGPIPE"):
        signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    colour = sys.stdout.isatty() and not opts.plain and not os.environ.get("NO_COLOR")
    if opts.digest:
        now = clock()
        print(digest(gather(opts, now), now))
        return 0
    if opts.watch:
        return watch(opts, colour)
    print("\n".join(frame(opts, colour)))
    return 0


sys.exit(main())
PY
