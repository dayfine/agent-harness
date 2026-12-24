#!/usr/bin/env python3
# harness: reusable
"""The per-session processor and memory budget behind machine-watch.sh.

It says which agent session each process belongs to, what a session uses against its budget, and
which processes to lower when a session stays over. This is a soft guard: it lowers priority and
reports; it never stops a process and caps nothing. The manual is the header of machine-watch.sh;
the design is docs/design/scarce-runs-and-meter.md, "The session budget".
"""
import json
import os
import re
import subprocess

LOWEST = 19               # the lowest priority setpriority takes; macOS shows some processes at 20
CONSECUTIVE = 1800        # an earlier check older than this is not the check before
MIN_APART = 60            # two checks closer than this are one: `ps` averages over about a minute
SESSION_VARIABLE = "CLAUDE_CODE_SESSION_ID"
SESSION_ID = r"[0-9A-Za-z][0-9A-Za-z-]{7,63}"
# The agent CLI's own process is never lowered: the session would answer late. Only the process
# itself: what it started counts, or nothing would.
AGENT_CLI = re.compile(r"^(?:\S*/)?(?:claude|codex|agy)(?:\s|$)")
# MACHINE_EXEMPT_PATTERNS: programs that drive or show hardware in real time, and everything they
# started. Anchored at the program, so a job that only names such a folder is not exempt.
EXEMPT_PATTERNS = (r"^(?:\S*/)?(?:gamepilot(?:_daemon\S*|\.exe)?|gp-\S+\.exe)(?:\s|$)"
                   r"|^(?:\S*/)?(?:sh|bash|dash|zsh)\s+\S*(?:scarce-run|lablock|daemon_via_launchd|daemon_b)\.sh(?:\s|$)")


# ---------- which session a process belongs to ----------

def session_id_in(text, command):
    """The session id in one line of `ps -E`: the command line, then the environment, joined by
    blanks. The command line is cut off first, since it may name the variable too. "" when the
    line does not start with it (the process changed), or when the values found disagree."""
    if not text.startswith(command):
        return ""
    found = set(re.findall(r"(?<!\S)%s=(%s)(?!\S)" % (SESSION_VARIABLE, SESSION_ID), text[len(command):]))
    return found.pop() if len(found) == 1 else ""


def environment_sessions(procs, ps_text=None, proc_root="/proc"):
    """{pid: session id} for the processes whose environment names one. An environment holds
    secrets: only the id leaves this function, and nothing it reads is printed, logged or kept.
    macOS hides the environment of its own programs (sh, zsh, sleep), and every system that of
    other users' processes; those are left out."""
    found = {}
    if ps_text is None and os.path.isdir(os.path.join(proc_root, "self")):
        prefix = (SESSION_VARIABLE + "=").encode()
        for proc in procs:
            try:
                with open(os.path.join(proc_root, str(proc["pid"]), "environ"), "rb") as f:
                    values = [item[len(prefix):] for item in f.read().split(b"\0") if item.startswith(prefix)]
            except OSError:
                continue
            value = values[0].decode("ascii", "replace") if values else ""
            if re.fullmatch(SESSION_ID, value):
                found[proc["pid"]] = value
        return found
    if ps_text is None:
        if not procs:
            return found
        try:
            ps_text = subprocess.run(["ps", "-Eww", "-o", "pid=,command=", "-p", ",".join(str(proc["pid"]) for proc in procs)],
                                     stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=60,
                                     encoding="utf-8", errors="replace").stdout
        except (OSError, subprocess.SubprocessError):
            return found
    commands = {proc["pid"]: proc["command"] for proc in procs}
    for line in ps_text.splitlines():
        pid, _, rest = line.strip().partition(" ")
        if pid.isdigit() and int(pid) in commands:
            session = session_id_in(rest.lstrip(), commands[int(pid)])
            if session:
                found[int(pid)] = session
    return found


def up(pid, parent):
    """The process and those above it, at most 64."""
    hops = 0
    while pid in parent and hops < 64:
        yield pid
        pid, hops = parent[pid], hops + 1


def owners(procs, sessions, environ=None):
    """{pid: session} by the nearest session process above it, itself included; failing that, by
    the nearest process above it whose environment names a session. environ is {pid: session}.
    A process with neither is left out."""
    parent, owner = {proc["pid"]: proc["ppid"] for proc in procs}, {}
    for pid in parent:
        for known in (sessions, environ or {}):
            session = next((known[above] for above in up(pid, parent) if above in known), None)
            if session is not None:
                owner[pid] = session
                break
    return owner


# ---------- what a session uses ----------

def exempt_pids(procs, sessions, patterns):
    """The processes never lowered: the agent CLI's own, those matching patterns, and what those
    started. The walk up stops at a session's process."""
    matcher = re.compile(patterns) if patterns else None
    parent, command = {proc["pid"]: proc["ppid"] for proc in procs}, {proc["pid"]: proc["command"] for proc in procs}
    exempt = set()
    for pid in parent:
        if pid in sessions or AGENT_CLI.search(command[pid]):
            exempt.add(pid)
            continue
        for above in up(pid, parent):
            if above in sessions:
                break
            if matcher and matcher.search(command[above]):
                exempt.add(pid)
                break
    return exempt


def usage(procs, owner, exempt):
    """{session: {cpu, mem, can_lower: its processes that are neither exempt nor at the lowest
    priority already, busiest first; pressing: their processor use, which the budget is held to}}"""
    rows = {}
    for proc in procs:
        if proc["pid"] not in owner:
            continue
        row = rows.setdefault(owner[proc["pid"]], {"cpu": 0.0, "mem": 0, "pressing": 0.0, "can_lower": [], "procs": []})
        row["cpu"] += proc["cpu"]
        row["mem"] += proc["rss"]
        row["procs"].append(proc)
        if proc["pid"] not in exempt and proc["nice"] < LOWEST:
            row["pressing"] += proc["cpu"]
            row["can_lower"].append(proc)
    for row in rows.values():
        row["can_lower"].sort(key=lambda proc: -proc["cpu"])
    return rows


def over(row, cpu_budget, mem_budget):
    """Which budgets a session is over: a set of "cpu" and "mem". A budget of 0 is none."""
    found = set()
    if cpu_budget and row["pressing"] > cpu_budget:
        found.add("cpu")
    if mem_budget and row["mem"] > mem_budget:
        found.add("mem")
    return found


def to_lower(row, cpu_budget):
    """The busiest processes to lower, so that the rest fits the budget."""
    chosen, left = [], row["pressing"]
    for proc in row["can_lower"]:
        if left <= cpu_budget:
            break
        chosen.append(proc)
        left -= proc["cpu"]
    return chosen


# ---------- two checks in a row ----------

def staying_over(state, now_over, now):
    """(the sessions over the same budget on the check before as well, {session: set}; the new
    state). state is {"session kind": [first seen over, last seen over]}."""
    staying, kept = {}, {}
    for session, kinds in now_over.items():
        for kind in kinds:
            key = "%s %s" % (session, kind)
            first, last = state.get(key) or (now, now)
            if not 0 <= now - last <= CONSECUTIVE:
                first = now
            kept[key] = [first, now]
            if now - first >= MIN_APART:
                staying.setdefault(session, set()).add(kind)
    return staying, kept


def read_state(path):
    try:
        with open(path, encoding="utf-8") as f:
            state = json.load(f)
        return {key: (float(value[0]), float(value[1])) for key, value in state.items()}
    except (OSError, ValueError, TypeError, AttributeError, IndexError, KeyError):
        return {}


def write_state(path, state):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path + ".new", "w", encoding="utf-8") as f:
        json.dump(state, f)
    os.replace(path + ".new", path)


# ---------- acting ----------

def lower(proc):
    """Set a process to the lowest priority. True when done. Only root can raise it again. The
    command line is read once more first, since a process id is used again after its end."""
    try:
        seen = subprocess.run(["ps", "-ww", "-o", "command=", "-p", str(proc["pid"])], stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, timeout=10, encoding="utf-8", errors="replace").stdout
    except (OSError, subprocess.SubprocessError):
        return False
    if seen.strip() != proc["command"].strip():
        return False
    try:    # Linux keeps a priority per thread
        targets = [int(name) for name in os.listdir("/proc/%d/task" % proc["pid"])]
    except OSError:
        targets = [proc["pid"]]
    done = False
    for target in targets:
        try:
            os.setpriority(os.PRIO_PROCESS, target, LOWEST)
            done = True
        except OSError:
            continue
    return done


def brief(command):
    """A process in a few words: its program and first argument that is no option, without
    folders. The rest of a command line can hold a secret, and this text is pushed."""
    words = command.split()
    named = [word for word in words[1:2] if not word.startswith("-") and "=" not in word]
    return " ".join(os.path.basename(word.rstrip("/")) for word in words[:1] + named)[:60]
