#!/usr/bin/env python3
"""Unit tests for dev/lib/pr_tree.py (the logic behind pr-tree.sh).

Standard library only. Made-up PRs built in memory; gh is a fake function.
bin/test-pr-tree.sh is the end-to-end smoke test of the wrapper.
Run with: python3 -B dev/lib/pr_tree_test.py
"""
import contextlib, io, json, os, sys, tempfile, unittest

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pr_tree as pt  # noqa: E402


def pr(number, title, head, base, decision="", latest=(), owner="me"):
    return {"number": number, "title": title, "headRefName": head, "baseRefName": base, "isDraft": False,
            "reviewDecision": decision, "latestReviews": [{"state": s} for s in latest],
            "url": f"https://example.invalid/{number}", "headRepositoryOwner": {"login": owner}}


def stack():
    # Three stacked on the fork, listed out of order; no upstream.
    return pt.Forest([pr(3, "Third", "c", "b"), pr(1, "First", "a", "main"), pr(2, "Second", "b", "a")], [], "main")


def roots():
    # Two roots on main, one with a child and one upstream twin; an upstream-only PR.
    fork = [pr(12, "Zed on X", "z", "x"), pr(11, "Why", "y", "main"), pr(10, "Ex", "x", "main"),
            pr(13, "Excluded", "q", "main"), pr(14, "Also ready", "v", "main")]
    up = [pr(100, "Ex", "x", "main", latest=["APPROVED"]), pr(101, "Upstream only", "w", "main", "CHANGES_REQUESTED")]
    return pt.Forest(fork, up, "main", "main")


class ReviewState(unittest.TestCase):
    def test_decision_and_latest_reviews(self):
        self.assertEqual(pt.review_state(pr(1, "t", "h", "main")), "awaiting review")
        self.assertEqual(pt.review_state(pr(1, "t", "h", "main", "APPROVED")), "approved")
        self.assertEqual(pt.review_state(pr(1, "t", "h", "main", latest=["APPROVED"])), "approved")
        self.assertEqual(pt.review_state(pr(1, "t", "h", "main", latest=["COMMENTED"])), "reviewed")

    def test_changes_requested_wins(self):
        self.assertEqual(pt.review_state(pr(1, "t", "h", "main", "APPROVED", ["CHANGES_REQUESTED"])),
                         "changes requested")
        self.assertEqual(pt.review_state(pr(1, "t", "h", "main", "CHANGES_REQUESTED", ["APPROVED"])),
                         "changes requested")

    def test_missing_fields(self):
        self.assertEqual(pt.review_state({"reviewDecision": None, "latestReviews": None}), "awaiting review")


class Ours(unittest.TestCase):
    def test_keeps_the_forks_owner_only(self):
        up = [pr(1, "a", "x", "main"), pr(2, "b", "y", "main", owner="other"),
              dict(pr(3, "c", "z", "main"), headRepositoryOwner=None)]
        self.assertEqual([p["number"] for p in pt.ours(up, "me")], [1])


class ForestBuild(unittest.TestCase):
    def test_twins_share_a_node(self):
        f = roots()
        self.assertEqual(set(f.nodes["x"]), {"fork", "up"})
        self.assertEqual(set(f.nodes["w"]), {"up"})
        self.assertEqual(f.num("x"), 10)  # the fork PR's number wins
        self.assertEqual(f.num("w"), 101)

    def test_children_and_roots(self):
        f = stack()
        self.assertEqual(f.roots, ["a"])
        self.assertEqual(f.children, {"b": ["c"], "a": ["b"]})
        f = roots()
        self.assertEqual(sorted(f.roots), ["q", "v", "w", "x", "y"])
        self.assertEqual(f.children, {"x": ["z"]})

    def test_base_from_the_fork_pr(self):
        f = pt.Forest([pr(1, "t", "h", "parent")], [pr(9, "t", "h", "main")], "main", "main")
        self.assertEqual(f.base_of("h"), "parent")

    def test_a_pr_based_on_itself_is_a_root(self):
        f = pt.Forest([pr(1, "t", "h", "h")], [], "main")
        self.assertEqual(f.roots, ["h"])
        self.assertEqual(f.children, {})


class Label(unittest.TestCase):
    def test_fork_upstream_and_twin(self):
        f = roots()
        self.assertEqual(f.label("y"), "#11  Why")
        self.assertEqual(f.label("x"), "#10 ⇄ U#100 (approved)  Ex")
        self.assertEqual(f.label("w"), "U#101 (changes requested)  Upstream only")

    def test_base_with_no_open_pr_is_flagged(self):
        f = pt.Forest([pr(6, "Child", "f", "e"), pr(5, "Orphan", "e", "gone")], [], "main")
        self.assertEqual(f.label("e"), "#5  Orphan  ⚠ base gone has no open PR (merged or deleted?)")
        self.assertEqual(f.label("f"), "#6  Child")

    def test_either_default_branch_is_not_flagged(self):
        f = pt.Forest([pr(1, "A", "a", "trunk"), pr(2, "B", "b", "main")], [], "trunk", "main")
        self.assertNotIn("⚠", f.label("a"))
        self.assertNotIn("⚠", f.label("b"))


class Lines(unittest.TestCase):
    def test_a_stack_nests(self):
        self.assertEqual(stack().lines(), ["main", "└── #1  First", "    └── #2  Second", "        └── #3  Third"])

    def test_siblings_by_number_with_branch_glyphs(self):
        self.assertEqual(roots().lines(), [
            "main",
            "├── #10 ⇄ U#100 (approved)  Ex",
            "│   └── #12  Zed on X",
            "├── #11  Why",
            "├── #13  Excluded",
            "├── #14  Also ready",
            "└── U#101 (changes requested)  Upstream only",
        ])

    def test_roots_grouped_by_base_in_name_order(self):
        f = pt.Forest([pr(2, "B", "b", "zeta"), pr(1, "A", "a", "alpha")], [], "main")
        self.assertEqual(f.lines()[0], "alpha")
        self.assertEqual(f.lines()[2], "zeta")

    def test_empty(self):
        self.assertEqual(pt.Forest([], [], "main").lines(), [])


class Queue(unittest.TestCase):
    def test_review_now_ready_and_slots(self):
        q = pt.queue(roots(), "org/proj", 3, order=[14, 11], exclude=[13])
        self.assertEqual(q["review_now"], ["x", "w"])
        self.assertEqual(q["ready"], ["v", "y"])  # config order; excluded, stacked and upstream ones left out
        self.assertEqual(q["slots"], 1)

    def test_unordered_by_number_after_ordered(self):
        q = pt.queue(roots(), "org/proj", 2, order=[14])
        self.assertEqual(q["ready"], ["v", "y", "q"])

    def test_no_slot_below_zero(self):
        self.assertEqual(pt.queue(roots(), "org/proj", 1)["slots"], 0)

    def test_no_upstream_every_ready_pr_is_a_slot(self):
        q = pt.queue(stack(), None, 2)
        self.assertEqual(q["ready"], ["a"])
        self.assertEqual(q["slots"], 1)


class Reports(unittest.TestCase):
    def test_text_with_upstream(self):
        f = roots()
        out = pt.text_report(f, pt.queue(f, "org/proj", 3, [14, 11], [13]), "me/proj", "org/proj", 3)
        self.assertTrue(out.startswith("## PR tree (me/proj → org/proj)\n\n```\nmain\n"))
        self.assertIn("**Review now** (open upstream: 2 of 3):\n- #10 ⇄ U#100 (approved)  Ex\n", out)
        self.assertIn("**Send next** (1 free slot):\n- #14  Also ready\n", out)
        self.assertTrue(out.endswith("**After that** (parents merged, waiting for a slot):\n- #11  Why"))

    def test_text_without_upstream(self):
        f = stack()
        out = pt.text_report(f, pt.queue(f, None, 2), "me/proj", None, 2)
        self.assertTrue(out.startswith("## PR tree (me/proj)\n"))
        self.assertNotIn("Review now", out)
        self.assertTrue(out.endswith("## Queue\n\n**Send next** (1 free slot):\n- #1  First"))

    def test_text_none_lines(self):
        f = pt.Forest([], [], "main", "main")
        out = pt.text_report(f, pt.queue(f, "org/proj", 2), "me/proj", "org/proj", 2)
        self.assertIn("```\n(no open PRs)\n```", out)
        self.assertIn("(open upstream: 0 of 2):\n- none\n", out)
        self.assertIn("**Send next** (2 free slots):\n- none (no PR has all its parents merged)", out)
        f = roots()
        out = pt.text_report(f, pt.queue(f, "org/proj", 2), "me/proj", "org/proj", 2)
        self.assertIn("(0 free slots):\n- none (no free slot)", out)

    def test_json(self):
        f = roots()
        d = json.loads(pt.json_report(f, pt.queue(f, "org/proj", 3, [14, 11], [13])))
        self.assertEqual(d["tree"], f.lines())
        self.assertEqual(d["review_now"], ["#10 ⇄ U#100 (approved)  Ex", "U#101 (changes requested)  Upstream only"])
        self.assertEqual(d["send_next"], ["#14  Also ready"])
        self.assertEqual(d["after_that"], ["#11  Why"])
        self.assertEqual(d["free_slots"], 1)


class FakeGh:
    """Answers pr list from a dict of repo -> PRs; repo view with main or the current repo."""

    def __init__(self, prs):
        self.prs, self.calls = prs, []

    def __call__(self, *args):
        self.calls.append(args)
        if args[:2] == ("pr", "list"):
            return json.dumps(self.prs[args[args.index("--repo") + 1]])
        if "defaultBranchRef" in args:
            return "main\n"
        return "me/proj\n"


class Settings(unittest.TestCase):
    def test_flags_over_config_over_repo(self):
        ask = FakeGh({})
        s = pt.settings(pt.parse_args([]), {}, ask)
        self.assertEqual((s["fork"], s["upstream"], s["author"], s["limit"]), ("me/proj", None, "me", 2))
        s = pt.settings(pt.parse_args([]), {"fork": "a/b", "upstream": "o/b", "limit": 4, "author": "z"}, ask)
        self.assertEqual((s["fork"], s["upstream"], s["author"], s["limit"]), ("a/b", "o/b", "z", 4))
        s = pt.settings(pt.parse_args(["--fork", "c/d", "--limit", "0"]), {"fork": "a/b", "limit": 4}, ask)
        self.assertEqual((s["fork"], s["author"], s["limit"]), ("c/d", "c", 0))
        self.assertEqual(len(ask.calls), 1)  # gh only when neither names the fork


class Main(unittest.TestCase):
    def run_main(self, argv, ask):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            self.assertEqual(pt.main(argv, ask), 0)
        return buf.getvalue()

    def test_asks_upstream_for_the_authors_prs_and_drops_others(self):
        ask = FakeGh({"me/proj": [pr(10, "Ex", "x", "main")],
                      "org/proj": [pr(100, "Ex", "x", "main"), pr(102, "Not ours", "x", "main", owner="other")]})
        with tempfile.TemporaryDirectory() as d:
            out = self.run_main(["--config", os.path.join(d, "none.json"), "--upstream", "org/proj",
                                 "--author", "me"], ask)
        self.assertIn("└── #10 ⇄ U#100 (awaiting review)  Ex", out)
        self.assertNotIn("Not ours", out)
        up_list = [c for c in ask.calls if c[:2] == ("pr", "list") and "org/proj" in c]
        self.assertEqual(up_list[0][-2:], ("--author", "me"))

    def test_config_file_and_json(self):
        ask = FakeGh({"me/proj": [pr(1, "First", "a", "main")]})
        with tempfile.TemporaryDirectory() as d:
            cfg = os.path.join(d, "pr-tree.json")
            with open(cfg, "w") as f:
                json.dump({"fork": "me/proj", "exclude": [1]}, f)
            d = json.loads(self.run_main(["--config", cfg, "--json"], ask))
        self.assertEqual(d["tree"], ["main", "└── #1  First"])
        self.assertEqual(d["send_next"], [])


if __name__ == "__main__":
    unittest.main()
