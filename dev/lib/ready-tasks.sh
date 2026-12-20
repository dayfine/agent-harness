#!/bin/sh
# harness: reusable
# ready-tasks.sh — which tracked tasks can run now, for each scarce resource.
#
# When a target on a scarce resource is parked, what happens next depends on
# the task graph: if another ready task can use the resource, run that; if
# the parked target blocks everything that could use it, scarce runs stop and
# the human is told. This script makes "what is ready next" a lookup. It reads
# the project's tracker and the scarce-run ledger and writes to neither.
# Rules: .agents/rules/task-graph.md.
#
# usage:
#   ready-tasks.sh [list] [--resource R] [--format table|tsv]
#   ready-tasks.sh next --resource R
#   ready-tasks.sh why TASK
#   ready-tasks.sh check
#   every command: [--config FILE] [--source issues|file] [--no-ledger] [--refresh]
#   -h or --help prints this.
#
# A task has an id, a title, a state (open, done or dropped) and:
#   needs     the ids that must be done first
#   resource  the scarce resources it uses (none: it runs anywhere)
#   targets   the scarce-run ledger targets that belong to it
#   lane      optional: who works it
#
# Sources:
#   file    a tab-separated file. The first line is the header
#             id  title  state  needs  resource  targets  lane
#           and each later line is one task. Lists are comma-separated; `-`
#           or nothing is an empty list. File order is priority order.
#   issues  the forge's issues, read with one `gh issue list`. The id is #N, a
#           closed issue is done, and priority order is ascending number. The
#           fields are lines of the issue body, in any letter case, at the
#           start of a line or after a list marker:
#             Needs: #12, #15
#             Resource: device-a
#             Targets: a.01, a.02
#             Lane: x
#           Lines in a code fence or an HTML comment are skipped. A reference
#           to another repository (owner/repo#3) is never fetched: it counts
#           as an unknown need. With TASKS_LABEL only issues with that label
#           are listed, but a need may name any issue.
#
# Each open task is in one state:
#   parked   one of its targets has a `park` event in the ledger with no later
#            `unpark`
#   blocked  not parked, and a need is not done. A need on an id the tracker
#            does not have, or on a dropped task, blocks too.
#   ready    every need is done and it is not parked
# An unmet need is printed as its id, with a prefix when it is not simply
# open: parked:<id>, unknown:<id> or dropped:<id>.
#
#   list   three groups: READY by resource (tasks with no resource under
#          `(any)`), PARKED with since when and the parked targets, BLOCKED
#          with the unmet needs. --resource R keeps the tasks that use R.
#          --format tsv prints one line per open task under a header line:
#            state  id  resource  lane  unmet  parked_targets  since  title
#   next   the call to make after a park. Prints `id<TAB>title` of the first
#          ready task that uses R and exits 0. When none is ready it prints one
#          line that says why (how many are parked, blocked behind a parked
#          task, or waiting for ready work elsewhere) and exits 1.
#   why    the chain of needs that keeps TASK from being ready, down to the
#          first parked task or open task with nothing in its way. For an
#          issue, 12 means #12.
#   check  validates the tracker: exit 2 on a cycle in needs among open tasks,
#          a duplicate id, a malformed header or row, or an unknown state.
#          Unknown needs and parked targets that no task claims are warnings.
#          Every other command runs the same validation first.
#
# Config: a shell file, sourced: --config, else READY_TASKS_CONF, else
# dev/ready-tasks.conf in this worktree, else the one in the main worktree.
# What the file sets wins over the environment; a flag wins over both.
# Keys (dev/ready-tasks.conf.example):
#   TASKS_SOURCE     file when TASKS_FILE exists, else issues
#   TASKS_FILE       default dev/tasks.tsv; a relative path starts at the
#                    worktree's top folder
#   TASKS_REPO       owner/repo; default: the slug of the remote `origin`
#   TASKS_LABEL      optional: list only issues with this label
#   TASKS_LIMIT      issues to read, newest first; default 500
#   TASKS_CACHE_SEC  default 120. The issue list is kept that long under
#                    ${XDG_STATE_HOME:-$HOME/.local/state}/agent-harness/ready-tasks/
#                    --refresh reads it again now; 0 keeps nothing.
# The ledger is the one dev/lib/scarce-run.sh writes, found the same way:
# SCARCE_LEDGER from dev/scarce-run.conf (SCARCE_RUN_CONF), else
# ${XDG_STATE_HOME:-$HOME/.local/state}/agent-harness/<name>/scarce-runs.tsv
# where <name> is the main worktree's folder. With no ledger nothing is
# parked, and one line on stderr says so. --no-ledger does not look for it.
# env: GH (default gh), the gh executable.
#
# Needs python3. gh is needed only for the issues source, and git only to find
# the repository's top folder and the default TASKS_REPO.
#
# Exit: 0 ok, 1 nothing ready (next), 2 bad tracker data, 3 no answer (the
# tracker or the ledger could not be read: no gh, gh failed, no tasks file; or
# the script itself failed), 4 usage or config. Only 1 means "nothing ready".
set -eu

PROG=ready-tasks
UNREADABLE_RC=3
USAGE_RC=4

_die() { echo "$PROG: $1" >&2; exit "${2:-$USAGE_RC}"; }
_help() { awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "$0"; }

_number() { # value, key
  case "$1" in '' | *[!0-9]*) _die "config: $2 is a whole number, got '$1'" ;; esac
}

# REPO_ROOT is this worktree's top folder (the current folder outside git) and
# MAIN_ROOT the main worktree's, as dev/lib/scarce-run.sh finds them.
_roots() {
  REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || REPO_ROOT=$PWD
  MAIN_ROOT=$REPO_ROOT
  common=$(git rev-parse --git-common-dir 2>/dev/null) || common=
  [ -z "$common" ] || MAIN_ROOT=$(cd "$common/.." && pwd)
}

# The path of the scarce-run ledger. This is the one place that resolves it;
# keep it in step with _load_conf in dev/lib/scarce-run.sh. The config is
# sourced in a subshell, so nothing else it sets reaches this script.
_ledger_path() (
  # shellcheck disable=SC2034  # the config file may use it
  SCARCE_REPO_ROOT=$REPO_ROOT
  conf=${SCARCE_RUN_CONF:-}
  if [ -n "$conf" ]; then
    [ -f "$conf" ] || _die "no config file: $conf (SCARCE_RUN_CONF)"
    case "$conf" in */*) ;; *) conf=./$conf ;; esac
  elif [ -f "$REPO_ROOT/dev/scarce-run.conf" ]; then
    conf=$REPO_ROOT/dev/scarce-run.conf
  elif [ -f "$MAIN_ROOT/dev/scarce-run.conf" ]; then
    conf=$MAIN_ROOT/dev/scarce-run.conf
  fi
  # shellcheck disable=SC1090
  [ -z "$conf" ] || . "$conf" > /dev/null
  printf '%s\n' "${SCARCE_LEDGER:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-harness/$(basename "$MAIN_ROOT")/scarce-runs.tsv}"
)

# owner/repo of the remote `origin`; nothing when there is none.
_origin_slug() {
  url=$(git remote get-url origin 2>/dev/null) || return 0
  printf '%s\n' "$url" | sed -E -e 's#/+$##' -e 's#\.git$##' -e 's#^.*[:/]([^/:]+/[^/:]+)$#\1#'
}

O_cmd=; O_task=; O_resource=; O_format=table; O_config=; O_source=; O_no_ledger=; O_refresh=
while [ $# -gt 0 ]; do
  case "$1" in
    -h | --help) _help; exit 0 ;;
    --resource | --format | --config | --source)
      [ $# -ge 2 ] || _die "$1 needs a value"
      case "$1" in
        --resource) O_resource=$2 ;;
        --format) O_format=$2 ;;
        --config) O_config=$2 ;;
        --source) O_source=$2 ;;
      esac
      shift 2
      ;;
    --no-ledger) O_no_ledger=1; shift ;;
    --refresh) O_refresh=1; shift ;;
    -*) _die "unknown option: $1 (--help for usage)" ;;
    *)
      if [ -z "$O_cmd" ]; then
        case "$1" in
          list | next | why | check) O_cmd=$1 ;;
          *) _die "unknown command: $1 (list, next, why or check; --help for usage)" ;;
        esac
      elif [ "$O_cmd" = why ] && [ -z "$O_task" ]; then
        O_task=$1
      else
        _die "unexpected argument: $1"
      fi
      shift
      ;;
  esac
done
O_cmd=${O_cmd:-list}
case "$O_format" in table | tsv) ;; *) _die "--format must be table or tsv" ;; esac
case "$O_source" in '' | issues | file) ;; *) _die "--source must be issues or file" ;; esac
[ "$O_cmd" != next ] || [ -n "$O_resource" ] || _die "next needs --resource R"
[ "$O_cmd" != why ] || [ -n "$O_task" ] || _die "why needs a task id"

_roots
conf=${O_config:-${READY_TASKS_CONF:-}}
if [ -n "$conf" ]; then
  [ -f "$conf" ] || _die "no config file: $conf"
  case "$conf" in */*) ;; *) conf=./$conf ;; esac
elif [ -f "$REPO_ROOT/dev/ready-tasks.conf" ]; then
  conf=$REPO_ROOT/dev/ready-tasks.conf
elif [ -f "$MAIN_ROOT/dev/ready-tasks.conf" ]; then
  conf=$MAIN_ROOT/dev/ready-tasks.conf
fi
if [ -n "$conf" ]; then
  # A file that does not load would end the script with the shell's own exit
  # code, so it is tried in a subshell first.
  # shellcheck disable=SC1090
  (. "$conf") > /dev/null 2>&1 || _die "config: $conf does not load as a shell file (try: sh -n $conf)"
  # shellcheck disable=SC1090
  . "$conf"
fi

TASKS_FILE=${TASKS_FILE:-dev/tasks.tsv}
case "$TASKS_FILE" in /*) ;; *) TASKS_FILE=$REPO_ROOT/$TASKS_FILE ;; esac
TASKS_SOURCE=${O_source:-${TASKS_SOURCE:-}}
if [ -z "$TASKS_SOURCE" ]; then
  TASKS_SOURCE=issues
  [ ! -f "$TASKS_FILE" ] || TASKS_SOURCE='file'
fi
case "$TASKS_SOURCE" in
  issues | file) ;;
  *) _die "config: TASKS_SOURCE must be issues or file, got '$TASKS_SOURCE'" ;;
esac
TASKS_LIMIT=${TASKS_LIMIT:-500}
TASKS_CACHE_SEC=${TASKS_CACHE_SEC:-120}
_number "$TASKS_LIMIT" TASKS_LIMIT
_number "$TASKS_CACHE_SEC" TASKS_CACHE_SEC
TASKS_REPO=${TASKS_REPO:-}
if [ "$TASKS_SOURCE" = issues ] && [ -z "$TASKS_REPO" ]; then
  TASKS_REPO=$(_origin_slug)
  [ -n "$TASKS_REPO" ] || _die "cannot tell which repository holds the issues: git finds no remote named origin here. Set TASKS_REPO=owner/repo in dev/ready-tasks.conf, or list the tasks in $TASKS_FILE" "$UNREADABLE_RC"
fi
RT_LEDGER=
[ -n "$O_no_ledger" ] || RT_LEDGER=$(_ledger_path) \
  || _die "cannot tell where the scarce-run ledger is: dev/scarce-run.conf did not load (--no-ledger skips it)"
command -v python3 > /dev/null 2>&1 || _die "python3 is needed and was not found" "$UNREADABLE_RC"

export RT_LEDGER
export RT_CMD="$O_cmd" RT_TASK="$O_task" RT_RESOURCE="$O_resource" RT_FORMAT="$O_format" RT_REFRESH="$O_refresh"
export RT_SOURCE="$TASKS_SOURCE" RT_FILE="$TASKS_FILE" RT_REPO="$TASKS_REPO" RT_LABEL="${TASKS_LABEL:-}"
export RT_LIMIT="$TASKS_LIMIT" RT_CACHE_SEC="$TASKS_CACHE_SEC" RT_GH="${GH:-gh}"
export RT_CACHE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/agent-harness/ready-tasks"

# -I: the current folder is not on the module path, so a file there named like
# a standard module cannot be loaded in its place.
exec python3 -I - << 'PY'
import json
import os
import re
import signal
import subprocess
import sys
import time

ENV = os.environ
CMD = ENV["RT_CMD"]
WANTED = ENV.get("RT_TASK", "")
RESOURCE = ENV.get("RT_RESOURCE", "")
FORMAT = ENV.get("RT_FORMAT", "table")
REFRESH = ENV.get("RT_REFRESH", "") == "1"
SOURCE = ENV["RT_SOURCE"]
FILE = ENV.get("RT_FILE", "")
REPO = ENV.get("RT_REPO", "")
LABEL = ENV.get("RT_LABEL", "")
LIMIT = int(ENV.get("RT_LIMIT", "500"))
CACHE_SEC = int(ENV.get("RT_CACHE_SEC", "120"))
CACHE_DIR = ENV.get("RT_CACHE_DIR", "")
LEDGER = ENV.get("RT_LEDGER", "")
GH = ENV.get("RT_GH", "gh")

PROG = "ready-tasks"
NOTHING_RC, BAD_RC, UNREADABLE_RC, USAGE_RC = 1, 2, 3, 4
WIDTH = 100
MIN_TITLE = 16
MAX_NAMED = 3  # ids named in one line before "and N more"
MAX_ROWS = 20  # tasks printed in one group of the table
MAX_WHY = 30  # lines of a chain that why prints
MAX_INDENT = 10
COLUMNS = ["id", "title", "state", "needs", "resource", "targets", "lane"]
STATES = ("open", "done", "dropped")
EMPTY = ("", "-", "none")

for stream in (sys.stdout, sys.stderr):
    try:
        stream.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
if hasattr(signal, "SIGPIPE"):
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)  # `list | head` ends quietly


def note(text):
    print("%s: %s" % (PROG, text), file=sys.stderr)


def die(text, rc):
    note(text)
    sys.exit(rc)


class Task:
    def __init__(self, tid, title, state, needs, resource, targets, lane, listed=True):
        self.id = tid
        self.title = " ".join(title.split())
        self.state = state
        self.needs = needs
        self.resource = resource
        self.targets = targets
        self.lane = lane
        self.listed = listed  # False: known for needs, never printed as a task


TASKS = {}  # id -> Task
ORDER = []  # ids in priority order
PARKED = {}  # ledger target -> time of the park event that still holds
BEHIND = {}  # open task id -> what its chain of needs ends at: parked, unknown, dropped, ready
READY_LEAF = {}  # blocked task id -> ready tasks at the end of its chain


def add(items, value):
    if value.lower() not in EMPTY and value not in items:
        items.append(value)


def words(value, pattern):
    out = []
    for word in re.split(pattern, value):
        add(out, word.strip())
    return out


# ---- source: file ----------------------------------------------------------

def load_file(problems):
    try:
        with open(FILE, encoding="utf-8-sig", errors="replace") as f:
            lines = [line.rstrip("\r") for line in f.read().split("\n")]
    except FileNotFoundError:
        die("no tasks file: %s (TASKS_FILE). Create it, or use --source issues" % FILE, UNREADABLE_RC)
    except OSError as e:
        die("cannot read the tasks file %s: %s" % (FILE, e.strerror), UNREADABLE_RC)
    if not lines or lines[0].rstrip("\t ").split("\t") != COLUMNS:
        problems.append("%s:1: the header must be these tab-separated names: %s" % (FILE, " ".join(COLUMNS)))
        return
    first = {}
    for number, line in enumerate(lines[1:], 2):
        if not line.strip():
            continue
        where = "%s:%d" % (FILE, number)
        cells = [cell.strip() for cell in line.split("\t")]
        if len(cells) > len(COLUMNS):
            problems.append("%s: %d fields, the header has %d" % (where, len(cells), len(COLUMNS)))
            continue
        tid, title, state, needs, resource, targets, lane = cells + [""] * (len(COLUMNS) - len(cells))
        if not tid:
            problems.append("%s: no id" % where)
        elif tid in first:
            problems.append("%s: duplicate id %s (first on line %d)" % (where, tid, first[tid]))
        elif state not in STATES:
            first[tid] = number
            problems.append("%s: unknown state '%s' for %s (open, done or dropped)" % (where, state, tid))
        else:
            first[tid] = number
            ORDER.append(tid)
            TASKS[tid] = Task(tid, title, state, words(needs, ","), words(resource, ","),
                              words(targets, ","), "" if lane.lower() in EMPTY else lane)


# ---- source: issues --------------------------------------------------------

FIELD = re.compile(
    r"^\s*(?:[-*+]\s+)?(?:\*\*|__)?(needs|resources?|targets?|lane)(?:\*\*|__)?\s*:(?:\*\*|__)?\s*(.*)$", re.I)
REF = re.compile(r"https?://[^\s/]+/([\w.-]+/[\w.-]+)/(?:issues|pull)/(\d+)|([\w.-]+/[\w.-]+)?#(\d+)")
FENCE = re.compile(r"^\s*(```|~~~)")
COMMENT = re.compile(r"<!--.*?-->", re.S)


def body_fields(body, own):
    """The Needs, Resource, Targets and Lane lines of one issue body."""
    needs, resource, targets, lane = [], [], [], ""
    fenced = False
    for line in COMMENT.sub("", body).replace("\r", "").split("\n"):
        if FENCE.match(line):
            fenced = not fenced
            continue
        m = None if fenced else FIELD.match(line)
        if not m:
            continue
        key = m.group(1).lower()
        value = m.group(2).replace("`", "").strip()
        if key == "needs":
            for ref in REF.finditer(value):
                repo = ref.group(1) or ref.group(3)
                number = ref.group(2) or ref.group(4)
                add(needs, "#" + number if not repo or repo.lower() == own else "%s#%s" % (repo, number))
        elif key == "lane":
            lane = "" if value.lower() in EMPTY else " ".join(value.split())
        else:
            for word in words(value, r"[,\s]+"):
                add(resource if key.startswith("resource") else targets, word)
    return needs, resource, targets, lane


def cached_issues(cache):
    if REFRESH or CACHE_SEC <= 0:
        return None
    try:
        age = time.time() - os.path.getmtime(cache)
        if not 0 <= age < CACHE_SEC:
            return None
        with open(cache, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, list) else None


def fetch_issues():
    """The issue list as gh prints it, from the cache when that is fresh."""
    cache = os.path.join(CACHE_DIR, "%s.%d.json" % (re.sub(r"[^A-Za-z0-9._-]+", "__", REPO), LIMIT))
    data = cached_issues(cache)
    if data is not None:
        return data
    args = [GH, "issue", "list", "--repo", REPO, "--state", "all", "--limit", str(LIMIT),
            "--json", "number,title,state,body,labels"]
    try:
        done = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError:
        die("gh was not found (%s), and the issues source reads the tracker with it. Install gh, or list the "
            "tasks in a file (--source file)" % GH, UNREADABLE_RC)
    if done.returncode != 0:
        said = done.stderr.decode("utf-8", "replace").strip().split("\n")[0] or "no message"
        die("gh issue list failed for %s (exit %d): %s" % (REPO, done.returncode, said), UNREADABLE_RC)
    try:
        data = json.loads(done.stdout.decode("utf-8", "replace"))
    except ValueError:
        data = None
    if not isinstance(data, list):
        die("gh issue list for %s did not print a JSON list" % REPO, UNREADABLE_RC)
    if CACHE_SEC > 0:
        try:
            os.makedirs(CACHE_DIR, exist_ok=True)
            tmp = "%s.%d.tmp" % (cache, os.getpid())
            with open(tmp, "wb") as f:
                f.write(done.stdout)
            os.replace(tmp, cache)
        except OSError:
            pass  # no cache: the next call asks gh again
    return data


def load_issues(problems):
    data = [it for it in fetch_issues() if isinstance(it, dict) and isinstance(it.get("number"), int)]
    if len(data) >= LIMIT:
        note("the tracker returned %d issues (TASKS_LIMIT): older ones are cut off, and a need on one shows "
             "as unknown" % len(data))
    own = "/".join(REPO.split("/")[-2:]).lower()
    for it in sorted(data, key=lambda it: it["number"]):
        tid = "#%d" % it["number"]
        state = {"OPEN": "open", "CLOSED": "done"}.get(str(it.get("state") or "").upper())
        if tid in TASKS:
            problems.append("%s: listed twice by gh" % tid)
        elif state is None:
            problems.append("%s: unknown state '%s' (OPEN or CLOSED)" % (tid, it.get("state")))
        else:
            labels = [str(label.get("name") or "").lower() for label in it.get("labels") or []
                      if isinstance(label, dict)]
            needs, resource, targets, lane = body_fields(str(it.get("body") or ""), own)
            ORDER.append(tid)
            TASKS[tid] = Task(tid, str(it.get("title") or ""), state, needs, resource, targets, lane,
                              not LABEL or LABEL.lower() in labels)


# ---- ledger ----------------------------------------------------------------

def read_parked():
    """Fill PARKED: every target with a park event and no later unpark."""
    if not LEDGER:
        return
    try:
        with open(LEDGER, encoding="utf-8", errors="replace") as f:
            lines = [line.rstrip("\r") for line in f.read().split("\n") if line.strip()]
    except FileNotFoundError:
        note("no ledger at %s: nothing is parked" % LEDGER)
        return
    except OSError as e:
        die("cannot read the ledger %s: %s (--no-ledger skips it)" % (LEDGER, e.strerror), UNREADABLE_RC)
    if not lines:
        return
    header = lines[0].split("\t")
    if not all(name in header for name in ("time", "event", "target")):
        die("the ledger %s has no header line with time, event and target; fix it, or pass --no-ledger"
            % LEDGER, BAD_RC)
    at, event, target = header.index("time"), header.index("event"), header.index("target")
    for line in lines[1:]:
        cells = line.split("\t")
        if len(cells) <= max(at, event, target):
            continue
        if cells[event] == "park":
            PARKED.setdefault(cells[target], cells[at])
        elif cells[event] == "unpark":
            PARKED.pop(cells[target], None)


# ---- the graph -------------------------------------------------------------

def parked_targets(task):
    return [t for t in task.targets if t in PARKED]


def unmet(task):
    """The needs that are not done, as (id, mark); mark is parked, unknown, dropped or empty."""
    out = []
    for need in task.needs:
        other = TASKS.get(need)
        if other is None:
            out.append((need, "unknown"))
        elif other.state == "dropped":
            out.append((need, "dropped"))
        elif other.state == "open":
            out.append((need, "parked" if parked_targets(other) else ""))
    return out


def shown(need):
    return "%s:%s" % (need[1], need[0]) if need[1] else need[0]


def open_needs(tid):
    return [n for n in TASKS[tid].needs if n in TASKS and TASKS[n].state == "open"]


def walk():
    """(cycle, order): a cycle of needs among the open tasks a listed task depends on, or those
    tasks with every need before the task that has it."""
    seen, order = {}, []
    for root in ORDER:
        if TASKS[root].state != "open" or not TASKS[root].listed or root in seen:
            continue
        seen[root] = "open"
        path, stack = [root], [iter(open_needs(root))]
        while stack:
            for need in stack[-1]:
                if seen.get(need) == "open":
                    return path[path.index(need):] + [need], None
                if need not in seen:
                    seen[need] = "open"
                    path.append(need)
                    stack.append(iter(open_needs(need)))
                    break
            else:
                stack.pop()
                seen[path[-1]] = "closed"
                order.append(path.pop())
    return None, order


def settle(order):
    """Fill BEHIND and READY_LEAF, needs first."""
    for tid in order:
        task = TASKS[tid]
        if parked_targets(task):
            BEHIND[tid] = {"parked"}
            continue
        kinds, leaves = set(), []
        for need, mark in unmet(task):
            if mark:
                kinds.add(mark)
            elif BEHIND[need]:
                kinds |= BEHIND[need]
                leaves += [leaf for leaf in READY_LEAF.get(need, []) if leaf not in leaves]
            else:
                kinds.add("ready")
                if need not in leaves:
                    leaves.append(need)
        BEHIND[tid] = kinds
        READY_LEAF[tid] = leaves[:MAX_NAMED + 1]


def status(task):
    if task.state != "open":
        return task.state
    if parked_targets(task):
        return "parked"
    return "blocked" if BEHIND[task.id] else "ready"


def since(task):
    return min(PARKED[t] for t in parked_targets(task))


def listed_open(resource=""):
    return [TASKS[tid] for tid in ORDER if TASKS[tid].state == "open" and TASKS[tid].listed
            and (not resource or resource in TASKS[tid].resource)]


def unclaimed():
    claimed = {t for task in TASKS.values() for t in task.targets}
    return [t for t in PARKED if t not in claimed]


def warn_unclaimed():
    for target in unclaimed():
        note("warning: parked target %s (since %s) belongs to no task: add it to a task's targets"
             % (target, PARKED[target]))


# ---- output ----------------------------------------------------------------

def cut(text, width):
    return text if len(text) <= width else text[:max(0, width - 3)] + "..."


def few(ids):
    more = len(ids) - MAX_NAMED
    return ", ".join(ids[:MAX_NAMED]) + (" and %d more" % more if more > 0 else "")


def label(task):
    return ("[%s] " % task.lane if task.lane else "") + task.title


def detail(task):
    if status(task) == "parked":
        return "since %s; targets %s" % (since(task), ", ".join(parked_targets(task)))
    return "needs " + ", ".join(shown(n) for n in unmet(task))


def more(indent, tasks):
    hidden = len(tasks) - MAX_ROWS
    return ["%s... %d more (--format tsv prints every task)" % (indent, hidden)] if hidden > 0 else []


def rows(tasks):
    """Lines of id, resource, title and detail; the title gives way so that the detail fits."""
    if not tasks:
        return ["  (none)"]
    cells = [(t.id, ",".join(t.resource) or "-", label(t), detail(t)) for t in tasks[:MAX_ROWS]]
    wid = max(len(c[0]) for c in cells)
    wres = max(len(c[1]) for c in cells)
    room = WIDTH - 2 - wid - 2 - wres - 2 - 2 - max(len(c[3]) for c in cells)
    wtitle = min(max(len(c[2]) for c in cells), max(MIN_TITLE, room))
    return [cut("  %-*s  %-*s  %-*s  %s" % (wid, c[0], wres, c[1], wtitle, cut(c[2], wtitle), c[3]), WIDTH)
            for c in cells] + more("  ", tasks)


def cmd_list():
    tasks = listed_open(RESOURCE)
    groups = {"ready": [], "parked": [], "blocked": []}
    for task in tasks:
        groups[status(task)].append(task)
    if FORMAT == "tsv":
        print("\t".join(["state", "id", "resource", "lane", "unmet", "parked_targets", "since", "title"]))
        for state in ("ready", "parked", "blocked"):
            for task in groups[state]:
                held = parked_targets(task)
                print("\t".join([state, task.id, ",".join(task.resource), task.lane,
                                 ",".join(shown(n) for n in unmet(task)), ",".join(held),
                                 since(task) if held else "", task.title]))
        return
    print("READY (%d)" % len(groups["ready"]))
    names = [RESOURCE] if RESOURCE else []
    for task in groups["ready"]:
        for name in task.resource or ["(any)"]:
            if not RESOURCE and name not in names:
                names.append(name)
    if "(any)" in names:
        names.append(names.pop(names.index("(any)")))
    wid = max([len(t.id) for t in groups["ready"]] or [0])
    for name in names if groups["ready"] else []:
        users = [t for t in groups["ready"] if name in (t.resource or ["(any)"])]
        print("  " + name)
        for task in users[:MAX_ROWS]:
            print(cut("    %-*s  %s" % (wid, task.id, label(task)), WIDTH))
        for line in more("    ", users):
            print(line)
    if not groups["ready"]:
        print("  (none)")
    print("PARKED (%d)" % len(groups["parked"]))
    print("\n".join(rows(groups["parked"])))
    print("BLOCKED (%d)" % len(groups["blocked"]))
    print("\n".join(rows(groups["blocked"])))
    warn_unclaimed()


def nothing_ready(resource):
    """One line: why no task that uses the resource is ready."""
    users = listed_open(resource)
    if not users:
        named = sorted({r for t in TASKS.values() if t.listed for r in t.resource})
        if resource in named:
            return "nothing ready on %s: every task that uses it is done or dropped" % resource
        known = "the tracker names %s" % ", ".join(named) if named else "no task names a resource"
        return "nothing ready on %s: no task uses it (%s)" % (resource, known)
    blocked = [t.id for t in users if status(t) == "blocked"]
    parked = [t.id for t in users if status(t) == "parked"]
    behind_parked = [tid for tid in blocked if "parked" in BEHIND[tid]]
    bad_need = [tid for tid in blocked if "parked" not in BEHIND[tid] and BEHIND[tid] & {"unknown", "dropped"}]
    waiting = [tid for tid in blocked if BEHIND[tid] == {"ready"}]
    parts = []
    if parked:
        parts.append("%d parked (%s)" % (len(parked), few(parked)))
    if behind_parked:
        parts.append("%d blocked behind a parked task" % len(behind_parked))
    if bad_need:
        parts.append("%d blocked by an unknown or dropped need (%s)" % (len(bad_need), few(bad_need)))
    if waiting:
        leaves = []
        for tid in waiting:
            leaves += [leaf for leaf in READY_LEAF[tid] if leaf not in leaves]
        parts.append("%d waiting for ready tasks that do not use it (%s)" % (len(waiting), few(leaves)))
        end = "do those first"
    elif parked or behind_parked:
        end = "%s has nothing to run until a human unparks" % resource
    else:
        end = "fix those needs first"
    return "nothing ready on %s: %s; %s" % (resource, ", ".join(parts), end)


def cmd_next():
    for task in listed_open(RESOURCE):
        if status(task) == "ready":
            print("%s\t%s" % (task.id, task.title))
            return
    print(nothing_ready(RESOURCE))
    sys.exit(NOTHING_RC)


def state_text(task):
    if status(task) == "parked":
        return "parked since %s (targets %s)" % (since(task), ", ".join(parked_targets(task)))
    return status(task)


def chain(root):
    """The unmet needs under root, needs of needs below them, as (depth, text) lines, and what
    the chain ends at: parked tasks, ready tasks, unknown and dropped needs."""
    tree, ends, told = [], {}, {root.id}
    stack = [(need, 1) for need in reversed(unmet(root))]
    while stack:
        need, depth = stack.pop()
        if need[1] in ("unknown", "dropped"):
            ends.setdefault(shown(need))
            tree.append((depth, shown(need)))
            continue
        task = TASKS[need[0]]
        state = state_text(task)
        if status(task) != "blocked":
            ends.setdefault("%s (%s)" % (task.id, status(task)))
        elif task.id in told:
            state = "blocked (chain shown above)"
        else:
            stack += [(n, depth + 1) for n in reversed(unmet(task))]
        told.add(task.id)
        tree.append((depth, "%s  %s  %s" % (task.id, state, label(task))))
    return tree, list(ends)


def cmd_why():
    tid = WANTED
    if tid not in TASKS and tid.isdigit() and "#" + tid in TASKS:
        tid = "#" + tid
    if tid not in TASKS:
        die("no task %s in the tracker" % WANTED, USAGE_RC)
    root = TASKS[tid]
    if root.state == "open" and tid not in BEHIND:
        # An issue without the label: the walk starts at listed tasks only.
        root.listed = True
        cycle, order = walk()
        if cycle:
            die("cycle in needs: %s" % " -> ".join(cycle), BAD_RC)
        settle([t for t in order if t not in BEHIND])
    print(cut("%s  %s  %s" % (root.id, state_text(root), label(root)), WIDTH))
    if status(root) == "ready":
        print("  every need is done and no target is parked")
    if root.state != "open":
        return
    tree, ends = chain(root)
    for depth, text in tree[:MAX_WHY]:
        print(cut("  " * min(depth, MAX_INDENT) + "needs " + text, WIDTH))
    if len(tree) > MAX_WHY:
        print("  ... %d more lines" % (len(tree) - MAX_WHY))
        print(cut("the chain ends at: " + few(ends), WIDTH))


def cmd_check():
    for task in listed_open():
        for need in unmet(task):
            if need[1] in ("unknown", "dropped"):
                note("warning: %s needs %s" % (task.id, shown(need)))
    warn_unclaimed()
    listed = [t for t in TASKS.values() if t.listed]
    count = {state: len([t for t in listed if t.state == state]) for state in STATES}
    source = FILE if SOURCE == "file" else "the issues of %s%s" % (REPO, " with label %s" % LABEL if LABEL else "")
    print("%s: ok: %d tasks (%d open, %d done, %d dropped) from %s"
          % (PROG, len(listed), count["open"], count["done"], count["dropped"], source))


def main():
    problems = []
    if SOURCE == "file":
        load_file(problems)
    else:
        load_issues(problems)
    cycle, order = (None, []) if problems else walk()
    if cycle:
        problems.append("cycle in needs: %s (none of these can become ready)" % " -> ".join(cycle))
    if problems:
        for problem in problems:
            note(problem)
        sys.exit(BAD_RC)
    read_parked()
    settle(order)
    {"list": cmd_list, "next": cmd_next, "why": cmd_why, "check": cmd_check}[CMD]()


try:
    main()
except Exception as e:  # a failure here must not exit 1, which means "nothing ready"
    die("internal error: %s: %s" % (type(e).__name__, e), UNREADABLE_RC)
PY
