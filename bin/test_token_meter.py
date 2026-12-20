#!/usr/bin/env python3
"""Unit tests for dev/lib/token_meter.py (the logic behind token-meter.sh).

Standard library only. Small invented inputs: calls built in memory, and a
few transcript, ledger and quota files in a temp dir where a reader needs a
file. bin/test-token-meter.sh is the end-to-end smoke test of the wrapper.
Run with: python3 -B bin/test_token_meter.py
"""
import contextlib, io, json, os, sys, tempfile, unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "dev", "lib"))
import token_meter as tm  # noqa: E402

def T(s):
    return tm.parse_time(s)

def call(**kw):
    c = tm.Call()
    fields = dict(t=0.0, model="model-big", fresh=0, write=0, w1=0, split=False, read=0, out=0, session="s1",
                  agent="", role="", cwd="", branch="main", by_start=False, kept=True, usd=None, base=None)
    fields.update(kw)
    for k, v in fields.items():
        setattr(c, k, v)
    return c

def priced(c, table):
    c.usd, c.base = table.price(c)
    return c

def line(ts, mid, fresh=0, write=0, read=0, out=0, model="model-big", session="s1", cwd="", branch="main",
         ttl=None, **extra):
    usage = {"input_tokens": fresh, "cache_creation_input_tokens": write, "cache_read_input_tokens": read,
             "output_tokens": out}
    if ttl is not None:
        usage["cache_creation"] = {"ephemeral_5m_input_tokens": ttl[0], "ephemeral_1h_input_tokens": ttl[1]}
    d = {"type": "assistant", "timestamp": ts, "sessionId": session, "cwd": cwd, "gitBranch": branch,
         "message": {"model": model, "usage": usage}}
    if mid is not None:
        d["requestId"], d["message"]["id"] = "req_" + mid, "msg_" + mid
    d.update(extra)
    return json.dumps(d)

class Dies(object):
    """assertRaises(SystemExit) with the message kept off the test output."""
    def dies(self, fn, *args, **kw):
        err = io.StringIO()
        with contextlib.redirect_stderr(err), self.assertRaises(SystemExit) as cm:
            fn(*args, **kw)
        self.assertEqual(cm.exception.code, 2, err.getvalue())
        return err.getvalue()

class TmpDir(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = tm.real(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def write(self, rel, *lines):
        path = os.path.join(self.dir, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "a", encoding="utf-8") as fh:
            for x in lines:
                fh.write(x + "\n")
        return path

# ---- times, arguments, the window ----

class TimeTest(unittest.TestCase):
    def test_forms(self):
        self.assertEqual(T("2026-01-11"), T("2026-01-11T00:00:00Z"))
        self.assertEqual(T("2026-01-11T10:00:00.000Z") - T("2026-01-11"), 36000)
        self.assertAlmostEqual(T("2026-01-11T10:00:00.1234567Z"), T("2026-01-11T10:00:00Z"), delta=1)
        self.assertEqual(T("2026-01-11T10:00:00.12x"), T("2026-01-11T10:00:00Z"))  # unreadable: whole seconds
        self.assertEqual(tm.stamp(T("2026-01-11T10:00:00Z")), "2026-01-11T10:00:00Z")

    def test_not_a_time(self):
        for s in ("", "yesterday", "2026-13-01", None, 5):
            self.assertIsNone(tm.parse_time(s), s)

class WindowTest(Dies, unittest.TestCase):
    NOW = T("2026-01-17T00:00:00Z")

    def win(self, *argv):
        return tm.window(tm.parse_args(list(argv)), self.NOW)

    def test_days(self):
        self.assertEqual(self.win(), (self.NOW - 7 * 86400, self.NOW))
        self.assertEqual(self.win("--days", "1.5"), (self.NOW - 1.5 * 86400, self.NOW))

    def test_since_until(self):
        self.assertEqual(self.win("--since", "2026-01-10", "--until", "2026-01-12"), (T("2026-01-10"), T("2026-01-12")))
        self.assertEqual(self.win("--since", "2026-01-13"), (T("2026-01-13"), self.NOW))

    def test_usage_errors(self):
        self.assertIn("--until needs --since", self.dies(self.win, "--until", "2026-01-17"))
        self.assertIn("empty", self.dies(self.win, "--since", "2026-01-17", "--until", "2026-01-10"))
        self.assertIn("YYYY-MM-DD", self.dies(self.win, "--since", "Jan 10"))
        self.dies(self.win, "--since", "2026-01-10", "--until", "soon")
        self.dies(tm.parse_args, ["--bogus"])
        self.dies(tm.parse_args, ["--budget", "many"])

class MainUsageTest(Dies, TmpDir):
    def run_main(self, *argv):
        with mock.patch.dict(os.environ, {"CLAUDE_PROJECTS_DIR": self.dir}):
            return tm.main(list(argv))

    def test_errors_before_any_scan(self):
        self.assertIn("--budget", self.dies(self.run_main, "--budget", "0", "--all-projects"))
        self.assertIn("neither", self.dies(self.run_main, "--all-projects", "--prs"))
        self.assertIn("neither", self.dies(self.run_main, "--all-projects", "--project", self.dir))
        self.assertIn("not a git repository", self.dies(self.run_main, "--project", self.dir))
        with mock.patch.dict(os.environ, {"CLAUDE_PROJECTS_DIR": os.path.join(self.dir, "none")}):
            self.assertIn("no transcripts folder", self.dies(tm.main, ["--all-projects"]))

# ---- prices ----

PRICES = "\n".join([
    "model\tinput\toutput\tcache_read\tcache_write_5m\tcache_write_1h\tprompt_over",
    "# a comment",
    "",
    "model-big\t10\t50\t1\t12.5\t20",
    "model-small\t1\t5\t0.1",
    "model-nocache\t1\t5\t",
    "model-tier\t2\t2\t2\t2\t2\t1000",
    "model-tier\t1\t1\t1\t1\t1",
])

class ReadPricesTest(Dies, TmpDir):
    def test_rows(self):
        t = tm.read_prices(PRICES, "test")
        self.assertEqual(sorted(t), ["model-big", "model-nocache", "model-small", "model-tier"])
        self.assertEqual(t["model-big"], [(0, (10, 50, 1, 12.5, 20))])
        self.assertEqual(t["model-small"], [(0, (1, 5, 0.1, 1.25, 2.0))])  # empty writes follow input
        self.assertEqual(t["model-nocache"], [(0, (1, 5, None, 1.25, 2.0))])
        self.assertEqual([over for over, _ in t["model-tier"]], [0, 1000])  # sorted by prompt_over

    def test_bad_tables(self):
        self.assertIn("line 1", self.dies(tm.read_prices, "model-big\tcheap\t1", "x"))
        self.assertIn("line 2", self.dies(tm.read_prices, "model\tinput\nmodel-big\t\t1", "x"))
        self.dies(tm.read_prices, "model-big\t-1", "x")
        self.dies(tm.read_prices, "model-big\t1\tinf", "x")
        self.assertIn("cannot read", self.dies(tm.load_prices, os.path.join(self.dir, "none.tsv")))

    def test_load(self):
        path = self.write("p.tsv", PRICES)
        self.assertIn("model-tier", tm.load_prices(path).table)
        self.assertIn("claude-haiku-5-5", tm.load_prices(None).table)

class PriceTest(unittest.TestCase):
    def setUp(self):
        self.t = tm.PriceTable(tm.read_prices(PRICES, "test"))
        self.builtin = tm.load_prices(None)

    def test_model_ids(self):
        rows = self.t.table["model-big"]
        for model in ("model-big", "model-big-20260101", "model-big[1m]", "model-big@x", "model-big-latest",
                      "model-big-v2"):
            self.assertIs(self.t.rows(model), rows, model)
        for model in ("model-big-2", "model-bigger", "model-other", "(unknown)", "model"):
            self.assertIsNone(self.t.rows(model), model)

    def test_longest_name_wins(self):
        t = tm.PriceTable(tm.read_prices("model-big\t1\nmodel-big-fast\t2", "test"))
        self.assertEqual(t.rows("model-big-fast-20260101")[0][1][0], 2)
        self.assertEqual(t.rows("model-big-20260101")[0][1][0], 1)

    def cost(self, table=None, **kw):
        usd, base = (table or self.t).price(call(**kw))
        return None if usd is None else (round(sum(usd), 6), [round(x, 6) for x in usd], base)

    def test_ttl_split(self):
        # 0.1M x 10 + (0.04M x 12.5 + 0.16M x 20) + 1M x 1 + 0.01M x 50
        self.assertEqual(self.cost(model="model-big-20260101", fresh=100000, write=200000, w1=160000,
                                   read=1000000, out=10000), (6.2, [1.0, 3.7, 1.0, 0.5], 10))

    def test_no_split_is_5_minute(self):
        self.assertEqual(self.cost(write=100000, out=30000), (2.75, [0.0, 1.25, 0.0, 1.5], 10))

    def test_empty_write_prices_follow_input(self):
        self.assertEqual(self.cost(model="model-small", fresh=1000000, write=400000, w1=400000, out=200000)[0], 2.8)
        self.assertEqual(self.cost(model="model-small", write=400000)[0], 0.5)

    def test_unpriced(self):
        self.assertIsNone(self.cost(model="model-other", fresh=7000, out=1000))
        self.assertIsNone(self.cost(model="model-big-2", fresh=1000))
        self.assertIsNone(self.cost(model="model-nocache", read=5000, out=1000))  # no cache-read price
        self.assertEqual(self.cost(model="model-nocache", fresh=1000000)[0], 1.0)  # but no read: priced

    def test_prompt_over(self):
        self.assertEqual(self.cost(model="model-tier", fresh=1000, out=1000000)[0], 1.001)
        self.assertEqual(self.cost(model="model-tier", fresh=1001, out=1000000)[0], 2.002002)

    def test_builtin(self):
        b = self.builtin
        self.assertEqual(self.cost(b, model="claude-fable-5-2", fresh=1000000, out=100000)[0], 12.0)
        self.assertEqual(self.cost(b, model="claude-opus-5-5-20260101", read=10000000, out=100000)[0], 4.0)
        self.assertEqual(self.cost(b, model="claude-sonnet-5-5", write=1000000, w1=1000000, out=100000)[0], 5.0)
        self.assertEqual(self.cost(b, model="claude-haiku-5-5", fresh=50000, out=10000)[0], 0.01)
        self.assertEqual(self.cost(b, model="claude-haiku-5-5", fresh=200000, out=100000)[0], 0.35)

# ---- the scan ----

class ScanTest(TmpDir):
    SINCE, UNTIL = T("2026-01-10"), T("2026-01-17")

    def setUp(self):
        super().setUp()
        self.p = os.path.join(self.dir, "projects")
        self.repo, self.wt = os.path.join(self.dir, "repo"), os.path.join(self.dir, "wt-feat")
        for d in (self.p, self.repo, self.wt):
            os.makedirs(d)

    def scan(self, roots=None):
        s = tm.Scan(self.p, self.SINCE, self.UNTIL, roots)
        s.run()
        return s

    def only(self, s):
        self.assertEqual(len(s.calls), 1)
        return list(s.calls.values())[0]

    def test_streamed_copies_count_once_with_the_largest_usage(self):
        self.write("projects/a/s1.jsonl",
                   line("2026-01-11T10:00:00Z", "m1", 1000, 9000, 30000, 500),
                   line("2026-01-11T10:00:00Z", "m1", 1000, 9000, 30000, 2000, ttl=(0, 4000)),
                   line("2026-01-11T10:00:01Z", "m1", 900, 0, 0, 10))
        c = self.only(self.scan())
        self.assertEqual((c.fresh, c.write, c.read, c.out, c.w1, c.split), (1000, 9000, 30000, 2000, 4000, True))
        self.assertEqual(c.t, T("2026-01-11T10:00:00Z"))  # the first copy's time

    def test_skipped_lines(self):
        self.write("projects/a/s1.jsonl",
                   json.dumps({"type": "user", "cwd": "/x", "message": {"content": "what is our \"usage\"?"}}),
                   line("2026-01-11T10:00:00Z", "m0", model="<synthetic>"),  # zero usage: no call
                   line("2026-01-09T23:59:59Z", "m3", read=1),  # before the window
                   line("2026-01-17T00:00:00Z", "m4", read=1),  # at its end: outside
                   line("2026-01-10T00:00:00Z", "m5", read=1),  # at its start: inside
                   '{"timestamp":"2026-01-12T10:02:00.000Z","message":{"usage":{"input_tokens":77777')
        self.assertEqual([c.read for c in self.scan().calls.values()], [1])

    def test_lines_without_ids_are_separate_calls(self):
        self.write("projects/a/s1.jsonl", line("2026-01-11T10:00:00Z", None, read=1),
                   line("2026-01-11T10:00:00Z", None, read=1))
        self.assertEqual(len(self.scan().calls), 2)

    def test_old_file_is_not_read(self):
        path = self.write("projects/a/s1.jsonl", line("2026-01-11T10:00:00Z", "m1", read=1))
        os.utime(path, (self.SINCE - 1, self.SINCE - 1))
        s = self.scan()
        self.assertEqual((s.files, len(s.calls)), (0, 0))

    def test_main_and_subagents(self):
        sub = "projects/a/s1/subagents/"
        self.write("projects/a/s1.jsonl", line("2026-01-11T10:00:00Z", "m1", read=1, session="s1"))
        self.write(sub + "agent-aaa1.jsonl", line("2026-01-12T12:00:00Z", "m6", read=1, session="s1",
                                                  isSidechain=True, agentId="aaa1", attributionAgent="general"))
        self.write(sub + "agent-aaa1.meta.json", json.dumps({"agentType": "reviewer"}))
        self.write(sub + "agent-bbb2.jsonl", line("2026-01-13T09:00:00Z", "m8", read=1, session="s1",
                                                  isSidechain=True, agentId="bbb2", attributionAgent="builder"))
        self.write(sub + "agent-ccc3.jsonl", line("2026-01-13T10:00:00Z", "m9", read=1, session=""))
        self.write(sub + "agent-ddd4.meta.json", "not json")
        self.write(sub + "agent-ddd4.jsonl", line("2026-01-13T10:00:00Z", "m10", read=1, isSidechain=True,
                                                  agentId="ddd4", attributionAgent="lint"))
        self.write("projects/a/s2.jsonl", line("2026-01-11T10:00:00Z", "m11", read=1, session="s2",
                                               isSidechain=True, agentId="eee5"))
        got = dict((c.agent or c.session, (c.session, c.role)) for c in self.scan().calls.values())
        self.assertEqual(got, {
            "s1": ("s1", ""),                  # the main session
            "aaa1": ("s1", "reviewer"),        # the meta file wins over the line
            "bbb2": ("s1", "builder"),         # the line's attributionAgent
            "agent-ccc3": ("s1", "subagent"),  # neither: plain subagent; id and session from the path
            "ddd4": ("s1", "lint"),            # an unreadable meta file: the line
            "eee5": ("s2", "subagent"),        # a sidechain line in a main transcript
        })

    def test_project_filter(self):
        gone, elsewhere = os.path.join(self.dir, "wt-gone"), os.path.join(self.dir, "elsewhere")
        first = json.dumps({"type": "user", "sessionId": "s1", "cwd": self.repo})
        self.write("projects/a/s1.jsonl", first,
                   line("2026-01-11T10:00:00Z", "m1", read=1, cwd=self.repo),
                   line("2026-01-11T11:00:00Z", "m2", read=2, cwd=os.path.join(self.wt, "src")),
                   line("2026-01-11T12:00:00Z", "m3", read=3, cwd=gone))
        self.write("projects/a/s1/subagents/agent-a.jsonl", line("2026-01-11T13:00:00Z", "m4", read=4, cwd=gone))
        self.write("projects/b/s2.jsonl", json.dumps({"cwd": elsewhere}),
                   line("2026-01-12T08:00:00Z", "m5", read=5, session="s2", cwd=elsewhere, agentId="x"),
                   line("2026-01-12T08:30:00Z", "m6", read=6, session="s2", cwd=self.wt))
        s = self.scan([self.repo, self.wt])
        got = dict((c.read, (c.kept, c.by_start, c.role)) for c in s.calls.values())
        self.assertEqual(got, {
            1: (True, False, ""), 2: (True, False, ""),
            3: (True, True, ""),              # its folder is gone, but its session started in the repo
            4: (True, True, "subagent"),      # a subagent goes by its main session's start
            5: (False, False, ""),            # another project: kept for the plan quota only
            6: (True, False, "")})            # another session, inside a worktree
        self.assertEqual(s.project_root(os.path.join(self.wt, "src")), self.wt)
        self.assertIsNone(s.project_root(self.wt + "-other"))
        self.assertTrue(all(c.kept for c in self.scan(None).calls.values()))

    def test_holder_is_the_longest_parent(self):
        inner = os.path.join(self.repo, "nested")
        os.makedirs(inner)
        self.assertEqual(tm.holder(os.path.join(inner, "x"), [self.repo, inner]), inner)
        self.assertIsNone(tm.holder("", [self.repo]))

# ---- sums ----

class TallyTest(unittest.TestCase):
    def test_buckets(self):
        for ctx, label in ((0, "under 50k"), (49999, "under 50k"), (50000, "50k to 150k"), (149999, "50k to 150k"),
                           (150000, "150k to 300k"), (300000, "over 300k"), (10 ** 7, "over 300k")):
            self.assertEqual(tm.bucket(ctx), label, ctx)

    def test_branch_name(self):
        self.assertEqual([tm.branch_name(b) for b in ("feat/a", "", "HEAD")], ["feat/a", "(no branch)", "(no branch)"])

    def test_sums(self):
        table = tm.PriceTable(tm.read_prices(PRICES, "test"))
        calls = [call(t=3, read=200000, out=1000, cwd="/r"),
                 call(t=1, fresh=1000, write=9000, w1=12000, split=True, read=30000, out=2000, cwd="/r"),
                 call(t=2, model="model-other", read=20000, out=1000, agent="aaa1", role="reviewer", branch="feat/a"),
                 call(t=4, read=400000, out=2000, agent="bbb2", role="builder", branch="HEAD", by_start=True),
                 call(t=5, read=60000, session="s2", kept=False)]
        t = tm.Tally(calls, table)
        self.assertEqual([c.t for c in t.every], [1, 2, 3, 4, 5])
        self.assertEqual([c.t for c in t.ordered], [1, 2, 3, 4])
        self.assertEqual(t.every[0].w1, 9000)  # clipped to the writes
        self.assertEqual((t.write_1h, t.write_unsplit), (9000, 0))
        self.assertEqual((t.total.calls, t.main.calls, t.subs.calls), (4, 2, 2))
        self.assertEqual(t.total.tok, 1000 + 9000 + 30000 + 2000 + 21000 + 201000 + 402000)
        self.assertEqual(sorted(t.by_type), ["builder", "reviewer"])
        self.assertEqual(t.by_model["model-other"].unpriced, 1)
        self.assertEqual(t.total.unpriced_tok, 21000)
        self.assertEqual(dict((k, s.calls) for k, s in t.by_bucket.items()),
                         {"under 50k": 2, "150k to 300k": 1, "over 300k": 1})
        self.assertEqual(sorted(t.by_branch), ["(no branch)", "feat/a", "main"])
        self.assertEqual(t.kept_by_start, 1)
        main = t.threads[("s1", "")]
        self.assertEqual((main["who"], main["peak"], main["sum"].calls), ("main", 200000, 2))
        self.assertEqual(t.threads[("s1", "bbb2")]["who"], "builder")
        self.assertNotIn(("s2", ""), t.threads)

    def test_price_weighted(self):
        table = tm.PriceTable(tm.read_prices(PRICES, "test"))
        s = tm.Sum()
        s.add(priced(call(fresh=1000000, read=1000000), table))  # 10 + 1 USD at input price 10: 1.1M
        self.assertAlmostEqual(s.weighted, 1.1e6)
        self.assertAlmostEqual(s.cost, 11.0)
        other = tm.Sum()
        other.merge(s)
        other.merge(s)
        self.assertEqual((other.calls, other.tok, round(other.cost, 6)), (2, 4000000, 22.0))

# ---- formatting ----

class FormatTest(unittest.TestCase):
    def test_n(self):
        for x, s in ((0, "0"), (999, "999"), (999.5, "1.0k"), (101000, "101.0k"), (999949, "999.9k"),
                     (999950, "1.00M"), (12.66e6, "12.66M"), (999995000, "1.00B")):
            self.assertEqual(tm.n(x), s, x)

    def test_money_and_shares(self):
        self.assertEqual([tm.usd(x) for x in (0, 0.0155, 0.5, 12.564, 1234.5)],
                         ["$0", "$0.015", "$0.500", "$12.56", "$1,234.50"])
        self.assertEqual((tm.pct(1, 3), tm.pct(1, 0)), ("33.3 %", "n/a"))
        self.assertEqual((tm.per(9, 2), tm.per(9, 0)), ("4", "n/a"))
        self.assertEqual((tm.whole(12345), tm.plural(1, "call", "calls"), tm.plural(2, "call", "calls")),
                         ("12,345", "1 call", "2 calls"))
        self.assertEqual((tm.span(59 * 60), tm.span(3600), tm.span(66 * 60)), ("59 min", "1.0 h", "1.1 h"))

    def test_cost_of(self):
        s = tm.Sum()
        self.assertEqual(tm.cost_of(s), "$0")
        s.add(call(fresh=10))
        self.assertEqual(tm.cost_of(s), "unpriced")
        s.add(call(fresh=10, usd=(1.0, 0.0, 0.0, 0.0), base=1))
        self.assertEqual(tm.cost_of(s), "$1.00 + 1 call unpriced")
        self.assertEqual(tm.top_model(s), "model-big (100.0 %)")
        self.assertEqual(tm.top_model(tm.Sum()), "")

# ---- 6. pull requests ----

class PullRequestTest(unittest.TestCase):
    def test_outcomes(self):
        prs = [{"number": 7, "headRefName": "feat/a", "state": "MERGED", "mergedAt": "2026-01-14T00:00:00Z"},
               {"number": 8, "headRefName": "feat/gone", "state": "CLOSED", "mergedAt": None},
               {"number": 9, "headRefName": "feat/old", "state": "MERGED", "mergedAt": "2025-12-01T00:00:00Z"},
               {"number": 10, "headRefName": "feat/b", "state": "OPEN", "mergedAt": None},
               {"number": 11, "headRefName": "feat/end", "state": "MERGED", "mergedAt": "2026-01-17T00:00:00Z"},
               {"number": 12, "headRefName": "feat/b", "state": "CLOSED", "mergedAt": None}]
        of = tm.prs_by_branch(prs, T("2026-01-10"), T("2026-01-17"))
        self.assertEqual([p["number"] for p in prs if p["in_window"]], [7])
        self.assertEqual(dict((b, tm.outcome(of, b)) for b in ("feat/a", "feat/b", "feat/old", "feat/end",
                                                                "feat/gone", "main")),
                         {"feat/a": "merged", "feat/b": "open", "feat/old": "merged outside",
                          "feat/end": "merged outside", "feat/gone": "closed", "main": "none"})
        self.assertEqual(set(k for k, _ in tm.OUTCOMES), {"merged", "open", "merged outside", "closed", "none"})

    def test_gh_fails(self):
        err = io.StringIO()
        with mock.patch.dict(os.environ, {"GH": "/nonexistent/gh"}), contextlib.redirect_stderr(err):
            self.assertIsNone(tm.pull_requests("."))
        self.assertIn("gh pr list failed", err.getvalue())

# ---- 7. the ledger ----

LEDGER_HEAD = "time\tevent\tid\tresource\ttarget\tresult\tcwd\tsession"

class LedgerTest(Dies, TmpDir):
    def ledger(self, *rows):
        return self.write("ledger.tsv", LEDGER_HEAD, *("\t".join(r) for r in rows))

    def test_read(self):
        wt = self.dir
        path = self.ledger(("2026-01-08T09:00:00Z", "open", "L0", "b", "t-alpha", "", wt, ""),
                           ("2026-01-12T09:00:00Z", "trial", "L0", "b", "t-alpha", "pass", "", ""),
                           ("2026-01-13T10:30:00Z", "open", "L4", "b", "t-beta", "", wt, ""),
                           ("2026-01-13T10:30:00Z", "open", "L4", "b", "t-gamma", "", wt, "s9"),
                           ("2026-01-13T10:40:00Z", "trial", "L4", "b", "t-gamma", "pass", "", ""),
                           ("2026-01-13T10:50:00Z", "trial", "L4", "b", "", "aborted", "", ""),
                           ("2026-01-17T00:00:00Z", "trial", "L4", "b", "t-beta", "fail", "", ""),
                           ("2026-01-13T11:00:00Z", "trial", "", "b", "t-beta", "fail", "", ""))
        live, trials = tm.read_ledger(path, T("2026-01-10"), T("2026-01-17"))
        self.assertEqual(sorted(live), ["L4"])  # L0 opened before the window, with its trials
        L = live["L4"]
        self.assertEqual((L["targets"], L["cwd"], L["session"]), (["t-beta", "t-gamma"], wt, "s9"))
        self.assertEqual([(t, r) for _, t, r, _ in trials], [("t-gamma", "pass"), ("(no target)", "aborted")])

    def test_bad_ledgers(self):
        self.assertIn("lacks", self.dies(tm.read_ledger, self.write("short.tsv", "time\tevent\tid"), 0, 1))
        self.assertIn("cannot read", self.dies(tm.read_ledger, os.path.join(self.dir, "none.tsv"), 0, 1))

    def test_attribute(self):
        W, R = "/w", "/r"
        def launch(i, t, cwd="", session="", targets=("t-alpha",)):
            return {"id": i, "t": T(t), "cwd": cwd, "session": session, "targets": list(targets),
                    "results": tm.collections.Counter(), "calls": 0, "tok": 0}
        live = dict((L["id"], L) for L in (
            launch("L3", "2026-01-11T10:30:00Z", R, "s1"),
            launch("L1", "2026-01-12T11:00:00Z", W),
            launch("L4", "2026-01-13T10:30:00Z", W, targets=("t-beta", "t-gamma")),
            launch("L5", "2026-01-14T00:00:00Z", "/nowhere")))
        trials = [("L3", "t-alpha", "pass", 0), ("L3", "t-alpha", "aborted", 0), ("L4", "t-gamma", "pass", 0)]
        roots = {W: W, R: R}
        calls = [call(t=T("2026-01-11T10:00:00Z"), read=100, cwd=R),       # before any launch
                 call(t=T("2026-01-11T10:30:00Z"), read=200, cwd=R),       # L3, opened at that second
                 call(t=T("2026-01-12T10:00:00Z"), read=300, cwd="/gone"),  # L3 by its session
                 call(t=T("2026-01-12T12:00:00Z"), read=400, cwd=W + "/x"),  # L1, by worktree
                 call(t=T("2026-01-13T09:00:00Z"), read=500, cwd=W, session="s7"),  # still L1
                 call(t=T("2026-01-13T11:00:00Z"), read=600, cwd=W)]       # L4
        attributed, by_target = tm.attribute_launches(calls, live, trials, lambda cwd: roots.get(cwd) or (
            W if cwd.startswith(W + "/") else None))
        self.assertEqual((attributed.calls, attributed.tok), (5, 2000))
        self.assertEqual(dict((k, (L["calls"], L["tok"])) for k, L in live.items()),
                         {"L3": (2, 500), "L1": (2, 900), "L4": (1, 600), "L5": (0, 0)})
        self.assertEqual(live["L3"]["results"], {"pass": 1, "aborted": 1})
        self.assertEqual(by_target["t-alpha"]["launches"], 3)  # L3, L1 and L5
        self.assertEqual(by_target["t-alpha"]["tok"], 1400)
        self.assertEqual((by_target["t-beta"]["tok"], by_target["t-gamma"]["tok"]), (300, 300))  # split evenly
        self.assertEqual(by_target["t-gamma"]["results"], {"pass": 1})

# ---- 8. the quota log ----

QUOTA_HEAD = "epoch\tfive_hour_pct\tfive_hour_resets\tseven_day_pct\tseven_day_resets"

class QuotaLogTest(Dies, TmpDir):
    def test_read(self):
        A, F = str(int(T("2026-01-13"))), str(int(T("2026-01-12T15:00:00Z")))
        def at(s):
            return str(int(T(s)))
        path = self.write("q.tsv", QUOTA_HEAD,
                          "\t".join([at("2026-01-12T12:10:00Z"), "13", F, "48", A]),
                          "\t".join([at("2026-01-12T12:02:00Z"), "11", F, "", ""]),     # empty 7-day fields
                          "\t".join([at("2026-01-12T12:03:00Z"), "", "", " 47 ", A]),  # empty 5-hour fields
                          "\t".join([at("2026-01-09T12:00:00Z"), "1", F, "1", A]),     # before the window
                          "\t".join(["", "1", F, "1", A]),                             # no time
                          "\t".join([at("2026-01-12T12:04:00Z"), "x", F]))             # short, not a number
        count, rows = tm.read_quota(path, T("2026-01-10"), T("2026-01-17"))
        self.assertEqual(count, 4)
        self.assertEqual([p for _, p, _ in rows["five_hour"]], [11, 13])  # sorted by time
        self.assertEqual([p for _, p, _ in rows["seven_day"]], [47, 48])

    def test_bad_logs(self):
        self.assertIn("lacks", self.dies(tm.read_quota, self.write("s.tsv", "epoch\tseven_day_pct"), 0, 1))
        self.assertIn("cannot read", self.dies(tm.read_quota, os.path.join(self.dir, "none.tsv"), 0, 1))

    def test_default_log(self):
        with mock.patch.dict(os.environ, {"XDG_STATE_HOME": self.dir}):
            self.assertIsNone(tm.default_quota_log())
            path = self.write("agent-harness/quota-log.tsv", QUOTA_HEAD)
            self.assertEqual(tm.default_quota_log(), path)

class QuotaWindowsTest(unittest.TestCase):
    M = 60

    def windows(self, rows, calls=()):
        return tm.quota_windows(rows, sorted(calls, key=lambda c: c.t))

    def test_steady_gain(self):
        M = self.M
        calls = [call(t=0, read=1), call(t=5 * M, read=2), call(t=10 * M, read=4), call(t=11 * M, read=8, kept=False)]
        [w] = self.windows([(0, 40.0, 900), (10 * M, 41.0, 900 + 30), (20 * M, 43.5, 900)], calls)
        self.assertEqual((w["resets"], w["points"], w["covered"], w["outside"]), (900, 3.5, 20 * M, 0.0))
        # t0 < t <= t1: the call at the first row is before it; another project's call counts
        self.assertEqual(w["sum"].tok, 2 + 4 + 8)

    def test_reset_starts_a_window(self):
        [a, b] = self.windows([(0, 90.0, 1000), (60, 95.0, 1000), (120, 1.0, 2000), (180, 3.0, 2000)])
        self.assertEqual((a["resets"], a["points"], b["resets"], b["points"]), (1000, 5.0, 2000, 2.0))
        [w] = self.windows([(0, 1.0, 1000), (60, 2.0, 1000 + tm.QUOTA_SAME_RESET)])
        self.assertEqual(w["points"], 1.0)  # a reset time within a minute is the same window

    def test_gap_left_out(self):
        gap = tm.QUOTA_GAP + 1
        [w] = self.windows([(0, 41.0, 1), (gap, 44.0, 1), (gap + 60, 45.0, 1)], [call(t=gap - 1, read=5)])
        self.assertEqual((w["points"], w["outside"], w["covered"], w["sum"].calls), (1.0, 3.0, 60, 0))
        [w] = self.windows([(0, 41.0, 1), (tm.QUOTA_GAP, 44.0, 1)])
        self.assertEqual(w["points"], 3.0)  # exactly the gap still counts

    def test_stale_lower_reading(self):
        [w] = self.windows([(0, 1.0, 9), (60, 3.0, 9), (120, 2.0, 9), (180, 2.5, 9)])
        self.assertEqual((w["points"], w["high"], w["covered"]), (2.0, 3.0, 180))
        [w] = self.windows([(0, 1.0, 9), (60, 3.0, 9), (120, 2.0, 9), (180, 3.5, 9)])
        self.assertEqual(w["points"], 2.5)  # a rise counts from the highest reading, not the stale one

    def test_empty(self):
        self.assertEqual(self.windows([]), [])

    def test_cols(self):
        s = tm.Sum()
        s.add(call(read=1000, usd=(0.0, 0.0, 0.5, 0.0), base=1))
        self.assertEqual(tm.quota_cols(0, s), ["1.0k", "500.0k", "$0.500"] + ["n/a"] * 5)
        self.assertEqual(tm.quota_cols(2, s), ["1.0k", "500.0k", "$0.500", "500", "$0.250", "50.0k", "25.00M",
                                               "$25.00"])

# ---- the report's sentences, from main() in-process ----

class ReportTest(TmpDir):
    def setUp(self):
        super().setUp()
        self.write("p/a/s1.jsonl",
                   line("2026-01-11T10:00:00Z", "c1", 100000, 200000, 1000000, 10000, model="model-big-20260101",
                        ttl=(40000, 160000)),
                   line("2026-01-11T10:10:00Z", "c2", 0, 100000, 0, 30000),
                   line("2026-01-11T10:30:00Z", "c4", 1000, 0, 0, 1000, model="model-big-2"))
        self.prices = self.write("prices.tsv", PRICES)

    def report(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        env = {"CLAUDE_PROJECTS_DIR": os.path.join(self.dir, "p"), "XDG_STATE_HOME": self.dir}
        with mock.patch.dict(os.environ, env), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = tm.main(["--since", "2026-01-10", "--until", "2026-01-17", "--all-projects"] + list(argv))
        self.assertEqual(status, 0, err.getvalue())
        return out.getvalue()

    def test_prices_and_ttl(self):
        out = self.report("--prices", self.prices)
        self.assertIn("(price table `prices.tsv`)", out)
        self.assertIn("| tokens | 1.44M |  | $8.95 |", out)  # 6.20 + 2.75
        self.assertIn("40.0k at the 5-minute rate, 160.0k at the 1-hour rate. 100.0k of them came with no TTL split",
                      out)
        self.assertIn("leaves out 1 call (2.0k tokens) that the price table gives no price for, in: `model-big-2`.",
                      out)
        self.assertIn("(built-in table, read %s)" % tm.PRICES_READ, self.report())
        self.assertIn("| tokens | 1.44M |  | unpriced |", self.report())

    def test_budget(self):
        self.assertIn("Budget: 150.0k of context per call. 1 of 1 session peaked above it", self.report())
        self.assertIn("0 of 1 session peaked above it", self.report("--budget", "2000000"))

    def test_empty_window(self):
        out = self.report("--since", "2025-06-01", "--until", "2025-06-02")
        self.assertIn("No calls in the window.", out)
        self.assertNotIn("## 1.", out)

    def test_quota_log_without_rows(self):
        q = self.write("q.tsv", QUOTA_HEAD, "1\t1\t1\t1\t1")
        self.assertIn("The quota log has no row in the window.", self.report("--quota-log", q))
        self.assertNotIn("## 8.", self.report())  # no log in the state folder

class ImportTest(unittest.TestCase):
    def test_import_runs_nothing(self):
        for name in ("calls", "lines", "a", "status", "report"):
            self.assertFalse(hasattr(tm, name), name)

if __name__ == "__main__":
    unittest.main()
