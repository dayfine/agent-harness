#!/usr/bin/env python3
"""Unit tests for machine_watch.py. Run with: python3 -B dev/lib/machine_watch_test.py"""
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import machine_watch as mw

SNAP = "/bin/zsh -c source /home/u/.claude/shell-snapshots/snap.sh && while :; do :; done"
PS = """\
    1     0     1   0.0   1000  0 10-00:00:00 /sbin/init
  100     1   100   2.0  50000  0    05:00:00 claude
  110   100   110  50.0  20000  0       10:00 /bin/zsh -c make
  111   110   110  30.5  10000  0       09:59 cc1 a.c
  200     1   200   1.0  40000  0    01:00:00 claude
  300     1   300  80.0   2000  0    01:34:38 %s
  301     1   301  70.0   2000  0    01:34:38 %s
  302     1   302   0.5   2000  0    01:34:38 /usr/bin/some-daemon --flag
  400     1   400  90.0   2000  0       02:00 %s
  500     1   500  60.0   3000  0       20:00 sleep 300
  501     1   500  60.0   3000  0       20:00 sleep 300
garbage line
""" % (SNAP, SNAP, SNAP.replace("snap.sh", "other.sh").replace("while :; do :; done", "true"))


class Etime(unittest.TestCase):
    def test_forms(self):
        self.assertEqual(mw.etime_seconds("00:07"), 7)
        self.assertEqual(mw.etime_seconds("12:34"), 754)
        self.assertEqual(mw.etime_seconds("01:34:38"), 5678)
        self.assertEqual(mw.etime_seconds("2-03:04:05"), 2 * 86400 + 3 * 3600 + 4 * 60 + 5)

    def test_unreadable_is_zero(self):
        self.assertEqual(mw.etime_seconds("-"), 0)


class ParsePs(unittest.TestCase):
    def test_rows(self):
        procs = mw.parse_ps(PS)
        self.assertEqual(len(procs), 11)
        make = [p for p in procs if p["pid"] == 110][0]
        self.assertEqual((make["ppid"], make["pgid"], make["cpu"], make["rss"], make["seconds"]),
                         (100, 110, 50.0, 20000 * 1024, 600))
        self.assertEqual(make["command"], "/bin/zsh -c make")

    def test_comma_decimal(self):
        self.assertEqual(mw.parse_ps("1 0 1 12,5 10 0 00:01 x")[0]["cpu"], 12.5)


def by_owner(text, sessions):
    procs = mw.parse_ps(text)
    return mw.by_owner(procs, mw.budget.owners(procs, sessions))


class ByOwner(unittest.TestCase):
    def test_tree_goes_to_the_nearest_session(self):
        rows = dict((row[0], row[1:]) for row in by_owner(PS, {100: "build", 200: "dex"}))
        self.assertEqual(rows["build"], (82.5, (50000 + 20000 + 10000) * 1024, 3))
        self.assertEqual(rows["dex"], (1.0, 40000 * 1024, 1))
        self.assertEqual(rows[mw.NO_SESSION][2], 7)

    def test_heaviest_first(self):
        self.assertEqual(by_owner(PS, {100: "build", 200: "dex"})[0][0], mw.NO_SESSION)

    def test_parent_loop_ends(self):
        self.assertEqual(by_owner("5 6 5 1.0 1 0 00:01 a\n6 5 6 1.0 1 0 00:01 b", {})[0][3], 2)


class Orphans(unittest.TestCase):
    def find(self, groups=(), cpu=20, seconds=600):
        return mw.find_orphans(mw.parse_ps(PS), mw.ORPHAN_PATTERNS, set(groups), cpu, seconds)

    def test_like_processes_are_one_finding(self):
        found = self.find()
        self.assertEqual(len(found), 1)
        self.assertEqual((found[0]["pids"], found[0]["cpu"], found[0]["seconds"], found[0]["launched"]),
                         ([300, 301], 150.0, 5678, False))

    def test_too_young_is_left_out(self):
        self.assertNotIn(400, [pid for item in self.find() for pid in item["pids"]])
        self.assertIn(400, [pid for item in self.find(seconds=60) for pid in item["pids"]])

    def test_a_child_of_a_live_session_is_no_orphan(self):
        self.assertNotIn(110, [pid for item in self.find(cpu=0, seconds=0) for pid in item["pids"]])

    def test_an_unrelated_daemon_is_no_orphan(self):
        self.assertNotIn(302, [pid for item in self.find(cpu=0, seconds=0) for pid in item["pids"]])

    def test_a_lost_heavy_job_counts_whatever_it_uses(self):
        found = [item for item in self.find(groups=[500], cpu=1000) if item["launched"]]
        self.assertEqual(len(found), 1)
        self.assertEqual((found[0]["pids"], found[0]["signature"]), ([500, 501], "job 500"))

    def test_text_and_fix(self):
        text, fix = mw.orphan_text(self.find()[0])
        self.assertIn("2 processes, no parent: 150% cpu for 1h34m", text)
        self.assertEqual(fix, "kill 300 301")
        self.assertEqual(mw.orphan_text(self.find(groups=[500], cpu=1000)[0])[1], "sh dev/lib/heavy-run.sh reap")


class Jobs(unittest.TestCase):
    def test_open_and_lost(self):
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "jobs.tsv")
            with open(path, "w") as f:
                f.write("t\topen\ta\t10\t11\tbuild\t/w\ts\tmake\n")
                f.write("t\tclose\ta\t10\t11\t\t\t\texit=0\n")
                f.write("t\topen\tb\t20\t21\tload\t/w\ts\tloop\n")
                f.write("t\topen\tc\t30\t0\tnogroup\t/w\ts\tx\n")
                f.write("short line\n")
            jobs = mw.open_jobs(path)
            self.assertEqual([job["id"] for job in jobs], ["b", "c"])
            self.assertEqual(mw.lost_groups(jobs, {20}), set())
            self.assertEqual(mw.lost_groups(jobs, {1}), {21})

    def test_no_log(self):
        self.assertEqual(mw.open_jobs("/nonexistent/jobs.tsv"), [])


class Machine(unittest.TestCase):
    def test_meminfo(self):
        self.assertEqual(mw.memory(meminfo="MemTotal:  1000 kB\nMemFree: 1 kB\nMemAvailable:  250 kB\n"),
                         (1000 * 1024, 250 * 1024))

    def test_vm_stat(self):
        text = ("Mach Virtual Memory Statistics: (page size of 4096 bytes)\nPages free: 10.\nPages active: 50.\n"
                "Pages inactive: 20.\nPages speculative: 5.\nPages wired down: 10.\nPages occupied by compressor: 5.\n")
        self.assertEqual(mw.memory(vm_stat=text), (100 * 4096, 35 * 4096))

    def test_unreadable(self):
        self.assertIsNone(mw.memory(meminfo="nothing here"))

    def test_budgets(self):
        self.assertEqual(mw.budgets("/a/b 30\n# note\n/c d 1.5  # two words\nbad\n"), [("/a/b", 30e9), ("/c d", 1.5e9)])

    def findings(self, **over):
        args = dict(load=6.0, cores=12, mem=(100, 50), disk_free=100e9, sizes={}, limits=[], load_x=1.5,
                    mem_floor_pct=5, disk_floor=20e9)
        args.update(over)
        return mw.machine_findings(**args)

    def test_nothing_wrong(self):
        self.assertEqual(self.findings(), [])

    def test_load(self):
        self.assertEqual(self.findings(load=18.0)[0][:2], ("load", "load"))
        self.assertEqual(self.findings(load=17.9), [])

    def test_memory_and_disk(self):
        self.assertEqual([found[1] for found in self.findings(mem=(100, 4), disk_free=19e9)], ["memory", "disk-free"])

    def test_budget(self):
        found = self.findings(sizes={"/p/wt": 49e9, "/q": 1e9}, limits=[("/p/wt", 30e9), ("/q", 5e9)])
        self.assertEqual([(kind, key) for kind, key, _ in found], [("disk", "disk-p-wt")])
        self.assertIn("holds 49G, over its 30G budget", found[0][2])

    def test_unknowns_are_not_findings(self):
        self.assertEqual(self.findings(load=None, mem=None, disk_free=None), [])


class Text(unittest.TestCase):
    def test_size_and_age(self):
        self.assertEqual([mw.size(n) for n in (500e3, 3.5e6, 2.1e9, 49e9)], ["500K", "3.5M", "2.1G", "49G"])
        self.assertEqual([mw.age(s) for s in (540, 5678)], ["9m", "1h34m"])


if __name__ == "__main__":
    unittest.main()
