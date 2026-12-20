#!/bin/sh
# harness: reusable
# token-meter.sh — what did the tokens buy? One markdown report from Claude
# Code's local session transcripts. No service, no database.
#
#   sh dev/lib/token-meter.sh [--days N | --since DATE [--until DATE]]
#                             [--project PATH | --all-projects] [--prs]
#                             [--ledger FILE] [--budget N] [--out FILE]
#
# Window    --days N (default 7) up to now, or --since/--until. DATE is
#           YYYY-MM-DD (00:00 UTC) or YYYY-MM-DDTHH:MM:SSZ; a call is in the
#           window when since <= its own timestamp < until.
# Project   --project PATH (default: the repo of the current directory). A
#           call is kept when its cwd is inside one of that repo's worktrees
#           (`git worktree list`), or when its session started inside one.
#           The second rule keeps what a project session did from a worktree
#           that has since been removed, or from a scratch folder.
#           --all-projects keeps every call.
# --prs     Map branches to pull requests with `gh pr list` (run in the
#           project) and report tokens per accepted result. Without it the
#           script needs no network.
# --ledger  A scarce-run ledger: a tab-separated file whose header names at
#           least time, event, id, target, result, cwd and session. Rows with
#           event `open` (one per declared target of a launch; id is the
#           launch, cwd its worktree, session may be empty) and `trial`
#           (result pass, fail or aborted) are read; time is UTC
#           YYYY-MM-DDTHH:MM:SSZ. A call goes to the latest launch, at or
#           before it, opened in the window from its worktree or from its
#           session. Pass a ledger that holds this project's runs.
# --budget  Context budget per call (default 150000) for "Sessions over budget".
# --out     Write the report to FILE instead of stdout.
#
# Reads every *.jsonl under $CLAUDE_PROJECTS_DIR (default ~/.claude/projects);
# a file last written before the window is skipped unread. A call is a line
# whose message.usage holds input_tokens, cache_creation_input_tokens,
# cache_read_input_tokens and output_tokens. A streamed message is written
# several times, so lines that share (message.id, requestId) count once, with
# the largest usage. A subagent's type is the agentType in the
# agent-<id>.meta.json beside its transcript, else the line's
# attributionAgent, else plain "subagent". The transcript layout is not a
# documented interface: when a field is missing the report says less (main /
# subagent), it does not fail.
#
# Every number is a token volume, not a cost: a cache read counts in full.
#
# env:  CLAUDE_PROJECTS_DIR; GH (default gh) — the gh executable;
#       TOKEN_METER_NOW — a fixed "now" (same form as DATE), for tests
# exit: 0 ok · 2 usage · 4 --prs was asked and gh failed (the other sections
#       are still written)
# Needs python3 (standard library only), git for the project filter, gh for
# --prs. Read-only: it writes nothing but --out.

set -eu

command -v python3 >/dev/null 2>&1 || { echo "token-meter: python3 not found" >&2; exit 2; }

exec python3 - "$@" <<'PY'
import argparse, bisect, collections, datetime, json, os, subprocess, sys, time

UTC = datetime.timezone.utc
USAGE = ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens")
BUCKETS = ((50000, "under 50k"), (150000, "50k to 150k"), (300000, "150k to 300k"), (None, "over 300k"))
LEDGER_COLUMNS = ("time", "event", "id", "target", "result", "cwd", "session")
TOP_SESSIONS, TOP_BRANCHES, TOP_LAUNCHES = 15, 20, 10

def die(msg, code=2):
    sys.stderr.write("token-meter: %s\n" % msg)
    sys.exit(code)

def parse_time(s):
    """YYYY-MM-DD or YYYY-MM-DDTHH:MM:SS[.fff]Z -> epoch seconds, else None."""
    if not isinstance(s, str) or not s:
        return None
    s = s.strip()
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    try:
        t = datetime.datetime.fromisoformat(s)
    except ValueError:
        try:  # a fraction width this Python does not read; whole seconds will do
            t = datetime.datetime.fromisoformat(s[:19])
        except ValueError:
            return None
    if t.tzinfo is None:
        t = t.replace(tzinfo=UTC)
    return t.timestamp()

def stamp(t):
    return datetime.datetime.fromtimestamp(t, UTC).strftime("%Y-%m-%dT%H:%M:%SZ")

real_cache = {}
def real(path):
    r = real_cache.get(path)
    if r is None:
        r = real_cache[path] = os.path.realpath(path)
    return r

def holder(cwd, tops):
    """The longest of `tops` that is `cwd` or one of its parents, else None."""
    if not cwd:
        return None
    c, best = real(cwd), None
    for t in tops:
        if (c == t or c.startswith(t + os.sep)) and (best is None or len(t) > len(best)):
            best = t
    return best

ap = argparse.ArgumentParser(prog="token-meter.sh")
ap.add_argument("--days", type=float, default=7.0)
ap.add_argument("--since")
ap.add_argument("--until")
ap.add_argument("--project")
ap.add_argument("--all-projects", action="store_true")
ap.add_argument("--prs", action="store_true")
ap.add_argument("--ledger")
ap.add_argument("--budget", type=int, default=150000)
ap.add_argument("--out")
a = ap.parse_args()

now = parse_time(os.environ.get("TOKEN_METER_NOW")) or time.time()
if a.since:
    since = parse_time(a.since)
    until = parse_time(a.until) if a.until else now
    if since is None or until is None:
        die("--since and --until take YYYY-MM-DD or YYYY-MM-DDTHH:MM:SSZ")
elif a.until:
    die("--until needs --since")
else:
    since, until = now - a.days * 86400, now
if until <= since:
    die("the window is empty")
if a.budget <= 0:
    die("--budget must be positive")

base = os.path.expanduser(os.environ.get("CLAUDE_PROJECTS_DIR") or "~/.claude/projects")
if not os.path.isdir(base):
    die("no transcripts folder at %s (set CLAUDE_PROJECTS_DIR)" % base)

# ---- the project: its worktrees ----

roots = None  # None: every project
project = None
if a.all_projects:
    if a.project or a.prs:
        die("--all-projects goes with neither --project nor --prs")
else:
    project = a.project or "."
    try:
        listing = subprocess.check_output(
            ["git", "-C", project, "worktree", "list", "--porcelain"], stderr=subprocess.DEVNULL)
    except (OSError, subprocess.CalledProcessError):
        die("%s is not a git repository: pass --project PATH or --all-projects" % project)
    roots = [real(line[len("worktree "):]) for line in listing.decode("utf-8", "replace").splitlines()
             if line.startswith("worktree ")]

root_cache = {}
def project_root(cwd):
    """The project worktree that holds `cwd`, else None."""
    if roots is None:
        return None
    if cwd not in root_cache:
        root_cache[cwd] = holder(cwd, roots)
    return root_cache[cwd]

# ---- the ledger: launches opened in the window, and their trials ----

def read_ledger(path):
    launches, trials = {}, []
    try:
        with open(path, encoding="utf-8-sig", errors="replace") as fh:
            head = fh.readline().rstrip("\r\n").split("\t")
            missing = [k for k in LEDGER_COLUMNS if k not in head]
            if missing:
                die("%s: the header lacks %s" % (path, ", ".join(missing)))
            for line in fh:
                row = dict(zip(head, line.rstrip("\r\n").split("\t")))
                t, launch = parse_time(row.get("time")), row.get("id")
                if not launch:
                    continue
                if row.get("event") == "open" and t is not None:
                    L = launches.setdefault(launch, {
                        "id": launch, "t": t, "cwd": "", "session": "", "targets": [],
                        "results": collections.Counter(), "calls": 0, "tok": 0})
                    L["t"] = min(L["t"], t)
                    L["cwd"] = L["cwd"] or (real(row["cwd"]) if row.get("cwd") else "")
                    L["session"] = L["session"] or row.get("session") or ""
                    if row.get("target") and row["target"] not in L["targets"]:
                        L["targets"].append(row["target"])
                elif row.get("event") == "trial":
                    trials.append((launch, row.get("target") or "(no target)", row.get("result") or "", t))
    except OSError as e:
        die("cannot read the ledger: %s" % e)
    live = dict((k, L) for k, L in launches.items() if since <= L["t"] < until)
    return live, [x for x in trials if x[0] in live and (x[3] is None or x[3] < until)]

live, trials = read_ledger(a.ledger) if a.ledger else ({}, [])

# ---- the scan ----

class Call(object):
    __slots__ = ("t", "model", "fresh", "write", "read", "out", "session", "agent", "role", "cwd", "branch",
                 "by_start")
    @property
    def ctx(self):
        return self.fresh + self.write + self.read
    @property
    def tok(self):
        return self.fresh + self.write + self.read + self.out

def count(v):
    return int(v) if isinstance(v, (int, float)) and not isinstance(v, bool) and v > 0 else 0

def text(v):
    return v if isinstance(v, str) else ""

def first_cwd(path):
    """The folder a session started in: the first cwd its transcript records."""
    try:
        with open(path, "rb") as fh:
            for i, line in enumerate(fh):
                if i > 200:
                    break
                if b'"cwd"' not in line:
                    continue
                try:
                    c = json.loads(line).get("cwd")
                except (ValueError, AttributeError):
                    continue
                if isinstance(c, str) and c:
                    return c
    except OSError:
        pass
    return None

start_cache = {}
def started_in_project(session_file):
    hit = start_cache.get(session_file)
    if hit is None:
        hit = start_cache[session_file] = holder(first_cwd(session_file), roots) is not None
    return hit

def meta_type(path):
    try:
        with open(path[:-len(".jsonl")] + ".meta.json", "rb") as fh:
            return text(json.load(fh).get("agentType"))
    except (OSError, ValueError, AttributeError):
        return ""

calls = {}       # (message.id, requestId) -> Call, in the window and the project
dropped = set()  # the same keys, for window calls of other projects

def scan(path):
    # <folder>/<session>.jsonl is a main session; its subagents write
    # <folder>/<session>/subagents/**/agent-<id>.jsonl beside it.
    rel = os.path.relpath(path, base).split(os.sep)
    name = rel[-1][:-len(".jsonl")]
    in_sub = "subagents" in rel[:-1]
    if in_sub:
        cut = rel.index("subagents")
        session_file = os.path.join(base, *rel[:cut]) + ".jsonl"
        file_session = rel[cut - 1] if cut else ""
    else:
        session_file, file_session = path, name
    meta = None  # the meta file, read at the first call that needs it
    with open(path, "rb") as fh:
        for lineno, line in enumerate(fh):
            if b'"usage"' not in line:
                continue
            try:
                d = json.loads(line)
            except ValueError:
                continue
            m = d.get("message") if isinstance(d, dict) else None
            u = m.get("usage") if isinstance(m, dict) else None
            if not isinstance(u, dict):
                continue
            t = parse_time(d.get("timestamp"))
            if t is None or t < since or t >= until:
                continue
            fresh, write, read_, out = [count(u.get(k)) for k in USAGE]
            if fresh + write + read_ + out == 0:
                continue  # a synthetic message, not a call
            key = (m.get("id"), d.get("requestId"))
            if key == (None, None):
                key = (path, lineno)
            c = calls.get(key)
            if c is not None:
                c.fresh, c.write = max(c.fresh, fresh), max(c.write, write)
                c.read, c.out = max(c.read, read_), max(c.out, out)
                continue
            if key in dropped:
                continue
            cwd, by_start = text(d.get("cwd")), False
            if roots is not None and project_root(cwd) is None:
                if not started_in_project(session_file):
                    dropped.add(key)
                    continue
                by_start = True
            c = calls[key] = Call()
            c.t, c.fresh, c.write, c.read, c.out = t, fresh, write, read_, out
            c.cwd, c.by_start, c.branch = cwd, by_start, text(d.get("gitBranch"))
            c.model = text(m.get("model")) or "(unknown)"
            c.session = text(d.get("sessionId")) or file_session
            agent = text(d.get("agentId"))
            if in_sub or agent or d.get("isSidechain"):
                if meta is None:
                    meta = meta_type(path) if in_sub else ""
                c.agent = agent or name
                c.role = meta or text(d.get("attributionAgent")) or "subagent"
            else:
                c.agent = c.role = ""  # the main session

files = size = 0
started = time.time()
for folder, _, names in os.walk(base):
    for name in names:
        if not name.endswith(".jsonl"):
            continue
        path = os.path.join(folder, name)
        try:
            st = os.stat(path)
            if st.st_mtime < since:
                continue  # last written before the window: none of its calls is inside
            files += 1
            size += st.st_size
            scan(path)
        except OSError:
            continue
sys.stderr.write("token-meter: read %d transcript files (%.0f MB) in %.1f s\n"
                 % (files, size / 1e6, time.time() - started))

# ---- sums ----

class Sum(object):
    __slots__ = ("calls", "fresh", "write", "read", "out", "models")
    def __init__(self):
        self.calls = self.fresh = self.write = self.read = self.out = 0
        self.models = collections.Counter()
    def add(self, c):
        self.calls += 1
        self.fresh += c.fresh
        self.write += c.write
        self.read += c.read
        self.out += c.out
        self.models[c.model] += c.tok
    def merge(self, s):
        self.calls += s.calls
        self.fresh += s.fresh
        self.write += s.write
        self.read += s.read
        self.out += s.out
        self.models.update(s.models)
    @property
    def inp(self):
        return self.fresh + self.write + self.read
    @property
    def tok(self):
        return self.inp + self.out

def bucket(ctx):
    for limit, label in BUCKETS:
        if limit is None or ctx < limit:
            return label

def branch_name(b):
    return b if b and b != "HEAD" else "(no branch)"

total, main, subs = Sum(), Sum(), Sum()
by_model = collections.defaultdict(Sum)
by_type = collections.defaultdict(Sum)
by_bucket = collections.defaultdict(Sum)
by_branch = collections.defaultdict(Sum)
threads = {}  # (session, agent) -> one context: a main session or one subagent
kept_by_start = 0
ordered = sorted(calls.values(), key=lambda c: c.t)
for c in ordered:
    total.add(c)
    by_model[c.model].add(c)
    by_bucket[bucket(c.ctx)].add(c)
    by_branch[branch_name(c.branch)].add(c)
    if c.agent:
        subs.add(c)
        by_type[c.role].add(c)
    else:
        main.add(c)
    kept_by_start += c.by_start
    th = threads.get((c.session, c.agent))
    if th is None:
        th = threads[(c.session, c.agent)] = {
            "sum": Sum(), "peak": 0, "who": c.role or "main", "cwd": collections.Counter(),
            "branch": collections.Counter()}
    th["sum"].add(c)
    th["peak"] = max(th["peak"], c.ctx)
    th["cwd"][c.cwd] += 1
    th["branch"][branch_name(c.branch)] += 1

# ---- the report ----

lines = []
w = lines.append

def n(x):
    x = float(x)
    if x < 999.5:
        return "%d" % round(x)
    if x < 999950:
        return "%.1fk" % (x / 1e3)
    if x < 999995000:
        return "%.2fM" % (x / 1e6)
    return "%.2fB" % (x / 1e9)

def whole(x):
    return "{:,}".format(x)

def pct(part, of):
    return "%.1f %%" % (100.0 * part / of) if of else "n/a"

def per(tokens, count_):
    return n(tokens / float(count_)) if count_ else "n/a"

def plural(k, one, many):
    return "%d %s" % (k, one if k == 1 else many)

def table(head, rows, texts=1):
    """A markdown table; the first `texts` columns are text, the rest numbers."""
    w("| " + " | ".join(head) + " |")
    w("|" + "|".join(["---"] * texts + ["---:"] * (len(head) - texts)) + "|")
    for r in rows:
        w("| " + " | ".join(str(x).replace("|", "\\|") for x in r) + " |")
    w("")

def more(rows, shown):
    if len(rows) > shown:
        w("... and %d more." % (len(rows) - shown))
        w("")

SUM_HEAD = ["calls", "tokens", "share", "input side", "output", "mean context"]
def sum_cols(s):
    return [whole(s.calls), n(s.tok), pct(s.tok, total.tok), n(s.inp), n(s.out), per(s.inp, s.calls)]

def top_model(s):
    if not s.models:
        return ""
    model, tok = s.models.most_common(1)[0]
    return "%s (%s)" % (model, pct(tok, s.tok))

def by_tokens(d):
    return sorted(d.items(), key=lambda kv: (-kv[1].tok, kv[0]))

w("# Token meter")
w("")
w("Window: %s to %s (UTC, %.1f days)." % (stamp(since), stamp(until), (until - since) / 86400.0))
if roots is None:
    w("Project: all projects.")
else:
    w("Project: `%s` (%s). Kept %s of the %s calls in the window; %s of those only because their "
      "session started in the project (their own folder is not one of its worktrees now)."
      % (os.path.basename(roots[0]) if roots else project, plural(len(roots), "worktree", "worktrees"),
         whole(len(calls)), whole(len(calls) + len(dropped)), whole(kept_by_start)))
w("")
w("These are token volumes, not costs. A cache read is counted at its full volume, although it is "
  "charged at a discount. **Tokens** = fresh input + cache writes + cache reads + output; the "
  "**context** of a call is its input side (the first three).")
w("")

if not calls:
    w("No calls in the window.")
    w("")
else:
    w("## 1. Totals")
    w("")
    table(["measure", "value", "share of input side"], [
        ["calls", whole(total.calls), ""],
        ["fresh input", n(total.fresh), pct(total.fresh, total.inp)],
        ["cache writes", n(total.write), pct(total.write, total.inp)],
        ["cache reads", n(total.read), pct(total.read, total.inp)],
        ["input side", n(total.inp), ""],
        ["output", n(total.out), ""],
        ["tokens", n(total.tok), ""],
        ["mean context per call", per(total.inp, total.calls), ""],
    ])

    w("## 2. By model")
    w("")
    table(["model"] + SUM_HEAD, [[m] + sum_cols(s) for m, s in by_tokens(by_model)])

    w("## 3. Main session and subagents")
    w("")
    rows = [["main session", top_model(main)] + sum_cols(main), ["subagents, all", top_model(subs)] + sum_cols(subs)]
    rows += [["subagent, type unknown" if kind == "subagent" else "subagent: " + kind, top_model(s)] + sum_cols(s)
             for kind, s in by_tokens(by_type)]
    table(["who", "top model (its share of the row)"] + SUM_HEAD, rows, texts=2)

    w("## 4. By context size of the call")
    w("")
    table(["context"] + SUM_HEAD, [[label] + sum_cols(by_bucket[label]) for _, label in BUCKETS])

    w("## 5. Sessions over budget")
    w("")
    over = [th for th in threads.values() if th["peak"] > a.budget]
    w("Budget: %s of context per call. %d of %s peaked above it; they hold %s of the tokens. "
      "A subagent counts as a session of its own. The top %d by peak context:"
      % (n(a.budget), len(over), plural(len(threads), "session", "sessions"),
         pct(sum(th["sum"].tok for th in over), total.tok), TOP_SESSIONS))
    w("")
    rows = []
    ranked = sorted(threads.items(), key=lambda kv: (-kv[1]["peak"], -kv[1]["sum"].tok, kv[0]))
    for (session, agent), th in ranked[:TOP_SESSIONS]:
        cwd = th["cwd"].most_common(1)[0][0]
        where = project_root(cwd) or cwd
        rows.append([session[:8] + (":" + agent[:8] if agent else ""), th["who"], th["branch"].most_common(1)[0][0],
                     os.path.basename(where.rstrip(os.sep)) or "(unknown)", whole(th["sum"].calls),
                     n(th["peak"]), n(th["sum"].tok), "over" if th["peak"] > a.budget else ""])
    table(["session", "who", "branch", "worktree", "calls", "peak context", "tokens", "budget"], rows, texts=4)

# ---- 6. tokens per accepted result ----

OUTCOMES = (("merged", "merged in the window: accepted"), ("open", "pull request still open"),
            ("merged outside", "merged outside the window"), ("closed", "closed unmerged: not accepted"),
            ("none", "no pull request: not accepted"))

def pull_requests():
    cmd = [os.environ.get("GH") or "gh", "pr", "list", "--state", "all",
           "--json", "number,headRefName,state,mergedAt", "--limit", "1000"]
    try:
        return [p for p in json.loads(subprocess.check_output(cmd, cwd=project, stderr=subprocess.PIPE))
                if isinstance(p, dict)]
    except subprocess.CalledProcessError as e:
        why = (e.stderr or b"").decode("utf-8", "replace").strip()
    except (OSError, ValueError, TypeError) as e:
        why = str(e)
    sys.stderr.write("token-meter: gh pr list failed: %s\n" % why)
    return None

status = 0
if a.prs and calls:
    w("## 6. Tokens per accepted result")
    w("")
    prs = pull_requests()
    if prs is None:
        status = 4
        w("`gh pr list` failed, so branches could not be mapped to pull requests.")
        w("")
    else:
        of_branch = collections.defaultdict(list)
        for p in prs:
            at = parse_time(p.get("mergedAt"))
            p["in_window"] = p.get("state") == "MERGED" and at is not None and since <= at < until
            of_branch[p.get("headRefName")].append(p)
        merged = [p for p in prs if p["in_window"]]

        def outcome(branch):
            mine = of_branch.get(branch, [])
            states = set(p.get("state") for p in mine)
            if any(p["in_window"] for p in mine):
                return "merged"
            if "OPEN" in states:
                return "open"
            if "MERGED" in states:
                return "merged outside"
            return "closed" if states else "none"

        def numbers(branch, keep):
            return ", ".join("#%s" % p.get("number") for p in of_branch.get(branch, []) if keep(p)) or "none"

        group, branches = collections.defaultdict(Sum), collections.defaultdict(list)
        for branch, s in by_tokens(by_branch):
            branches[outcome(branch)].append((branch, s))
            group[outcome(branch)].merge(s)
        if merged:
            w("**%s tokens per merged pull request**: %s tokens in the window over %s merged in it (%d with "
              "calls on their branch in the window). Rejected, abandoned and unattached work counts "
              "against the accepted results."
              % (per(total.tok, len(merged)), n(total.tok), plural(len(merged), "pull request", "pull requests"),
                 sum(1 for p in merged if p.get("headRefName") in by_branch)))
        else:
            w("No pull request was merged in the window, so there is no accepted result to divide by.")
        w("")
        table(["branches by outcome", "branches", "calls", "tokens", "share"],
              [[label, len(branches[o]), whole(group[o].calls), n(group[o].tok), pct(group[o].tok, total.tok)]
               for o, label in OUTCOMES])
        if branches["merged"]:
            w("Merged in the window, by tokens on the branch in the window (work before it is not counted):")
            w("")
            table(["pull request", "branch", "calls", "tokens"],
                  [[numbers(b, lambda p: p["in_window"]), b, whole(s.calls), n(s.tok)]
                   for b, s in branches["merged"][:TOP_BRANCHES]], texts=2)
            more(branches["merged"], TOP_BRANCHES)
        lost = sorted(branches["closed"] + branches["none"], key=lambda bs: (-bs[1].tok, bs[0]))
        if lost:
            w("Not accepted, by tokens:")
            w("")
            table(["branch", "pull request", "calls", "tokens"],
                  [[b, numbers(b, lambda p: True), whole(s.calls), n(s.tok)] for b, s in lost[:TOP_BRANCHES]],
                  texts=2)
            more(lost, TOP_BRANCHES)

# ---- 7. tokens per scarce run ----

if a.ledger and calls:
    w("## 7. Tokens per scarce run")
    w("")
if a.ledger and calls and not live:
    w("The ledger has no launch opened in the window.")
    w("")
elif a.ledger and calls:
    # Launches by where they were opened, oldest first, as (times, launches).
    from_cwd, from_session = {}, {}
    for L in sorted(live.values(), key=lambda L: (L["t"], L["id"])):
        for index, key in ((from_cwd, L["cwd"]), (from_session, L["session"])):
            if key:
                times, opened = index.setdefault(key, ([], []))
                times.append(L["t"])
                opened.append(L)

    def latest(index, key, t):
        times, opened = index.get(key, ((), ()))
        i = bisect.bisect_right(times, t)
        return opened[i - 1] if i else None

    attributed = Sum()
    for c in ordered:
        here = project_root(c.cwd) or holder(c.cwd, from_cwd)
        picks = [L for L in (latest(from_cwd, here, c.t), latest(from_session, c.session, c.t)) if L]
        if picks:
            L = max(picks, key=lambda L: (L["t"], L["id"]))
            L["calls"] += 1
            L["tok"] += c.tok
            attributed.add(c)

    by_target = collections.defaultdict(lambda: {"launches": 0, "tok": 0.0, "results": collections.Counter()})
    for launch, target, result, _ in trials:
        live[launch]["results"][result] += 1
        by_target[target]["results"][result] += 1
    for L in live.values():
        targets = L["targets"] or ["(no target)"]
        for target in targets:
            by_target[target]["launches"] += 1
            by_target[target]["tok"] += L["tok"] / float(len(targets))

    w("**%s tokens per trial**, %s per launch: %s tokens (%s of the window) over %s and %s. A call goes "
      "to the latest launch, at or before it, that was opened from its worktree or its session; %s had "
      "no call, and %s tokens fall under no launch."
      % (per(attributed.tok, len(trials)), per(attributed.tok, len(live)), n(attributed.tok),
         pct(attributed.tok, total.tok), plural(len(live), "launch", "launches"),
         plural(len(trials), "trial", "trials"),
         plural(sum(1 for L in live.values() if not L["calls"]), "launch", "launches"),
         n(total.tok - attributed.tok)))
    w("")
    w("By target (a launch that declares several targets is split evenly between them):")
    w("")
    rows = []
    for target, g in sorted(by_target.items(), key=lambda kv: (-kv[1]["tok"], kv[0])):
        r, k = g["results"], sum(g["results"].values())
        rows.append([target, g["launches"], k, r["pass"], r["fail"], r["aborted"], n(g["tok"]),
                     per(g["tok"], g["launches"]), per(g["tok"], k)])
    table(["target", "launches", "trials", "pass", "fail", "aborted", "tokens", "per launch", "per trial"], rows)
    w("The costliest launches:")
    w("")
    rows = []
    for L in sorted(live.values(), key=lambda L: (-L["tok"], L["t"], L["id"]))[:TOP_LAUNCHES]:
        k = sum(L["results"].values())
        rows.append([L["id"], stamp(L["t"]), ", ".join(L["targets"]) or "(no target)", k, whole(L["calls"]),
                     n(L["tok"]), per(L["tok"], k)])
    table(["launch", "opened", "targets", "trials", "calls", "tokens", "per trial"], rows, texts=3)

report = "\n".join(lines).rstrip("\n") + "\n"
if a.out:
    try:
        with open(a.out, "w", encoding="utf-8") as fh:
            fh.write(report)
    except OSError as e:
        die("cannot write the report: %s" % e)
    sys.stderr.write("token-meter: wrote %s\n" % a.out)
else:
    sys.stdout.write(report)
sys.exit(status)
PY
