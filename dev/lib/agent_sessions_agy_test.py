#!/usr/bin/env python3
"""Unit tests for dev/lib/agent_sessions_agy.py (the Antigravity adapter).

Standard library only. Every transcript here is made up, in a temp folder named by
BOARD_AGY_DIR; `agy usage` is never run (BOARD_AGY_USAGE_SEC=0, or a made-up program).
Run with: python3 -B dev/lib/agent_sessions_agy_test.py
"""
import json, os, subprocess, sys, tempfile, time, unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import agent_sessions as shared  # noqa: E402
import agent_sessions_agy as agy  # noqa: E402

NOW = 1768219200.0      # 2026-01-12 12:00:00 UTC
ID = "0000aaaa-1111-2222-3333-444455556666"


def iso(ago):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(NOW - ago))


def step(ago, kind, source="MODEL", status="DONE", **more):
    return json.dumps(dict(step_index=0, source=source, type=kind, status=status, created_at=iso(ago), **more))


def prompt(ago, said="made-up prompt", source="USER_EXPLICIT"):
    return step(ago, "USER_INPUT", source=source, content=said)


def call(ago, sent, cached=0, out=0, tools=(), said="", **more):
    fields = dict(model="made-up-model", input_tokens=sent, cache_read_tokens=cached, output_tokens=out, content=said)
    if tools:
        fields["tool_calls"] = list(tools)
    fields.update(more)
    return step(ago, "PLANNER_RESPONSE", **fields)


def tool(name="run_command", **args):
    return {"name": name, "args": args}


class Case(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.home = os.path.join(self.tmp.name, "agy")
        self.state = os.path.join(self.tmp.name, "state")
        env = {"BOARD_AGY_DIR": self.home, "BOARD_AGY_USAGE_SEC": "0"}
        for item in (mock.patch.dict(os.environ, env), mock.patch.object(shared, "STATE_DIR", self.state),
                     mock.patch.object(shared, "_toplevels", {})):
            item.start()
            self.addCleanup(item.stop)

    def write(self, lines, ident=ID, age=0):
        folder = os.path.join(self.home, "brain", ident, ".system_generated", "logs")
        os.makedirs(folder, exist_ok=True)
        path = os.path.join(folder, "transcript_full.jsonl")
        with open(path, "w") as f:
            f.write("\n".join(lines) + "\n")
        os.utime(path, (NOW - age, NOW - age))
        return path

    def one(self, window=3600):
        records = agy.sessions(NOW, window)
        self.assertEqual(len(records), 1)
        return records[0]


class Sessions(Case):
    def test_no_folder_is_no_sessions(self):
        self.assertEqual(agy.sessions(NOW, 3600), [])

    def test_an_answered_conversation_is_idle_with_its_last_message(self):
        self.write([prompt(300), call(290, 1000, 0, 50, tools=[tool(CommandLine="made up")]),
                    step(280, "GENERIC", content="made-up result"), call(270, 200, 1050, 30, said="all done")], age=270)
        record = self.one()
        self.assertEqual((record["cli"], record["id"], record["state"]), ("agy", ID, "idle"))
        self.assertEqual(record["state_since"], NOW - 270)
        self.assertEqual((record["last_message"], record["last_message_time"]), ("all done", NOW - 270))
        self.assertEqual(record["last_activity"], NOW - 270)
        self.assertEqual(record["started"], NOW - 300)

    def test_context_is_the_last_call_s_input_plus_its_cached_tokens(self):
        self.write([prompt(300), call(290, 1000, 0, 50), call(270, 200, 1050, 30, said="done")])
        self.assertEqual(self.one()["context"], 1250)

    def test_a_prompt_a_tool_call_a_tool_result_or_a_running_step_is_busy(self):
        for last in ([prompt(10)], [call(10, 5, tools=[tool(CommandLine="x")])],
                     [call(20, 5, tools=[tool(CommandLine="x")]), step(10, "GENERIC", content="r")],
                     [call(10, 5, said="thinking", status="RUNNING")]):
            self.write([prompt(300), call(290, 5, said="earlier answer")] + last)
            self.assertEqual(self.one()["state"], "busy", last)

    def test_an_error_step_is_idle_and_a_system_message_does_not_decide(self):
        self.write([prompt(300), step(200, "ERROR_MESSAGE", error="made up")])
        self.assertEqual(self.one()["state"], "idle")
        self.write([prompt(300), call(200, 5, said="answer"), step(100, "SYSTEM_MESSAGE", source="SYSTEM", content="x")])
        record = self.one()
        self.assertEqual((record["state"], record["state_since"], record["last_activity"]), ("idle", NOW - 200, NOW - 100))

    def test_tokens_turns_and_humans_count_only_the_window(self):
        self.write([prompt(7200), call(7100, 100, 900, 10), step(5000, "CHECKPOINT", input_tokens=40, cache_read_tokens=0,
                                                                 output_tokens=4, content="c"),
                    prompt(600, source="SYSTEM"), call(590, 10, 90, 5), prompt(300), call(290, 20, 180, 7, said="done")])
        record = self.one(3600)
        self.assertEqual(record["tokens"], {"input": 300, "cache_read": 270, "cache_write": None, "output": 12,
                                            "total": 312, "calls": 2, "cut": False})
        self.assertEqual((record["turns"], record["humans"]), (2, 1))
        wide = agy.sessions(NOW, 86400)[0]
        self.assertEqual((wide["tokens"]["calls"], wide["tokens"]["total"]), (4, 312 + 1010 + 44))

    def test_a_transcript_with_no_counts_has_tokens_none(self):
        self.write([prompt(300), step(290, "GENERIC", content="r")])
        record = self.one()
        self.assertIsNone(record["tokens"])
        self.assertEqual(record["turns"], 1)

    def test_only_transcripts_written_in_the_window_are_read_newest_first(self):
        self.write([prompt(90000)], ident="old-conversation-1", age=90000)
        self.write([prompt(50)], ident="new-conversation-1", age=50)
        self.write([prompt(500)], ident="mid-conversation-1", age=500)
        self.assertEqual([record["id"] for record in agy.sessions(NOW, 3600)], ["new-conversation-1", "mid-conversation-1"])

    def test_broken_lines_and_odd_fields_cost_a_field_not_the_record(self):
        self.write(["not json", "[1, 2]", json.dumps({"type": "PLANNER_RESPONSE", "created_at": 5, "input_tokens": "many",
                                                      "tool_calls": "none"}), prompt(60), ""])
        record = self.one()
        self.assertEqual((record["state"], record["context"], record["tokens"]), ("busy", None, None))

    def test_the_goal_line_of_a_prompt_is_the_goal(self):
        self.write([prompt(300, "Please help.\nGoal: ship the made-up thing\nmore"), call(290, 5, said="ok")])
        self.assertEqual(self.one()["goal"], "ship the made-up thing")

    def test_the_folder_is_the_git_repository_of_the_newest_file_path(self):
        repo = os.path.realpath(os.path.join(self.tmp.name, "repo"))
        os.makedirs(os.path.join(repo, "src"))
        subprocess.run(["git", "init", "-q", "-b", "made-up-branch", repo], check=True)
        outside = os.path.realpath(os.path.join(self.tmp.name, "plain"))
        os.makedirs(outside)
        self.write([prompt(300), call(290, 5, tools=[tool("read_file", Path=os.path.join(repo, "src", "a.txt"))]),
                    call(280, 5, tools=[tool("read_file", Path=os.path.join(outside, "b.txt")), tool(CommandLine="x"),
                                        tool("read_file", Path="relative/c.txt")]), call(270, 5, said="done")])
        record = self.one()
        self.assertEqual((os.path.realpath(record["cwd"]), record["branch"]), (repo, "made-up-branch"))

    def test_a_conversation_that_touched_no_file_has_no_folder(self):
        self.write([prompt(300), call(290, 5, tools=[tool(CommandLine="x")]), call(280, 5, said="done")])
        record = self.one()
        self.assertEqual((record["cwd"], record["branch"]), ("", ""))

    def test_the_record_makes_a_board_row(self):
        self.write([prompt(300), call(290, 100, 900, 5, said="done")], age=290)
        with mock.patch.dict(os.environ, {"BOARD_CLIS": "claude agy"}):
            rows = shared.adapter_rows(NOW, 3600, [])
        self.assertEqual([(row["cli"], row["status"], row["context"]) for row in rows], [("agy", "idle", 1000)])


USAGE = ("Gemini Models\tWeekly Limit Remaining\t98%\t2026-01-19T01:10:50Z\n"
         "Gemini Models\tFive Hour Limit Remaining\t60.5%\t2026-01-12T13:32:53Z\n"
         "Claude and GPT models\tWeekly Limit Remaining\t0%\t2026-01-16T03:38:50Z\n"
         "Claude and GPT models\tFive Hour Limit Remaining\tdisabled\n"
         "a line of another shape\n")


class Quota(Case):
    def test_usage_lines_become_readings_of_percent_used(self):
        rows = agy.parse_usage(USAGE, NOW)
        self.assertEqual([(row[1], row[2], row[3], row[4]) for row in rows],
                         [("agy", "week", 7 * 86400, 2.0), ("agy", "5h", 5 * 3600, 39.5),
                          ("agy claude-and-gpt", "week", 7 * 86400, 100.0)])
        self.assertEqual(rows[0][5], shared.parse_time("2026-01-19T01:10:50Z"))

    def program(self, body):
        path = os.path.join(self.tmp.name, "fake-agy")
        with open(path, "w") as f:
            f.write("#!/bin/sh\necho ran >> '%s/ran'\n%s\n" % (self.tmp.name, body))
        os.chmod(path, 0o755)
        return path

    def ran(self):
        try:
            with open(os.path.join(self.tmp.name, "ran")) as f:
                return len(f.read().split())
        except OSError:
            return 0

    def test_usage_is_asked_once_per_interval_and_kept_as_history(self):
        fake = self.program("printf 'Gemini Models\\tWeekly Limit Remaining\\t90%%\\t2026-01-19T01:10:50Z\\n'")
        with mock.patch.dict(os.environ, {"BOARD_AGY_BIN": fake, "BOARD_AGY_USAGE_SEC": "600"}):
            first = agy.quota(NOW)
            again = agy.quota(NOW + 60)
            os.utime(agy.usage_log(), (NOW - 700, NOW - 700))
            with mock.patch.object(agy.os.path, "getmtime", return_value=NOW - 700):
                later = agy.quota(NOW + 700)
        self.assertEqual((len(first), len(again), len(later), self.ran()), (1, 1, 2, 2))
        self.assertEqual(first[0], {"plan": "agy", "window": "week", "length": 7.0 * 86400, "epoch": NOW, "pct": 10.0,
                                    "resets": shared.parse_time("2026-01-19T01:10:50Z")})

    def test_zero_never_asks_and_a_failing_program_gives_no_reading(self):
        fake = self.program("exit 7")
        with mock.patch.dict(os.environ, {"BOARD_AGY_BIN": fake}):
            self.assertEqual((agy.quota(NOW), self.ran()), ([], 0))
            with mock.patch.dict(os.environ, {"BOARD_AGY_USAGE_SEC": "600"}):
                self.assertEqual((agy.quota(NOW), self.ran()), ([], 1))

    def test_old_and_broken_history_lines_are_left_out(self):
        os.makedirs(self.state)
        with open(agy.usage_log(), "w") as f:
            f.write("%s\tagy\tweek\t604800\t5\t%s\n" % (NOW - 9 * 86400, NOW))
            f.write("%s\tagy\tweek\t604800\t7\t%s\n" % (NOW - 3600, NOW + 86400))
            f.write("broken\tline\n%s\tagy\tweek\tlong\t7\t1\n" % NOW)
        self.assertEqual([reading["pct"] for reading in agy.quota(NOW)], [7.0])

    def test_readings_become_plan_windows(self):
        os.makedirs(self.state)
        with open(agy.usage_log(), "w") as f:
            f.write("%s\tagy\tweek\t604800\t7\t%s\n" % (NOW - 60, NOW + 86400))
        with mock.patch.dict(os.environ, {"BOARD_CLIS": "agy"}):
            windows = shared.plan_windows(NOW)
        self.assertEqual([(window["name"], window["key"]) for window in windows], [("agy week", "agy-week")])


if __name__ == "__main__":
    unittest.main()
