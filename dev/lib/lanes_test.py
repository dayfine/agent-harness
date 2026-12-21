#!/usr/bin/env python3
"""Unit tests for dev/lib/lanes.py (the team report's lanes).

Standard library only. The git tests build a made-up repository with linked worktrees in a temp
folder; nothing else on the machine is read. bin/test-team-report.sh is the end-to-end smoke
test of the report's lane table.
Run with: python3 -B dev/lib/lanes_test.py
"""
import os, shutil, subprocess, sys, tempfile, time, unittest

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lanes  # noqa: E402

NOW = 1768219200.0      # 2026-01-12 12:00:00 UTC
DAY = 86400


def lane(name, branch="b", commits=(), prs=None, runs=None, project="p", path=None):
    path = path or "/made/up/" + name
    return {"project": project, "name": name, "path": path, "real": path, "branch": branch, "main": False,
            "commits": list(commits) if commits is not None else None, "prs": prs, "runs": runs, "sessions": []}


class ParseTest(unittest.TestCase):
    def test_worktree_list(self):
        text = "\n".join([
            "worktree /made/up/alpha", "HEAD " + "a" * 40, "branch refs/heads/main", "",
            "worktree /made/up/wt/alpha-one", "HEAD " + "b" * 40, "branch refs/heads/feature/one", "",
            "worktree /made/up/wt/alpha-detached", "HEAD " + "c" * 40, "detached", "",
            "worktree /made/up/wt/alpha-gone", "HEAD " + "d" * 40, "branch refs/heads/gone",
            "prunable gitdir file points to non-existent location", ""])
        trees = lanes.parse_worktrees(text)
        self.assertEqual([t["path"] for t in trees], ["/made/up/alpha", "/made/up/wt/alpha-one",
                                                      "/made/up/wt/alpha-detached", "/made/up/wt/alpha-gone"])
        self.assertEqual([t["branch"] for t in trees], ["main", "feature/one", "", "gone"])
        self.assertEqual([t["detached"] for t in trees], [False, False, True, False])
        self.assertEqual(trees[1]["head"], "b" * 40)

    def test_bare_and_empty(self):
        trees = lanes.parse_worktrees("worktree /made/up/bare.git\nbare\n\nHEAD stray\n")
        self.assertEqual(len(trees), 1)
        self.assertTrue(trees[0]["bare"])
        self.assertEqual(lanes.parse_worktrees(None), [])
        self.assertEqual(lanes.parse_worktrees("HEAD before any worktree line\n"), [])

    def test_remote_repository(self):
        self.assertEqual(lanes.remote_repository("https://github.com/example-org/alpha.git"),
                         ("github.com", "example-org/alpha"))
        self.assertEqual(lanes.remote_repository("https://token@github.com/example-org/alpha"),
                         ("github.com", "example-org/alpha"))
        self.assertEqual(lanes.remote_repository("git@github.com:example-org/alpha.git"),
                         ("github.com", "example-org/alpha"))
        self.assertEqual(lanes.remote_repository("ssh://git@git.example.invalid:2222/team/beta.git\n"),
                         ("git.example.invalid", "team/beta"))
        for local in ("/made/up/alpha", "../alpha", "", None, "https://github.com/only-owner"):
            self.assertEqual(lanes.remote_repository(local), (None, None), local)

    def test_listed_projects(self):
        env = {"BOARD_PROJECTS": "# a comment\n/made/up/alpha\n\n  /made/up/beta  \n/made/up/alpha\n~/gamma\n"}
        self.assertEqual(lanes.listed_projects(env), ["/made/up/alpha", "/made/up/beta",
                                                      os.path.expanduser("~/gamma")])
        self.assertEqual(lanes.listed_projects({}), [], "no fallback to the harness's own repo")


class LaneMathTest(unittest.TestCase):
    def test_lane_of_takes_the_deepest_worktree(self):
        outer, inner, sibling = lane("alpha", path="/made/up/alpha"), lane("in", path="/made/up/alpha/.wt/in"), \
            lane("alpha2", path="/made/up/alpha2")
        found = [outer, inner, sibling]
        self.assertIs(lanes.lane_of("/made/up/alpha/src", found), outer)
        self.assertIs(lanes.lane_of("/made/up/alpha/.wt/in/src", found), inner)
        self.assertIs(lanes.lane_of("/made/up/alpha2", found), sibling, "a prefix that is no folder is not inside")
        self.assertIsNone(lanes.lane_of("/made/up/scratch", found))
        self.assertIsNone(lanes.lane_of("", found))

    def test_runs_in_the_window_by_cwd(self):
        one, two = lane("one"), lane("two")
        launches = [{"cwd": "/made/up/one/sub", "trials": [(NOW - 100, "pass"), (NOW - 50, "fail"),
                                                            (NOW - 2 * DAY, "pass"), (NOW + 10, "pass"),
                                                            (None, "pass"), (NOW - 10, "aborted")]},
                    {"cwd": "/made/up/two", "trials": [(NOW - 10, "pass"), (NOW - 9, "skipped")]},
                    {"cwd": "/made/up/elsewhere", "trials": [(NOW - 10, "pass")]},
                    {"cwd": "", "trials": [(NOW - 10, "pass")]}]
        lanes.add_runs([one, two], launches, NOW - DAY, NOW)
        self.assertEqual(one["runs"], {"pass": 1, "fail": 1, "aborted": 1})
        self.assertEqual(two["runs"], {"pass": 1, "fail": 0, "aborted": 0})

    def test_no_ledger_leaves_runs_unknown(self):
        one = lane("one")
        lanes.add_runs([one], None, NOW - DAY, NOW)
        self.assertIsNone(one["runs"])

    def test_prs_opened_and_merged_in_the_window(self):
        one, two, detached = lane("one", "feature/one"), lane("two", "feature/two"), lane("d", "")
        lanes.add_prs([one, two, detached], {"feature/one": [
            {"number": 3, "created": NOW - 100, "merged": None},
            {"number": 2, "created": NOW - 3 * DAY, "merged": NOW - 200},
            {"number": 1, "created": NOW - 3 * DAY, "merged": NOW - 2 * DAY}]}, NOW - DAY)
        self.assertEqual(one["prs"], {"opened": [3], "merged": [2]})
        self.assertEqual(two["prs"], {"opened": [], "merged": []})
        self.assertEqual(detached["prs"], {"opened": [], "merged": []})
        unread = lane("u", "feature/u")
        lanes.add_prs([unread], None, NOW - DAY)
        self.assertIsNone(unread["prs"])

    def test_attach_sessions_by_folder(self):
        one, two = lane("one"), lane("two")
        lanes.attach([one, two], [("claude:a", ["/made/up/one", "/made/up/one/src", "/made/up/two"]),
                                  ("codex:b", ["/made/up/two/x"]), ("claude:scratch", ["/made/up/scratch", ""])])
        self.assertEqual(one["sessions"], ["claude:a"])
        self.assertEqual(two["sessions"], ["claude:a", "codex:b"])

    def test_totals_count_each_thing_once(self):
        found = [lane("one", "a", commits=["c1", "c2"], prs={"opened": [5], "merged": [4]},
                      runs={"pass": 2, "fail": 1, "aborted": 0}),
                 lane("two", "b", commits=["c2", "c3"], prs={"opened": [5], "merged": []},
                      runs={"pass": 0, "fail": 1, "aborted": 1}),
                 lane("three", "c", commits=["c1"], prs={"opened": [5], "merged": []}, project="q")]
        total = lanes.totals(found)
        self.assertEqual((total["lanes"], total["commits"], total["opened"], total["merged"]), (3, 4, 2, 1))
        self.assertEqual((total["pass"], total["runs"]), (2, 5))
        self.assertTrue(total["prs_known"] and total["runs_known"] and total["commits_known"])

    def test_totals_say_what_is_unknown(self):
        total = lanes.totals([lane("one", "a", commits=None), lane("two", "b", prs=None)])
        self.assertFalse(total["prs_known"])
        self.assertFalse(total["runs_known"])
        self.assertFalse(total["commits_known"])
        self.assertTrue(lanes.totals([lane("d", "", prs=None)])["prs_known"], "a detached lane has no PRs to read")

    def test_has_work(self):
        self.assertFalse(lanes.has_work(lane("idle")))
        self.assertFalse(lanes.has_work(lane("idle", commits=None, prs={"opened": [], "merged": []},
                                             runs={"pass": 0, "fail": 0, "aborted": 0})))
        self.assertTrue(lanes.has_work(lane("c", commits=["c1"])))
        self.assertTrue(lanes.has_work(lane("m", prs={"opened": [], "merged": [1]})))
        self.assertTrue(lanes.has_work(lane("r", runs={"pass": 0, "fail": 0, "aborted": 1})))


class GitTest(unittest.TestCase):
    """A made-up project: the main worktree on main, a linked worktree with commits in the
    window, one with a commit before it, one detached at a commit in the window, and one with
    nothing of its own."""

    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.main = os.path.join(self.tmp, "alpha")
        self.wt = os.path.join(self.tmp, "wt")
        self.git("init", "-q", "-b", "main", self.main)
        self.commit(5 * DAY, "landed")
        self.git("-C", self.main, "update-ref", "refs/remotes/origin/main", "HEAD")
        self.add("alpha-one", "feature/one")
        self.commit(3600, "one: in the window", "alpha-one")
        self.commit(1800, "one: also in the window", "alpha-one")
        self.add("alpha-old", "feature/old")
        self.commit(3 * DAY, "old: before the window", "alpha-old")
        self.add("alpha-idle", "feature/idle")
        self.add("alpha-stack", "feature/stack", start="feature/one")
        self.commit(600, "stack: on top of one", "alpha-stack")
        self.git("-C", self.main, "worktree", "add", "-q", "--detach", os.path.join(self.wt, "alpha-detached"),
                 "feature/one")
        self.commit(300, "local main: not pushed")

    def git(self, *args, when=None):
        env = dict(os.environ, GIT_AUTHOR_NAME="test", GIT_AUTHOR_EMAIL="test@example.invalid",
                   GIT_COMMITTER_NAME="test", GIT_COMMITTER_EMAIL="test@example.invalid", GIT_CONFIG_GLOBAL=os.devnull,
                   GIT_CONFIG_NOSYSTEM="1")
        if when is not None:
            stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(NOW - when))
            env.update(GIT_AUTHOR_DATE=stamp, GIT_COMMITTER_DATE=stamp)
        subprocess.run(["git"] + list(args), env=env, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def commit(self, ago, message, tree=None):
        self.git("-C", os.path.join(self.wt, tree) if tree else self.main, "commit", "-q", "--allow-empty",
                 "-m", message, when=ago)

    def add(self, name, branch, start="main"):
        self.git("-C", self.main, "worktree", "add", "-q", "-b", branch, os.path.join(self.wt, name), start)

    def find(self, **more):
        return lanes.find([self.main], NOW - DAY, NOW, **more)

    def test_every_worktree_is_a_lane(self):
        found = self.find()
        names = [(l["name"], l["branch"], l["main"]) for l in found["all"]]
        self.assertEqual(names[0], ("alpha", "main", True))
        self.assertEqual(names[1:], [("alpha-detached", "", False), ("alpha-idle", "feature/idle", False),
                                             ("alpha-old", "feature/old", False), ("alpha-one", "feature/one", False),
                                             ("alpha-stack", "feature/stack", False)])
        self.assertEqual(set(l["project"] for l in found["all"]), {"alpha"})
        self.assertEqual(found["notes"], [])

    def test_commits_in_the_window_that_the_remote_lacks(self):
        found = dict((l["name"], l) for l in self.find()["all"])
        self.assertEqual(len(found["alpha-one"]["commits"]), 2)
        self.assertEqual(found["alpha-old"]["commits"], [], "a commit before the window is not counted")
        self.assertEqual(found["alpha-idle"]["commits"], [])
        self.assertEqual(len(found["alpha-stack"]["commits"]), 3, "a stacked branch holds its parent's commits")
        self.assertEqual(len(found["alpha-detached"]["commits"]), 2, "a detached worktree is read at its HEAD")
        self.assertEqual(len(found["alpha"]["commits"]), 1, "the main worktree: what is not pushed")

    def test_only_lanes_with_work_are_shown_and_totals_count_once(self):
        found = self.find()
        self.assertEqual([l["name"] for l in found["lanes"]], ["alpha", "alpha-detached", "alpha-one", "alpha-stack"],
                         "the main worktree first, the others by folder name")
        self.assertEqual(found["totals"]["commits"], 4, "one, one, stack and main: shared commits once")
        self.assertEqual(found["totals"]["lanes"], 4)

    def test_window_end_is_open(self):
        found = dict((l["name"], l) for l in lanes.find([self.main], NOW - DAY, NOW - 600)["all"])
        self.assertEqual(len(found["alpha-stack"]["commits"]), 2, "a commit at or after the end is not counted")

    def test_base_is_origin_head_when_set(self):
        self.assertEqual(lanes.default_base(self.main), "origin/main", "no origin/HEAD: origin/main")
        self.git("-C", self.main, "update-ref", "refs/remotes/origin/trunk", "feature/one")
        self.git("-C", self.main, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk")
        self.assertEqual(lanes.default_base(self.main), "origin/trunk")
        found = dict((l["name"], l) for l in self.find()["all"])
        self.assertEqual(found["alpha-one"]["commits"], [], "what the default branch holds is not the lane's")
        self.assertEqual(len(found["alpha-stack"]["commits"]), 1)

    def test_no_remote_branch_counts_every_commit_in_the_window(self):
        self.git("-C", self.main, "update-ref", "-d", "refs/remotes/origin/main")
        self.assertIsNone(lanes.default_base(self.main))
        found = dict((l["name"], l) for l in self.find()["all"])
        self.assertEqual(len(found["alpha"]["commits"]), 1)

    def test_runs_prs_and_sessions(self):
        asked = []

        def prs_of(main, branches):
            asked.append((main, branches))
            return {"feature/old": [{"number": 8, "created": NOW - 5 * DAY, "merged": NOW - 60}]}, None

        launches = [{"cwd": os.path.join(self.wt, "alpha-idle", "sub"), "trials": [(NOW - 60, "pass"), (NOW - 30, "fail")]}]
        found = self.find(launches_of=lambda main: launches, prs_of=prs_of,
                          sessions=[("claude:one", [os.path.join(self.wt, "alpha-one")]),
                                    ("codex:two", [os.path.join(self.wt, "alpha-one", "src"), self.main]),
                                    ("claude:scratch", [self.tmp])])
        self.assertEqual(asked, [(self.main, ["feature/idle", "feature/old", "feature/one", "feature/stack", "main"])])
        shown = dict((l["name"], l) for l in found["lanes"])
        self.assertEqual(shown["alpha-old"]["prs"], {"opened": [], "merged": [8]}, "a merged PR is work")
        self.assertEqual(shown["alpha-idle"]["runs"], {"pass": 1, "fail": 1, "aborted": 0}, "runs are work")
        self.assertEqual(shown["alpha-one"]["sessions"], ["claude:one", "codex:two"])
        self.assertEqual(shown["alpha"]["sessions"], ["codex:two"])
        self.assertEqual(shown["alpha-old"]["sessions"], [], "work with no known session is still shown")
        self.assertEqual((found["totals"]["merged"], found["totals"]["pass"], found["totals"]["runs"]), (1, 1, 2))

    def test_prs_not_read_are_a_note(self):
        found = self.find(prs_of=lambda main, branches: (None, "--no-gh"))
        self.assertEqual(found["notes"], ["lane PRs of alpha not checked: --no-gh"])
        self.assertTrue(all(l["prs"] is None for l in found["all"]))
        self.assertFalse(found["totals"]["prs_known"])

    def test_a_project_listed_twice_and_a_folder_that_is_no_repository(self):
        plain = os.path.join(self.tmp, "plain")
        os.makedirs(plain)
        found = lanes.find([self.main, os.path.join(self.wt, "alpha-one"), plain, os.path.join(self.tmp, "gone")],
                           NOW - DAY, NOW)
        self.assertEqual(len(found["all"]), 6, "a worktree of a listed project adds nothing")
        self.assertEqual(found["notes"], ["lanes: plain is not a git repository", "lanes: gone is not a git repository"])


if __name__ == "__main__":
    unittest.main()
