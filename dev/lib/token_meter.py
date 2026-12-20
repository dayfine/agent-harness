#!/usr/bin/env python3
# harness: reusable
"""token_meter.py -- the program behind dev/lib/token-meter.sh.

Run it through token-meter.sh, whose header is the manual (usage, sections,
environment, exit codes). Standard library only. Importing it runs nothing:
main() reads the transcripts and writes the report, and the parts it uses are
functions and classes that dev/lib/token_meter_test.py tests one by one.
"""
import argparse, bisect, collections, datetime, json, os, re, subprocess, sys, time

UTC = datetime.timezone.utc
USAGE = ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens")
BUCKETS = ((50000, "under 50k"), (150000, "50k to 150k"), (300000, "150k to 300k"), (None, "over 300k"))
LEDGER_COLUMNS = ("time", "event", "id", "target", "result", "cwd", "session")
TOP_SESSIONS, TOP_BRANCHES, TOP_LAUNCHES, TOP_WINDOWS = 15, 20, 10, 12

# USD per million tokens, read 2026-12-20 from
# https://platform.claude.com/docs/en/about-claude/pricing ("Model pricing").
# model, input, output, cache read, 5-minute cache write, 1-hour cache write,
# and for a second row of one model the prompt length over which it holds.
PRICES_READ = "2026-12-20"
DEFAULT_PRICES = """\
claude-fable-5-2\t8\t40\t0.20\t10\t16
claude-opus-5-5\t4\t20\t0.20\t5\t8
claude-sonnet-5-5\t2\t10\t0.10\t2.50\t4
claude-haiku-5-5\t0.10\t0.50\t0.01\t0.125\t0.20
claude-haiku-5-5\t0.50\t2.50\t0.05\t0.625\t1\t100000
"""
WRITE_5M, WRITE_1H = 1.25, 2.0  # a cache write's price, as a multiple of input
QUOTA_COLUMNS = ("epoch", "five_hour_pct", "five_hour_resets", "seven_day_pct", "seven_day_resets")
QUOTA_WINDOWS = (("7-day", "seven_day", 7 * 86400), ("5-hour", "five_hour", 5 * 3600))
QUOTA_GAP = 15 * 60     # a wider gap between two log rows is not a span
QUOTA_FEW_POINTS = 5    # fewer points gained than this: say the size is rough
QUOTA_SAME_RESET = 60   # reset times this close are one window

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

def parse_args(argv=None):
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
    ap.add_argument("--prices")
    ap.add_argument("--quota-log")
    return ap.parse_args(argv)

def window(a, now):
    """The report window as (since, until) in epoch seconds; a usage error dies."""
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
    return since, until

# ---- the project: its worktrees ----

def worktree_roots(project):
    try:
        listing = subprocess.check_output(
            ["git", "-C", project, "worktree", "list", "--porcelain"], stderr=subprocess.DEVNULL)
    except (OSError, subprocess.CalledProcessError):
        die("%s is not a git repository: pass --project PATH or --all-projects" % project)
    return [real(line[len("worktree "):]) for line in listing.decode("utf-8", "replace").splitlines()
            if line.startswith("worktree ")]

# ---- the price table ----

def number(s):
    try:
        x = float(s)
    except ValueError:
        return None
    return x if 0 <= x < float("inf") else None

def read_prices(text, origin):
    """model -> [(prompt_over, (input, output, cache read, 5m write, 1h write))], by prompt_over."""
    table = collections.defaultdict(list)
    for i, line in enumerate(text.splitlines(), 1):
        f = [x.strip() for x in line.split("\t")]
        if not f[0] or f[0].startswith("#") or f[0] == "model":
            continue  # blank, a comment, the header row
        f += [""] * (7 - len(f))
        nums = [number(x) if x else None for x in f[1:7]]
        if nums[0] is None or any(x and v is None for x, v in zip(f[1:7], nums)):
            die("%s line %d: input must be a price, the others a price or empty" % (origin, i))
        inp, out, read_, w5, w1, over = nums
        table[f[0]].append((over or 0, (inp, out, read_, inp * WRITE_5M if w5 is None else w5,
                                        inp * WRITE_1H if w1 is None else w1)))
    for rows in table.values():
        rows.sort(key=lambda r: r[0])
    return dict(table)

# What may follow a table's model name in a transcript's model id: nothing, a
# date (-20260101), or a mark such as [1m]; not another version number.
ID_SUFFIX = re.compile(r"(?:$|[@\[:]|-(?:\d{6,}|latest|v\d))")

class PriceTable(object):
    """A table from read_prices, and the price of a call by it."""
    def __init__(self, table):
        self.table, self.rows_cache = table, {}

    def rows(self, model):
        if model not in self.rows_cache:
            best = None
            for key in self.table:
                if (model.startswith(key) and ID_SUFFIX.match(model[len(key):])
                        and (best is None or len(key) > len(best))):
                    best = key
            self.rows_cache[model] = self.table.get(best)
        return self.rows_cache[model]

    def price(self, c):
        """USD of a call as (fresh, writes, reads, output) and its input price, or (None, None)."""
        p = None
        for over, row in self.rows(c.model) or ():
            if c.ctx > over or not over:
                p = row
        if p is None:
            return None, None
        parts = ((c.fresh, p[0]), (c.write - c.w1, p[3]), (c.w1, p[4]), (c.read, p[2]), (c.out, p[1]))
        if any(k and rate is None for k, rate in parts):
            return None, None
        usd_ = [k * rate / 1e6 if k else 0.0 for k, rate in parts]
        return (usd_[0], usd_[1] + usd_[2], usd_[3], usd_[4]), p[0]

def load_prices(path):
    """The table at `path` (--prices), else the built-in one."""
    if not path:
        return PriceTable(read_prices(DEFAULT_PRICES, "the built-in price table"))
    try:
        with open(path, encoding="utf-8-sig", errors="replace") as fh:
            return PriceTable(read_prices(fh.read(), path))
    except OSError as e:
        die("cannot read the price table: %s" % e)

# ---- the quota log: the plan's usage percentages, as a status line saw them ----

def read_quota(path, since, until):
    """Per window kind, the rows in the report window as (time, percentage, reset time)."""
    rows = dict((kind, []) for _, kind, _ in QUOTA_WINDOWS)
    count = 0
    try:
        with open(path, encoding="utf-8-sig", errors="replace") as fh:
            head = fh.readline().rstrip("\r\n").split("\t")
            missing = [k for k in QUOTA_COLUMNS if k not in head]
            if missing:
                die("%s: the header lacks %s" % (path, ", ".join(missing)))
            for line in fh:
                row = dict(zip(head, (x.strip() for x in line.rstrip("\r\n").split("\t"))))
                t = number(row.get("epoch") or "")
                if t is None or t < since or t >= until:
                    continue
                count += 1
                for _, kind, _ in QUOTA_WINDOWS:
                    p, r = number(row.get(kind + "_pct") or ""), number(row.get(kind + "_resets") or "")
                    if p is not None and r is not None:
                        rows[kind].append((t, p, r))
    except OSError as e:
        die("cannot read the quota log: %s" % e)
    for kind in rows:
        rows[kind].sort()
    return count, rows

def default_quota_log():
    """The status line's quota log under the state folder, if it exists."""
    state = os.environ.get("XDG_STATE_HOME") or os.path.join(os.path.expanduser("~"), ".local", "state")
    path = os.path.join(state, "agent-harness", "quota-log.tsv")
    return path if os.path.isfile(path) else None

# ---- the ledger: launches opened in the window, and their trials ----

def read_ledger(path, since, until):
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

# ---- the scan ----

class Call(object):
    # write: every cache write; w1: its part with the 1-hour TTL; split: the
    # usage record said which part. usd, base: see PriceTable.price. kept: in the project.
    __slots__ = ("t", "model", "fresh", "write", "w1", "split", "read", "out", "session", "agent", "role", "cwd",
                 "branch", "by_start", "kept", "usd", "base")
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

def meta_type(path):
    try:
        with open(path[:-len(".jsonl")] + ".meta.json", "rb") as fh:
            return text(json.load(fh).get("agentType"))
    except (OSError, ValueError, AttributeError):
        return ""

class Scan(object):
    """The calls in [since, until) of the transcripts under `base`. `roots`: the
    project's worktrees, or None for every project."""
    def __init__(self, base, since, until, roots):
        self.base, self.since, self.until, self.roots = base, since, until, roots
        self.calls = {}  # (message.id, requestId) -> Call, in the window; `kept` when in the project
        self.root_cache, self.start_cache = {}, {}
        self.files = self.size = 0

    def project_root(self, cwd):
        """The project worktree that holds `cwd`, else None."""
        if self.roots is None:
            return None
        if cwd not in self.root_cache:
            self.root_cache[cwd] = holder(cwd, self.roots)
        return self.root_cache[cwd]

    def started_in_project(self, session_file):
        hit = self.start_cache.get(session_file)
        if hit is None:
            hit = self.start_cache[session_file] = holder(first_cwd(session_file), self.roots) is not None
        return hit

    def run(self):
        """Read every transcript written in the window."""
        for folder, _, names in os.walk(self.base):
            for name in names:
                if not name.endswith(".jsonl"):
                    continue
                path = os.path.join(folder, name)
                try:
                    st = os.stat(path)
                    if st.st_mtime < self.since:
                        continue  # last written before the window: none of its calls is inside
                    self.files += 1
                    self.size += st.st_size
                    self.file(path)
                except OSError:
                    continue

    def file(self, path):
        # <folder>/<session>.jsonl is a main session; its subagents write
        # <folder>/<session>/subagents/**/agent-<id>.jsonl beside it.
        base, calls = self.base, self.calls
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
                if t is None or t < self.since or t >= self.until:
                    continue
                fresh, write, read_, out = [count(u.get(k)) for k in USAGE]
                if fresh + write + read_ + out == 0:
                    continue  # a synthetic message, not a call
                ttl = u.get("cache_creation")
                split = isinstance(ttl, dict)
                w1 = count(ttl.get("ephemeral_1h_input_tokens")) if split else 0
                key = (m.get("id"), d.get("requestId"))
                if key == (None, None):
                    key = (path, lineno)
                c = calls.get(key)
                if c is not None:
                    c.fresh, c.write = max(c.fresh, fresh), max(c.write, write)
                    c.read, c.out = max(c.read, read_), max(c.out, out)
                    c.w1, c.split = max(c.w1, w1), c.split or split
                    continue
                cwd, by_start, kept = text(d.get("cwd")), False, True
                if self.roots is not None and self.project_root(cwd) is None:
                    by_start = kept = self.started_in_project(session_file)
                c = calls[key] = Call()
                c.t, c.fresh, c.write, c.read, c.out = t, fresh, write, read_, out
                c.w1, c.split, c.kept = w1, split, kept
                c.cwd, c.by_start, c.branch = cwd, by_start, text(d.get("gitBranch"))
                c.model = text(m.get("model")) or "(unknown)"
                c.session = text(d.get("sessionId")) or file_session
                agent = text(d.get("agentId"))
                if not kept:
                    c.agent = c.role = ""  # counted for the plan quota only
                elif in_sub or agent or d.get("isSidechain"):
                    if meta is None:
                        meta = meta_type(path) if in_sub else ""
                    c.agent = agent or name
                    c.role = meta or text(d.get("attributionAgent")) or "subagent"
                else:
                    c.agent = c.role = ""  # the main session

# ---- sums ----

class Sum(object):
    # usd: the API-equivalent of the priced calls as [fresh, writes, reads,
    # output]; weighted: their price-weighted tokens; unpriced: the other calls.
    __slots__ = ("calls", "fresh", "write", "read", "out", "models", "usd", "weighted", "unpriced", "unpriced_tok")
    def __init__(self):
        self.calls = self.fresh = self.write = self.read = self.out = self.unpriced = self.unpriced_tok = 0
        self.models = collections.Counter()
        self.usd, self.weighted = [0.0] * 4, 0.0
    def add(self, c):
        self.calls += 1
        self.fresh += c.fresh
        self.write += c.write
        self.read += c.read
        self.out += c.out
        self.models[c.model] += c.tok
        if c.usd is None:
            self.unpriced += 1
            self.unpriced_tok += c.tok
        else:
            self.usd = [x + y for x, y in zip(self.usd, c.usd)]
            self.weighted += sum(c.usd) / c.base * 1e6 if c.base else 0.0
    def merge(self, s):
        self.calls += s.calls
        self.fresh += s.fresh
        self.write += s.write
        self.read += s.read
        self.out += s.out
        self.models.update(s.models)
        self.unpriced += s.unpriced
        self.unpriced_tok += s.unpriced_tok
        self.usd = [x + y for x, y in zip(self.usd, s.usd)]
        self.weighted += s.weighted
    @property
    def cost(self):
        return sum(self.usd)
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

class Tally(object):
    """The calls priced and summed: `every` call of all projects by time (what
    the plan's quota counted), and the sums of the project's (`ordered`)."""
    def __init__(self, calls, prices):
        self.total, self.main, self.subs = Sum(), Sum(), Sum()
        self.by_model = collections.defaultdict(Sum)
        self.by_type = collections.defaultdict(Sum)
        self.by_bucket = collections.defaultdict(Sum)
        self.by_branch = collections.defaultdict(Sum)
        self.threads = {}  # (session, agent) -> one context: a main session or one subagent
        self.kept_by_start = 0
        self.every = sorted(calls, key=lambda c: c.t)
        for c in self.every:
            c.w1 = min(c.w1, c.write)  # a write not marked 1-hour is priced at the 5-minute rate
            c.usd, c.base = prices.price(c)
        self.ordered = [c for c in self.every if c.kept]
        self.write_1h = sum(c.w1 for c in self.ordered)
        self.write_unsplit = sum(c.write for c in self.ordered if not c.split)
        for c in self.ordered:
            self.add(c)

    def add(self, c):
        self.total.add(c)
        self.by_model[c.model].add(c)
        self.by_bucket[bucket(c.ctx)].add(c)
        self.by_branch[branch_name(c.branch)].add(c)
        if c.agent:
            self.subs.add(c)
            self.by_type[c.role].add(c)
        else:
            self.main.add(c)
        self.kept_by_start += c.by_start
        th = self.threads.get((c.session, c.agent))
        if th is None:
            th = self.threads[(c.session, c.agent)] = {
                "sum": Sum(), "peak": 0, "who": c.role or "main", "cwd": collections.Counter(),
                "branch": collections.Counter()}
        th["sum"].add(c)
        th["peak"] = max(th["peak"], c.ctx)
        th["cwd"][c.cwd] += 1
        th["branch"][branch_name(c.branch)] += 1

# ---- formatting ----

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

def usd(x):
    if x >= 1:
        return "${:,.2f}".format(x)
    return "$%.3f" % x if x else "$0"

def cost_of(s):
    """A sum's API-equivalent: of its priced calls, with the unpriced ones named."""
    if not s.unpriced:
        return usd(s.cost)
    if s.unpriced == s.calls:
        return "unpriced"
    return "%s + %s unpriced" % (usd(s.cost), plural(s.unpriced, "call", "calls"))

def span(seconds):
    return "%d min" % round(seconds / 60.0) if seconds < 3600 else "%.1f h" % (seconds / 3600.0)

SUM_HEAD = ["calls", "tokens", "share", "input side", "output", "mean context"]

def top_model(s):
    if not s.models:
        return ""
    model, tok = s.models.most_common(1)[0]
    return "%s (%s)" % (model, pct(tok, s.tok))

def by_tokens(d):
    return sorted(d.items(), key=lambda kv: (-kv[1].tok, kv[0]))

# ---- 6. tokens per accepted result ----

OUTCOMES = (("merged", "merged in the window: accepted"), ("open", "pull request still open"),
            ("merged outside", "merged outside the window"), ("closed", "closed unmerged: not accepted"),
            ("none", "no pull request: not accepted"))

def pull_requests(project):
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

def prs_by_branch(prs, since, until):
    """Pull requests by head branch, each marked `in_window`: merged in [since, until)."""
    of_branch = collections.defaultdict(list)
    for p in prs:
        at = parse_time(p.get("mergedAt"))
        p["in_window"] = p.get("state") == "MERGED" and at is not None and since <= at < until
        of_branch[p.get("headRefName")].append(p)
    return of_branch

def outcome(of_branch, branch):
    """One of OUTCOMES' keys for a branch."""
    mine = of_branch.get(branch, [])
    states = set(p.get("state") for p in mine)
    if any(p["in_window"] for p in mine):
        return "merged"
    if "OPEN" in states:
        return "open"
    if "MERGED" in states:
        return "merged outside"
    return "closed" if states else "none"

# ---- 7. tokens per scarce run ----

def attribute_launches(ordered, live, trials, project_root):
    """Give each call to the latest launch, at or before it, opened from its
    worktree or its session, and count the trials. Adds to each launch's calls,
    tok and results; returns (Sum of the attributed calls, per-target totals)."""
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
    return attributed, by_target

# ---- 8. plan quota ----

def quota_windows(rows, every):
    """One record per reset time: what its counted spans gained and what was
    called in them. `every`: the calls of all projects, by time."""
    times = [c.t for c in every]
    windows, w_ = [], None
    for prev, row in zip([None] + rows, rows):
        if w_ is None or abs(row[2] - w_["resets"]) > QUOTA_SAME_RESET:
            w_ = {"resets": row[2], "high": row[1], "points": 0.0, "outside": 0.0, "covered": 0.0,
                  "sum": Sum()}
            windows.append(w_)
            continue
        # Several sessions write the log, each with the reading of its own last call, so a
        # session that has not called for a while writes an old, lower number. Inside one
        # window the percentage only rises: a row below the highest seen so far is stale.
        t0, t1 = prev[0], row[0]
        p0 = w_["high"]
        p1 = w_["high"] = max(w_["high"], row[1])
        if t1 - t0 > QUOTA_GAP:
            w_["outside"] += p1 - p0
            continue
        w_["points"] += p1 - p0
        w_["covered"] += t1 - t0
        for c in every[bisect.bisect_right(times, t0):bisect.bisect_right(times, t1)]:
            w_["sum"].add(c)  # t0 < c.t <= t1: the later row has seen the call
    return windows

def quota_cols(points, s):
    """Tokens, price-weighted tokens and cost; the same per point; the same for 100 points."""
    cols = [n(s.tok), n(s.weighted), usd(s.cost)]
    if points <= 0:
        return cols + ["n/a"] * 5
    return cols + [n(s.tok / points), usd(s.cost / points),
                   n(100 * s.tok / points), n(100 * s.weighted / points), usd(100 * s.cost / points)]

# ---- the run and its report ----

def main(argv=None):
    """Read the transcripts, write the report; returns the exit status."""
    a = parse_args(argv)
    now = parse_time(os.environ.get("TOKEN_METER_NOW")) or time.time()
    since, until = window(a, now)
    if a.budget <= 0:
        die("--budget must be positive")

    base = os.path.expanduser(os.environ.get("CLAUDE_PROJECTS_DIR") or "~/.claude/projects")
    if not os.path.isdir(base):
        die("no transcripts folder at %s (set CLAUDE_PROJECTS_DIR)" % base)

    roots = None  # None: every project
    project = None
    if a.all_projects:
        if a.project or a.prs:
            die("--all-projects goes with neither --project nor --prs")
    else:
        project = a.project or "."
        roots = worktree_roots(project)

    prices = load_prices(a.prices)
    quota_log = a.quota_log if a.quota_log is not None else default_quota_log()
    quota_rows, quota = read_quota(quota_log, since, until) if quota_log else (0, {})
    live, trials = read_ledger(a.ledger, since, until) if a.ledger else ({}, [])

    scan = Scan(base, since, until, roots)
    started = time.time()
    scan.run()
    sys.stderr.write("token-meter: read %d transcript files (%.0f MB) in %.1f s\n"
                     % (scan.files, scan.size / 1e6, time.time() - started))
    calls, project_root = scan.calls, scan.project_root

    t = Tally(calls.values(), prices)
    ordered, every, total, subs = t.ordered, t.every, t.total, t.subs
    by_model, by_type, by_bucket, by_branch, threads = t.by_model, t.by_type, t.by_bucket, t.by_branch, t.threads
    kept_by_start, write_1h, write_unsplit = t.kept_by_start, t.write_1h, t.write_unsplit

    lines = []
    w = lines.append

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

    def sum_cols(s):
        return [whole(s.calls), n(s.tok), pct(s.tok, total.tok), n(s.inp), n(s.out), per(s.inp, s.calls)]

    w("# Token meter")
    w("")
    w("Window: %s to %s (UTC, %.1f days)." % (stamp(since), stamp(until), (until - since) / 86400.0))
    if roots is None:
        w("Project: all projects.")
    else:
        w("Project: `%s` (%s). Kept %s of the %s calls in the window; %s of those only because their "
          "session started in the project (their own folder is not one of its worktrees now)."
          % (os.path.basename(roots[0]) if roots else project, plural(len(roots), "worktree", "worktrees"),
             whole(len(ordered)), whole(len(calls)), whole(kept_by_start)))
    w("")
    w("Token counts are volumes, not costs. A cache read is counted at its full volume, although it is "
      "charged at a discount. **Tokens** = fresh input + cache writes + cache reads + output; the "
      "**context** of a call is its input side (the first three).")
    w("")
    w("**API-equivalent at list price** is the same volume at the API's published prices per model (%s), "
      "each kind of token at its own rate. These are list prices for the same volume, not what a "
      "subscription costs or what a bill would be."
      % ("price table `%s`" % os.path.basename(a.prices) if a.prices else "built-in table, read " + PRICES_READ))
    w("")

    if not ordered:
        w("No calls in the window.")
        w("")
    else:
        w("## 1. Totals")
        w("")
        priced = total.unpriced < total.calls
        at = [usd(x) if priced else "unpriced" for x in total.usd + [sum(total.usd[:3]), total.cost]]
        table(["measure", "value", "share of input side", "API-equivalent at list price"], [
            ["calls", whole(total.calls), "", ""],
            ["fresh input", n(total.fresh), pct(total.fresh, total.inp), at[0]],
            ["cache writes", n(total.write), pct(total.write, total.inp), at[1]],
            ["cache reads", n(total.read), pct(total.read, total.inp), at[2]],
            ["input side", n(total.inp), "", at[4]],
            ["output", n(total.out), "", at[3]],
            ["tokens", n(total.tok), "", at[5]],
            ["mean context per call", per(total.inp, total.calls), "", ""],
        ], texts=1)
        if total.write:
            w("Cache writes are priced by their TTL: %s at the 5-minute rate, %s at the 1-hour rate.%s"
              % (n(total.write - write_1h), n(write_1h),
                 " %s of them came with no TTL split in the usage record and are priced at the 5-minute rate."
                 % n(write_unsplit) if write_unsplit else ""))
            w("")
        if total.unpriced:
            w("The API-equivalent leaves out %s (%s tokens) that the price table gives no price for, in: %s."
              % (plural(total.unpriced, "call", "calls"), n(total.unpriced_tok),
                 ", ".join("`%s`" % m for m, s in by_tokens(by_model) if s.unpriced)))
            w("")

        w("## 2. By model")
        w("")
        table(["model"] + SUM_HEAD + ["API-equivalent at list price"],
              [[m] + sum_cols(s) + [cost_of(s)] for m, s in by_tokens(by_model)])

        w("## 3. Main session and subagents")
        w("")
        rows = [["main session", top_model(t.main)] + sum_cols(t.main), ["subagents, all", top_model(subs)] + sum_cols(subs)]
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

    status = 0
    if a.prs and ordered:
        w("## 6. Tokens per accepted result")
        w("")
        prs = pull_requests(project)
        if prs is None:
            status = 4
            w("`gh pr list` failed, so branches could not be mapped to pull requests.")
            w("")
        else:
            of_branch = prs_by_branch(prs, since, until)
            merged = [p for p in prs if p["in_window"]]

            def numbers(branch, keep):
                return ", ".join("#%s" % p.get("number") for p in of_branch.get(branch, []) if keep(p)) or "none"

            group, branches = collections.defaultdict(Sum), collections.defaultdict(list)
            for branch, s in by_tokens(by_branch):
                branches[outcome(of_branch, branch)].append((branch, s))
                group[outcome(of_branch, branch)].merge(s)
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

    if a.ledger and ordered:
        w("## 7. Tokens per scarce run")
        w("")
    if a.ledger and ordered and not live:
        w("The ledger has no launch opened in the window.")
        w("")
    elif a.ledger and ordered:
        attributed, by_target = attribute_launches(ordered, live, trials, project_root)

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

    if quota_log and not quota_rows:
        w("## 8. Plan quota")
        w("")
        w("The quota log has no row in the window.")
        w("")
    elif quota_log:
        w("## 8. Plan quota")
        w("")
        w("The quota log has %s in the window. The quota belongs to the account, not to a project: this section "
          "counts the calls of all projects in each span, whatever `--project` says."
          % plural(quota_rows, "row", "rows"))
        w("")
        w("A window is the run of rows that share a reset time. In it, two rows next to each other, at most "
          "%d minutes apart, make a counted span (a row below the highest reading of its window is a stale one from "
          "an idle session and counts as that highest reading): the points it gained are set "
          "against the calls made in it. Wider gaps are left out, since use from another machine or app may "
          "fall there. **Price-weighted** tokens count each token by its list price relative to a fresh input "
          "token of its own model, because raw tokens mix cached reads with output. A **full window** is the "
          "per-point figure times 100." % (QUOTA_GAP // 60))
        w("")
        for title, kind, length in QUOTA_WINDOWS:
            w("### %s window" % title)
            w("")
            windows = quota_windows(quota.get(kind, []), every)
            if not windows:
                w("No row in the window has this percentage and its reset time.")
                w("")
                continue
            both, points = Sum(), sum(x["points"] for x in windows)
            for x in windows:
                both.merge(x["sum"])
            full = quota_cols(points, both)
            if points > 0:
                w("**A full %s window is about %s tokens (%s price-weighted), %s at list price**, implied by "
                  "the %.1f points gained in counted spans.%s"
                  % (title, full[5], full[6], full[7], points,
                     " WARNING: fewer than %d points were observed, so this is a rough guess, not a measurement."
                     % QUOTA_FEW_POINTS if points < QUOTA_FEW_POINTS else ""))
            else:
                w("No point was gained in a counted span, so no size can be implied yet.")
            w("")
            covered = sum(x["covered"] for x in windows)
            w("Counted spans cover %s, %s of the length of %s; the percentage rose another %.1f points in the "
              "gaps left out.%s"
              % (span(covered), pct(covered, length * len(windows)), plural(len(windows), "window", "windows"),
                 sum(x["outside"] for x in windows),
                 " %s in the counted spans (%s tokens) are unpriced: they are in the tokens, not in the "
                 "price-weighted or API-equivalent figures."
                 % (plural(both.unpriced, "call", "calls"), n(both.unpriced_tok)) if both.unpriced else ""))
            w("")
            rows = []
            for x in windows[-TOP_WINDOWS:]:
                few = "no gain seen" if x["points"] <= 0 else "under %d points: rough" % QUOTA_FEW_POINTS
                rows.append([stamp(x["resets"]), span(x["covered"]), "%.1f" % x["points"]]
                            + quota_cols(x["points"], x["sum"])
                            + ["" if x["points"] >= QUOTA_FEW_POINTS else few])
            if len(windows) > 1:
                rows.append(["all %d windows" % len(windows), span(covered), "%.1f" % points] + full + [""])
            table(["window resets (UTC)", "covered", "points gained", "tokens", "price-weighted", "API-equivalent",
                   "tokens per point", "cost per point", "full window: tokens", "full window: price-weighted",
                   "full window: API-equivalent", "note"], rows)
            if len(windows) > TOP_WINDOWS:
                w("The %d latest windows are shown; the total holds all %d." % (TOP_WINDOWS, len(windows)))
                w("")
        w("Limits: use from other devices or from the chat apps counts toward the percentage but not toward "
          "this machine's volume, so the implied size reads low when there was any. How the vendor weights "
          "cached reads and model tiers is not published, so this is an estimate for this machine's mix of "
          "models and cache use, not the plan's quota in tokens.")
        w("")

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
    return status

if __name__ == "__main__":
    sys.exit(main())
