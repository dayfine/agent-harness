#!/usr/bin/env python3
"""Unit tests for session_budget.py. Run with: python3 -B dev/lib/session_budget_test.py

Made-up process tables, and idle processes these tests start themselves: no other process is
read for its environment or has its priority changed."""
import contextlib
import io
import os
import subprocess
import sys
import tempfile
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import session_budget as sb

ONE = "11111111-2222-3333-4444-555555555555"
TWO = "99999999-2222-3333-4444-555555555555"
SECRET = "hunter2-do-not-show"
DAEMON = "/opt/gp/bin/gamepilot_daemon --serial /dev/x"


def proc(pid, ppid=1, cpu=0.0, command="python3 work.py", nice=0, rss=0):
    return {"pid": pid, "ppid": ppid, "pgid": pid, "cpu": cpu, "rss": rss, "nice": nice, "seconds": 60, "command": command}


class SessionIdIn(unittest.TestCase):
    def test_after_the_command(self):
        self.assertEqual(sb.session_id_in("python3 a.py HOME=/h CLAUDE_CODE_SESSION_ID=%s T=1" % ONE, "python3 a.py"), ONE)

    def test_named_in_the_command_only(self):
        command = "env CLAUDE_CODE_SESSION_ID=%s job" % TWO
        self.assertEqual(sb.session_id_in(command + " HOME=/h", command), "")
        self.assertEqual(sb.session_id_in(command + " CLAUDE_CODE_SESSION_ID=" + ONE, command), ONE)

    def test_a_changed_process_or_two_values_say_nothing(self):
        line = "python3 b.py CLAUDE_CODE_SESSION_ID=" + ONE
        self.assertEqual(sb.session_id_in(line, "python3 a.py"), "")
        self.assertEqual(sb.session_id_in(line + " NOTE=x CLAUDE_CODE_SESSION_ID=" + TWO, "python3 b.py"), "")

    def test_a_longer_name_or_an_odd_value_is_not_it(self):
        self.assertEqual(sb.session_id_in("a MY_CLAUDE_CODE_SESSION_ID=" + ONE, "a"), "")
        self.assertEqual(sb.session_id_in("a CLAUDE_CODE_SESSION_ID=$(reboot)", "a"), "")


class Environment(unittest.TestCase):
    def test_only_the_id_comes_out(self):
        text = "  7 python3 a.py TOKEN=%s CLAUDE_CODE_SESSION_ID=%s KEY=%s\n  8 python3 b.py TOKEN=%s\n" % (SECRET, ONE, SECRET, SECRET)
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            found = sb.environment_sessions([proc(7, command="python3 a.py"), proc(8, command="python3 b.py")], text)
        self.assertEqual(found, {7: ONE})
        self.assertEqual(out.getvalue() + err.getvalue(), "")

    def test_proc_folder(self):
        with tempfile.TemporaryDirectory() as root:
            os.mkdir(os.path.join(root, "self"))
            os.mkdir(os.path.join(root, "7"))
            with open(os.path.join(root, "7", "environ"), "w") as f:
                f.write("TOKEN=%s\0NOTE=x CLAUDE_CODE_SESSION_ID=%s\0CLAUDE_CODE_SESSION_ID=%s\0" % (SECRET, TWO, ONE))
            self.assertEqual(sb.environment_sessions([proc(7), proc(8)], proc_root=root), {7: ONE})


class Owners(unittest.TestCase):
    def test_parents_first_then_the_environment(self):
        procs = [proc(10, command="claude"), proc(11, 10), proc(20), proc(21, 20), proc(30)]
        self.assertEqual(sb.owners(procs, {10: ONE}, {11: TWO, 20: TWO}), {10: ONE, 11: ONE, 20: TWO, 21: TWO})


class Exempt(unittest.TestCase):
    def exempt(self, *procs, sessions=(), patterns=sb.EXEMPT_PATTERNS):
        return sb.exempt_pids(list(procs), dict.fromkeys(sessions, ONE), patterns)

    def test_what_the_default_covers(self):
        for command in (DAEMON, "gamepilot run frlg.x --console a", "/h/install/current/gamepilot ui --port 1",
                        "_build/default/bin/gamepilot.exe run x", "/bin/sh /h/kit/daemon_b.sh --capture 1",
                        "sh /w/dev/lib/scarce-run.sh run --target x", "/h/kit/gamepilot_daemon.3b018 --port 0", "/h/bin/gp-pinned12.exe run x", "sh /h/lablock.sh run", "claude --resume", "/h/MacOS/claude bg-spare",
                        "codex exec"):
            self.assertEqual(self.exempt(proc(5, command=command)), {5}, command)

    def test_a_job_that_only_names_the_project_is_not(self):
        for command in ("python3 /h/wt/GamePilot-x/a.py", "python3 fit.py /h/share/gamepilot/runs",
                        "sh -c gamepilot_check", "claudette"):
            self.assertEqual(self.exempt(proc(5, command=command)), set(), command)

    def test_with_what_it_started_but_not_what_an_agent_started(self):
        self.assertEqual(self.exempt(proc(5, command="gamepilot run x"), proc(6, 5), proc(7, 6)), {5, 6, 7})
        self.assertEqual(self.exempt(proc(5, command="claude"), proc(6, 5)), {5})
        self.assertEqual(self.exempt(proc(4, command="gamepilot run x"), proc(5, 4), proc(6, 5), sessions=[5]), {4, 5})

    def test_the_agent_itself_whatever_the_setting(self):
        self.assertEqual(self.exempt(proc(5, command="claude"), proc(6, command=DAEMON), patterns="^nothing$"), {5})


class Budget(unittest.TestCase):
    def setUp(self):
        self.procs = [proc(1, cpu=300, rss=3), proc(2, cpu=200, rss=4), proc(3, cpu=90), proc(4, cpu=500, nice=19),
                      proc(5, cpu=500, nice=20), proc(6, cpu=500, command=DAEMON), proc(9, cpu=900)]
        self.row = sb.usage(self.procs, dict.fromkeys(range(1, 7), ONE), {6})[ONE]

    def test_usage(self):
        self.assertEqual((self.row["cpu"], self.row["mem"], self.row["pressing"]), (2090, 7, 590))
        self.assertEqual([p["pid"] for p in self.row["can_lower"]], [1, 2, 3])

    def test_a_process_of_no_session_is_in_no_row(self):
        self.assertEqual(sb.usage(self.procs, {}, set()), {})

    def test_over(self):
        self.assertEqual(sb.over(self.row, 400, 6), {"cpu", "mem"})
        self.assertEqual(sb.over(self.row, 590, 7), set())
        self.assertEqual(sb.over(self.row, 0, 0), set())

    def test_the_busiest_until_the_rest_fits(self):
        self.assertEqual([p["pid"] for p in sb.to_lower(self.row, 400)], [1])
        self.assertEqual([p["pid"] for p in sb.to_lower(self.row, 100)], [1, 2])
        self.assertEqual(sb.to_lower(self.row, 590), [])


class TwoChecks(unittest.TestCase):
    def test_second_check_in_a_row(self):
        staying, state = sb.staying_over({}, {ONE: {"cpu"}}, 1000)
        self.assertEqual(staying, {})
        self.assertEqual(sb.staying_over(state, {ONE: {"cpu", "mem"}}, 1600)[0], {ONE: {"cpu"}})

    def test_a_check_under_budget_starts_over(self):
        _, state = sb.staying_over({}, {ONE: {"cpu"}}, 1000)
        _, state = sb.staying_over(state, {ONE: set()}, 1300)
        self.assertEqual(state, {})

    def test_too_close_and_too_far_apart(self):
        _, state = sb.staying_over({}, {ONE: {"cpu"}}, 1000)
        self.assertEqual(sb.staying_over(state, {ONE: {"cpu"}}, 1030)[0], {})
        self.assertEqual(sb.staying_over(state, {ONE: {"cpu"}}, 1000 + sb.CONSECUTIVE + 1)[0], {})

    def test_state_file(self):
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "new", "state.json")
            self.assertEqual(sb.read_state(path), {})
            sb.write_state(path, {"a cpu": [1, 2]})
            self.assertEqual(sb.read_state(path), {"a cpu": (1.0, 2.0)})
            with open(path, "w") as f:
                f.write('{"a cpu": 3}')
            self.assertEqual(sb.read_state(path), {})


class OwnProcess(unittest.TestCase):
    """The real ps and setpriority, on one idle process of this test."""

    def setUp(self):
        self.child = subprocess.Popen([sys.executable, "-c", "print(1, flush=True); import time; time.sleep(60)"],
                                      stdout=subprocess.PIPE, env=dict(os.environ, CLAUDE_CODE_SESSION_ID=ONE, TOKEN=SECRET))
        self.addCleanup(self.child.stdout.close)
        self.addCleanup(self.child.wait)
        self.addCleanup(self.child.kill)
        self.child.stdout.readline()    # the interpreter runs, so the command line is final
        self.proc = proc(self.child.pid, command=subprocess.run(
            ["ps", "-ww", "-o", "command=", "-p", str(self.child.pid)], stdout=subprocess.PIPE, encoding="utf-8").stdout.strip())

    def test_its_session(self):
        self.assertEqual(sb.environment_sessions([self.proc]), {self.child.pid: ONE})

    def test_lowered(self):
        self.assertTrue(sb.lower(self.proc))
        self.assertGreaterEqual(os.getpriority(os.PRIO_PROCESS, self.child.pid), sb.LOWEST)

    def test_another_command_under_the_same_pid_is_left_alone(self):
        before = os.getpriority(os.PRIO_PROCESS, self.child.pid)
        self.assertFalse(sb.lower(dict(self.proc, command="something else")))
        self.assertEqual(os.getpriority(os.PRIO_PROCESS, self.child.pid), before)


class Brief(unittest.TestCase):
    def test_no_folders_options_or_assignments(self):
        self.assertEqual(sb.brief("/opt/x/Python /h/work.py --token=" + SECRET), "Python work.py")
        self.assertEqual(sb.brief("curl --token " + SECRET), "curl")
        self.assertEqual(sb.brief("env TOKEN=%s x" % SECRET), "env")


if __name__ == "__main__":
    unittest.main()
