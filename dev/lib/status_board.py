#!/usr/bin/env python3
# harness: reusable
"""status_board.py -- the program behind dev/lib/status-board.sh.

Run it through status-board.sh, whose header is the manual and which reads the config first. The shared
session reader is agent_sessions.py beside this file. Standard library only.
"""
import os, sys

sys.dont_write_bytecode = True      # import leaves no __pycache__ beside the harness
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import agent_sessions  # noqa: E402
from agent_sessions import *  # noqa: E402,F401,F403  # the shared reader, as one program

import argparse, glob, json, os, re, shutil, signal, subprocess, sys, time, unicodedata
from datetime import datetime, timezone

PROG = "status-board"
agent_sessions.PROG = PROG
WIDTH = 100                 # columns; lines are cut to fit, never wrapped
PR_FIELDS = "number,title,isDraft,statusCheckRollup,updatedAt,headRefName,reviewDecision"
PR_ROWS = 10                # PR lines per project
STATUS_ROWS = 12            # lines of one project's scarce-run status
SUB_ROWS = 5                # subagent lines per session, most recently written first
DETAIL = " " * 23           # indent of a session's second line, under its name
DIGEST_MAX = 1500           # characters of --digest
RECAP_CHARS = 100           # characters of a session's recap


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
        if item.get("key", "").startswith("quota-"):
            continue    # opened by --quota-alert: the window's line below says where it stands now
        board["needs"].append({"age": since(now, item.get("time")), "tag": "ask", "key": item.get("key", ""),
                               "project": item.get("project") or "-", "text": item.get("text", "")})
    board["others"] = other_clis()
    board["quota"] = plan_windows(now, board["unchecked"])
    for window in board["quota"]:
        if window["state"] in ("fast", "runaway", "critical"):
            board["needs"].append({"age": window["age"], "tag": "quota", "key": "", "project": "plan",
                                   "text": quota_brief(window, now)})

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

    board["window"] = int_setting("BOARD_SESSION_WINDOW_MIN", 15)
    board["budget"] = int_setting("BOARD_CONTEXT_BUDGET", 150000)
    if not reads_claude():
        board["sessions"], board["registry"], board["sessions_skipped"] = None, False, "BOARD_CLIS leaves it out"
    else:
        try:
            transcripts, sessions_dir = session_dirs()
            board["sessions"], board["registry"] = running_sessions(transcripts, sessions_dir, board["window"] * 60, now)
            board["sessions_skipped"] = "no transcripts directory and no session registry"
        except Exception as error:  # the formats are not documented: a surprise there must not take the board down
            board["sessions"], board["registry"] = None, False
            board["sessions_skipped"] = "could not read the session files: %s" % type(error).__name__
    board["other_sessions"] = []
    if board["others"]:
        rows = adapter_rows(now, board["window"] * 60, board["unchecked"])
        board["other_sessions"] = nest_rows(cli_labels(label_rows(rows, {})))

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


def session_counts(board, sessions=None):
    """(main sessions, subagents, over budget, stale) of Claude's sessions, or of the rows given."""
    sessions = (board["sessions"] or []) if sessions is None else sessions
    subs = [sub for row in sessions for sub in row["subs"]]
    over = sum(1 for row in sessions + subs
               if row["context"] is not None and row["context"] > row.get("budget", board["budget"]))
    return len(sessions), len(subs), over, sum(1 for row in sessions if row["stale"])


def cli_counts(board):
    """The sessions lines with other CLIs: one per CLI that BOARD_CLIS lists."""
    parts = []
    if reads_claude():
        if board["sessions"] is None:
            parts.append("claude skipped (%s)" % board["sessions_skipped"])
        elif not board["sessions"]:
            parts.append("claude none alive, none written in the last %d min" % board["window"])
        else:
            mains, subs, over, stale = session_counts(board)
            parts.append("claude %d main (alive%s or written in the last %d min), %d sub%s%s"
                         % (mains, "" if board["registry"] else ": no registry", board["window"], subs,
                            ", %d OVER %dk" % (over, board["budget"] // 1000) if over else "",
                            ", %d STALE" % stale if stale else ""))
    for cli in board["others"]:
        rows = [row for row in board["other_sessions"] if row["cli"] == cli]
        if not rows:
            parts.append("%s none written in the last %d min" % (cli, board["window"]))
            continue
        mains, subs, over, stale = session_counts(board, rows)
        parts.append("%s %d (written in the last %d min), %d sub%s%s"
                     % (cli, mains, board["window"], subs,
                        ", %d OVER %dk" % (over, context_budget(cli) // 1000) if over else "",
                        ", %d STALE" % stale if stale else ""))
    return parts


def context_cells(row, budget):
    if row["context"] is None:
        return cell("?", 5, True) + "     "
    over = row["context"] > row.get("budget", budget)
    return cell("%dk" % round(row["context"] / 1000.0), 5, True) + (" OVER" if over else "     ")


def status_cell(row):
    if not row["status"]:
        return "?" if row.get("cli") else "-"
    return row["status"] + (" STALE" if row["stale"] else " " + age(row["status_age"]))


def newest_write(row):
    """The age of a session's or one of its subagents' latest write: the order of the rows."""
    return min([a for a in [row["age"]] + [sub["age"] for sub in row["subs"]] if a is not None] or [float("inf")])


def screen(board, opts, now):
    """The board as (style, text) lines."""
    out = []

    def add(text="", style=""):
        out.append((style, text))

    stamp = time.strftime("%Y-%m-%d %H:%M:%S %Z", time.localtime(now))
    every = "   every %ds, Ctrl-C to leave" % opts.watch if opts.watch else ""
    add("STATUS BOARD   %s   %d project(s)%s" % (stamp, len(board["projects"]), every), "title")
    for window in board["quota"]:
        if window["state"] != "unknown":
            add("QUOTA " + quota_line(window, now, WIDTH - len("QUOTA ")), QUOTA_STYLE.get(window["state"], ""))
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
    rows = board["sessions"] or []
    if board["others"]:
        rows = sorted(rows + board["other_sessions"], key=newest_write)
        for part in cli_counts(board):
            add("  sessions: " + part)
    elif board["sessions"] is None:
        add("  sessions: skipped (%s)" % board["sessions_skipped"], "dim")
    elif not board["sessions"]:
        add("  sessions: none alive, none written in the last %d min" % board["window"])
    else:
        mains, subs, over, stale = session_counts(board)
        add("  sessions: %d main (alive%s or written in the last %d min), %d sub%s%s"
            % (mains, "" if board["registry"] else ": no registry", board["window"], subs,
               ", %d OVER %dk" % (over, board["budget"] // 1000) if over else "",
               ", %d STALE" % stale if stale else ""))
    if rows:
        add("      CTX         AGE  %s NAME, then project, branch and PR" % cell("STATUS", 11), "dim")
        for row in rows:
            add("    %s %s  %s %s" % (context_cells(row, board["budget"]), cell(age(row["age"]), 6, True),
                                      cell(status_cell(row), 11), row.get("label") or row["title"]))
            where = [row["project"], row["branch"], row.get("cli") or ("main(bg)" if row["kind"] == "bg" else "main"),
                     "PR#%d" % row["pr"] if row["pr"] else "", "agents:%d" % row["pending"] if row["pending"] else "",
                     "was %s" % row["was"][:8] if row["was"] else "",
                     "also pid %s" % ",".join(str(pid) for pid in row["also_pids"]) if row["also_pids"] else ""]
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


STYLES = {"title": "1", "head": "1", "hot": "1;31", "warn": "1;33", "dim": "2"}
QUOTA_STYLE = {"fast": "warn", "runaway": "hot", "critical": "hot"}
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
    head = ["status board %s" % time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime(now))]
    head += ["quota " + quota_line(window, now) for window in board["quota"] if window["state"] != "unknown"]
    head.append("NEEDS YOU (%d)" % len(needs))
    items = ["- %s %s %s: %s" % (age(n["age"]), n["tag"], clip(n["project"], 24), clip(n["text"], 140)) for n in needs]
    if board["sessions"] is None:
        sessions = "sessions skipped"
    else:
        mains, subs, over, stale = session_counts(board)
        sessions = "%d session(s), %d subagent(s)%s%s" % (mains, subs, ", %d over budget" % over if over else "",
                                                          ", %d stale" % stale if stale else "")
    if board["others"]:
        parts = ["claude " + sessions] if reads_claude() else []
        for cli in board["others"]:
            mains, subs, over, stale = session_counts(board, [row for row in board["other_sessions"] if row["cli"] == cli])
            parts.append("%s %d session(s), %d subagent(s)%s%s" % (cli, mains, subs, ", %d over budget" % over if over else "",
                                                                    ", %d stale" % stale if stale else ""))
        sessions = "; ".join(parts)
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


def quota_alert(now):
    """One needs-you push per plan window that is critical or runaway, and fast only with
    BOARD_QUOTA_ALERT_FAST=1. The key names the window, its reset time (to the minute) and the
    state, and a runaway's also the day, and notify.sh keeps the item open, so each state of a
    window is pushed once (a runaway at most once a day)."""
    notify = os.environ.get("STATUS_BOARD_NOTIFY") or ""
    states = ("critical", "runaway") + (("fast",) if setting("BOARD_QUOTA_ALERT_FAST", "0") == "1" else ())
    for window in plan_windows(now):
        if window["state"] not in states:
            continue
        if not os.path.isfile(notify):
            print("status-board: not sent, no notify.sh beside this script")
            continue
        times = ["%s %s" % (word, time.strftime("%Y-%m-%d %H:%M %Z", time.localtime(window[key])).strip())
                 for word, key in (("out", "out"), ("resets", "resets")) if window[key] is not None]
        text = "; ".join(part for part in (quota_brief(window, now), ", ".join(quota_paces(window)), ", ".join(times))
                         if part)
        key = "quota-%s-%d-%s" % (window.get("key", window["name"]), round(window["resets"] / 60.0) * 60, window["state"])
        if window["state"] == "runaway":
            key += time.strftime("-%Y%m%d", time.localtime(now))
        code, out, err = run(["sh", notify, "send", "--kind", "needs-you", "--project", "quota", "--key", key, text],
                             timeout=60)
        said = [clean(line) for line in (out + err).splitlines() if line.strip()]
        print("\n".join(said) if said else "status-board: notify.sh said nothing (%s)"
              % ("exit %d" % code if code is not None else "it did not run"))
    return 0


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
    parser.add_argument("--quota-alert", action="store_true",
                        help="no board: push a plan window that is FAST or CRITICAL through notify.sh")
    parser.add_argument("--no-gh", action="store_true", help="no GitHub calls; the PRS section is skipped")
    parser.add_argument("--plain", action="store_true", help="no colour")
    parser.add_argument("--config", metavar="FILE", help="config file (a sourced shell file)")
    opts = parser.parse_args()
    if opts.watch is not None and opts.watch < 1:
        parser.error("--watch needs a whole number of seconds, 1 or more")
    if opts.watch and opts.digest:
        parser.error("--watch and --digest do not go together")
    if opts.quota_alert and (opts.watch or opts.digest):
        parser.error("--quota-alert goes with neither --watch nor --digest")
    for name in ("BOARD_SESSION_WINDOW_MIN", "BOARD_CONTEXT_BUDGET", "BOARD_GH_CACHE_SEC",
                 "BOARD_QUOTA_CRITICAL_HOURS", "BOARD_QUOTA_CRITICAL_PCT"):
        int_setting(name, 0)
    os.environ.update({"GIT_OPTIONAL_LOCKS": "0", "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1"})
    if hasattr(signal, "SIGPIPE"):
        signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    colour = sys.stdout.isatty() and not opts.plain and not os.environ.get("NO_COLOR")
    if opts.quota_alert:
        return quota_alert(clock())
    if opts.digest:
        now = clock()
        print(digest(gather(opts, now), now))
        return 0
    if opts.watch:
        return watch(opts, colour)
    print("\n".join(frame(opts, colour)))
    return 0


sys.exit(main())
