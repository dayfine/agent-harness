#!/usr/bin/env python3
"""Unit tests for dev/lib/agent_sessions_codex.py (the Codex adapter) and for the layer of
dev/lib/agent_sessions.py that reads adapters (BOARD_CLIS, record rows, plan windows).

Standard library only. Every session file here is made up, in a temp folder named by
BOARD_CODEX_DIR. bin/test-status-board.sh and bin/test-team-report.sh are the end-to-end smoke
tests of a machine with BOARD_CLIS="claude codex".
Run with: python3 -B dev/lib/agent_sessions_codex_test.py
"""
import json, os, sys, tempfile, time, types, unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import agent_sessions as shared  # noqa: E402
import agent_sessions_codex as codex  # noqa: E402

NOW = 1768219200.0      # 2026-01-12 12:00:00 UTC
ID = "0000aaaa-1111-2222-3333-444455556666"
CHILD = "0000bbbb-1111-2222-3333-444455556666"


def iso(ago):
    return time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(NOW - ago))


def line(ago, kind, **payload):
    return json.dumps({"timestamp": iso(ago), "type": kind, "payload": payload})


def meta(ago, ident=ID, cwd="/made/up/alpha", branch="feature/x", **more):
    fields = dict(id=ident, session_id=ident, cwd=cwd, timestamp=iso(ago), originator="made-up",
                  source="cli", context_window={"window_id": "w1"}, base_instructions={"text": "made up"})
    if branch is not None:
        fields["git"] = {"branch": branch, "commit_hash": "0" * 40}
    fields.update(more)
    return line(ago, "session_meta", **fields)


def usage(total, cached=0, output=0):
    return {"input_tokens": total - output, "cached_input_tokens": cached, "cache_write_input_tokens": 0,
            "output_tokens": output, "reasoning_output_tokens": 0, "total_tokens": total}


def tokens(ago, total, last_input=1000, cached=0, output=0, window=258400, limits=None):
    info = {"total_token_usage": usage(total, output=output),
            "last_token_usage": usage(last_input + output, cached=cached, output=output),
            "model_context_window": window}
    return line(ago, "event_msg", type="token_count", info=info, rate_limits=limits)


def limits(five=None, week=None, limit_id="codex", five_resets=NOW + 3600, week_resets=NOW + 86400):
    slot = lambda pct, minutes, resets: None if pct is None else \
        {"used_percent": pct, "window_minutes": minutes, "resets_at": int(resets)}
    return {"limit_id": limit_id, "limit_name": None, "primary": slot(five, 300, five_resets),
            "secondary": slot(week, 10080, week_resets), "credits": None, "plan_type": "made-up"}


def started(ago, trigger="user"):
    return line(ago, "event_msg", type="task_started", turn_id="t", started_at=int(NOW - ago),
                model_context_window=200000, turn_attribution={"turn_trigger": trigger})


def complete(ago, said="Done."):
    return line(ago, "event_msg", type="task_complete", turn_id="t", last_agent_message=said)


def prompt(ago, said):
    return line(ago, "response_item", type="message", role="user", content=[{"type": "input_text", "text": said}])


class CodexHome(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.home = self._tmp.name
        self._env = mock.patch.dict(os.environ, {"BOARD_CODEX_DIR": self.home}, clear=False)
        self._env.start()
        for name in ("REPORT_TAIL_MB", "BOARD_CLIS", "BOARD_CONTEXT_BUDGET", "BOARD_CONTEXT_BUDGET_CODEX",
                     "BOARD_QUOTA_LOG"):
            os.environ.pop(name, None)
        os.environ["BOARD_QUOTA_LOG"] = os.path.join(self.home, "no-quota-log.tsv")

    def tearDown(self):
        self._env.stop()
        self._tmp.cleanup()

    def session(self, lines, written=10, ident=ID, day="2026/01/12"):
        folder = os.path.join(self.home, "sessions", day)
        os.makedirs(folder, exist_ok=True)
        path = os.path.join(folder, "rollout-2026-01-12T10-00-00-%s.jsonl" % ident)
        with open(path, "w") as f:
            f.write("".join(entry + "\n" for entry in lines))
        os.utime(path, (NOW - written, NOW - written))
        return path

    def only(self, window=900):
        found = codex.sessions(NOW, window)
        self.assertEqual(len(found), 1, found)
        return found[0]


class Sessions(CodexHome):
    def test_no_folder_is_no_session_and_no_reading(self):
        os.environ["BOARD_CODEX_DIR"] = os.path.join(self.home, "not-there")
        self.assertEqual(codex.sessions(NOW, 900), [])
        self.assertEqual(codex.quota(NOW), [])

    def test_a_task_started_and_not_complete_is_busy(self):
        self.session([meta(600), started(300), tokens(200, 5000, last_input=4000, cached=3000)])
        record = self.only()
        self.assertEqual((record["cli"], record["id"], record["state"]), ("codex", ID, "busy"))
        self.assertAlmostEqual(record["state_since"], NOW - 300)
        self.assertEqual((record["cwd"], record["branch"]), ("/made/up/alpha", "feature/x"))
        self.assertAlmostEqual(record["started"], NOW - 600)

    def test_a_completed_or_aborted_task_is_idle_with_its_last_message(self):
        self.session([meta(600), started(300), complete(100, "Needs you: pick one.")])
        record = self.only()
        self.assertEqual(record["state"], "idle")
        self.assertEqual(record["last_message"], "Needs you: pick one.")
        self.assertAlmostEqual(record["last_message_time"], NOW - 100)
        self.session([meta(600), started(300), line(100, "event_msg", type="turn_aborted", reason="interrupted")])
        self.assertEqual(self.only()["state"], "idle")

    def test_no_task_in_the_tail_is_unknown(self):
        self.session([meta(600)])
        record = self.only()
        self.assertEqual(record["state"], "unknown")
        self.assertIsNone(record["state_since"])

    def test_context_is_the_latest_calls_input_and_the_window_the_models(self):
        self.session([meta(600), started(500), tokens(400, 9000, last_input=7000, cached=6000, window=258400),
                      tokens(300, 20000, last_input=11000, cached=10000, output=500, window=258400)])
        record = self.only()
        self.assertEqual(record["context"], 11000)
        self.assertEqual(record["context_window"], 258400)

    def test_tokens_are_the_growth_of_the_total_inside_the_window(self):
        self.session([meta(7200), started(7000), tokens(6000, 100000), started(800, "remote_android"),
                      tokens(600, 130000, output=1000), tokens(500, 130000, output=1000), tokens(400, 150000), started(300, "queue")])
        record = self.only(window=900)
        self.assertEqual(record["tokens"]["total"], 50000)
        self.assertEqual(record["tokens"]["calls"], 2)       # the repeated count is no call
        self.assertFalse(record["tokens"]["cut"])
        self.assertEqual((record["turns"], record["humans"]), (2, 1))

    def test_a_session_begun_inside_the_window_counts_from_zero(self):
        self.session([meta(300), started(250), tokens(200, 4000, output=100)])
        found = self.only()["tokens"]
        self.assertEqual((found["total"], found["output"], found["calls"]), (4000, 100, 1))

    def test_no_token_count_at_all_is_no_token_data_not_zero(self):
        self.session([meta(300), started(250), line(200, "event_msg", type="token_count", info=None,
                                                   rate_limits=limits(5, 10))])
        record = self.only()
        self.assertIsNone(record["tokens"])
        self.assertIsNone(record["context"])

    def test_token_counts_before_the_window_only_are_zero_calls(self):
        self.session([meta(7200), tokens(6000, 100000), started(100)], written=50)
        found = self.only()["tokens"]
        self.assertEqual((found["total"], found["calls"]), (0, 0))

    def test_a_usage_key_never_recorded_is_none(self):
        info = {"total_token_usage": {"total_tokens": 900}, "model_context_window": 1000}
        self.session([meta(300), line(200, "event_msg", type="token_count", info=info, rate_limits=None)])
        found = self.only()["tokens"]
        self.assertEqual(found["total"], 900)
        self.assertIsNone(found["output"])
        self.assertIsNone(found["input"])

    def test_unreadable_lines_are_passed_over(self):
        self.session([meta(600), "{not json", "[1, 2]", "", started(300), '{"type": "event_msg", "payload": 7}',
                      tokens(200, 5000)])
        record = self.only()
        self.assertEqual(record["state"], "busy")
        self.assertEqual(record["tokens"]["total"], 5000)

    def test_missing_fields_are_empty_not_invented(self):
        self.session(['{"timestamp": "%s", "type": "session_meta", "payload": {}}' % iso(600), started(300)])
        record = self.only()
        self.assertEqual(record["id"], ID)            # from the file name
        self.assertEqual((record["cwd"], record["branch"], record["parent"], record["goal"]), ("", "", "", ""))
        self.assertIsNone(record["started"])

    def test_no_git_and_a_moved_cwd_give_no_branch(self):
        self.session([meta(600, branch=None), started(300)])
        self.assertEqual(self.only()["branch"], "")
        self.session([meta(600), line(400, "turn_context", cwd="/made/up/elsewhere"), started(300)])
        record = self.only()
        self.assertEqual((record["cwd"], record["branch"]), ("/made/up/elsewhere", ""))

    def test_a_file_written_before_the_window_is_left_out(self):
        self.session([meta(7200), started(7100)], written=3600)
        self.assertEqual(codex.sessions(NOW, 900), [])
        self.assertEqual(len(codex.sessions(NOW, 7200)), 1)

    def test_title_parent_and_goal(self):
        with open(os.path.join(self.home, "session_index.jsonl"), "w") as f:
            f.write(json.dumps({"id": CHILD, "thread_name": "old name", "updated_at": iso(900)}) + "\n")
            f.write("not json\n")
            f.write(json.dumps({"id": CHILD, "thread_name": "made-up title", "updated_at": iso(60)}) + "\n")
        self.session([meta(600, ident=CHILD, parent_thread_id=ID, agent_nickname="Nick"),
                      prompt(500, "context first\nGoal: make the made-up test pass\nmore"),
                      prompt(400, "<environment_context>no goal here</environment_context>"), started(300)],
                     ident=CHILD)
        record = self.only()
        self.assertEqual((record["title"], record["parent"]), ("made-up title", ID))
        self.assertEqual(record["goal"], "make the made-up test pass")

    def test_a_cap_on_the_bytes_read_keeps_the_count_so_far_out(self):
        filler = line(5000, "response_item", type="reasoning", summary=["x" * 1500000])
        self.session([meta(9000), tokens(8000, 100000), filler, started(800), tokens(700, 120000),
                      tokens(600, 125000)])
        os.environ["REPORT_TAIL_MB"] = "0"
        found = self.only()["tokens"]
        self.assertEqual((found["total"], found["calls"]), (5000, 1))
        self.assertTrue(found["cut"])


class Quota(CodexHome):
    def test_each_window_of_each_reading(self):
        self.session([meta(600), tokens(500, 100, limits=limits(5.0, 20.0)), tokens(100, 200, limits=limits(7.5, 21.0))])
        found = sorted((r["plan"], r["window"], r["length"], r["pct"], r["epoch"]) for r in codex.quota(NOW))
        self.assertEqual(found, [("codex", "5h", 18000, 5.0, NOW - 500), ("codex", "5h", 18000, 7.5, NOW - 100),
                                 ("codex", "week", 604800, 20.0, NOW - 500), ("codex", "week", 604800, 21.0, NOW - 100)])

    def test_null_windows_null_limits_and_the_future_are_left_out(self):
        premium = {"limit_id": "premium", "primary": {"used_percent": 3.0, "window_minutes": 43200,
                                                      "resets_at": int(NOW + 86400)}, "secondary": None}
        self.session([meta(600), tokens(500, 100, limits=None), tokens(400, 100, limits=limits(None, 30.0)),
                      tokens(300, 100, limits=premium), tokens(-60, 100, limits=limits(9.0, 9.0)),
                      line(200, "event_msg", type="token_count", info=None,
                           rate_limits={"primary": {"used_percent": "high", "window_minutes": 300, "resets_at": 1}})])
        found = sorted((r["plan"], r["window"], r["pct"]) for r in codex.quota(NOW))
        self.assertEqual(found, [("codex", "week", 30.0), ("codex premium", "30d", 3.0)])

    def test_sessions_older_than_quota_days_give_no_reading(self):
        self.session([meta(600), tokens(500, 100, limits=limits(5.0, 20.0))], written=9 * 86400)
        self.assertEqual(codex.quota(NOW), [])

    def test_window_names(self):
        self.assertEqual([codex.window_name(m) for m in (300, 10080, 1440, 90, 43200)],
                         ["5h", "week", "day", "1.5h", "30d"])


class AdapterLayer(CodexHome):
    def test_board_clis(self):
        self.assertEqual(shared.board_clis(), ["claude"])
        os.environ["BOARD_CLIS"] = " claude, Codex codex  "
        self.assertEqual(shared.board_clis(), ["claude", "codex"])
        self.assertEqual(shared.other_clis(), ["codex"])
        os.environ["BOARD_CLIS"] = "codex"
        self.assertFalse(shared.reads_claude())

    def test_a_missing_or_failing_adapter_is_a_note(self):
        notes = []
        self.assertEqual(shared.adapter_call("nosuchcli", "sessions", notes, NOW, 900), [])
        self.assertEqual(shared.adapter_call("nosuchcli", "quota", notes, NOW), [])
        self.assertEqual(notes, ["no adapter for nosuchcli (dev/lib/agent_sessions_nosuchcli.py)"])
        notes = []
        self.assertEqual(shared.adapter_call("Bad.Name", "sessions", notes, NOW, 900), [])
        self.assertIn("not a CLI name", notes[0])
        broken = types.SimpleNamespace(sessions=lambda now, window: 1 / 0, quota=lambda now: "not a list")
        with mock.patch.dict(shared._adapters, {"broken": (broken, None)}):
            notes = []
            self.assertEqual(shared.adapter_call("broken", "sessions", notes, NOW, 900), [])
            self.assertEqual(notes, ["broken sessions could not be read: ZeroDivisionError"])
            self.assertEqual(shared.adapter_call("broken", "quota", notes, NOW), [])

    def test_a_record_with_no_fields_is_a_row_of_question_marks(self):
        row = shared.record_row("codex", {"tokens": "junk", "context": True, "last_activity": "soon"}, NOW)
        self.assertEqual((row["id"], row["project"], row["branch"], row["status"]), ("?", "?", "-", ""))
        self.assertEqual((row["age"], row["context"], row["tokens"], row["turns"]), (None, None, None, None))
        self.assertFalse(row["stale"])

    def test_a_record_row(self):
        os.environ["BOARD_CONTEXT_BUDGET_CODEX"] = "200000"
        record = {"id": ID, "cwd": "/made/up/alpha", "branch": "b", "state": "busy", "state_since": NOW - 7300,
                  "last_activity": NOW - 7200, "context": 180000.0, "title": "t", "parent": CHILD,
                  "tokens": {"total": 5, "calls": 1}}
        row = shared.record_row("codex", record, NOW)
        self.assertEqual((row["cli"], row["kind"], row["status"], row["context"], row["budget"]),
                         ("codex", "codex", "busy", 180000, 200000))
        self.assertTrue(row["stale"])
        self.assertEqual(row["project"], "alpha")

    def test_children_nest_under_their_parent(self):
        rows = [shared.record_row("codex", {"id": ID, "last_activity": NOW - 50}, NOW),
                shared.record_row("codex", {"id": CHILD, "parent": ID, "title": "kid", "last_activity": NOW - 5}, NOW),
                shared.record_row("codex", {"id": "orphan", "parent": "gone", "last_activity": NOW - 9}, NOW)]
        kept = shared.nest_rows(rows)
        self.assertEqual([row["id"] for row in kept], [ID, "orphan"])
        self.assertEqual([(sub["id"], sub["title"]) for sub in kept[0]["subs"]], [(CHILD, "kid")])

    def test_plan_windows_name_each_plan_and_judge_by_one_rule(self):
        self.session([meta(7200)] + [tokens(ago, 100, limits=limits(2.0 + (3600 - ago) / 3600.0, 95.0))
                                     for ago in range(3600, -1, -600)])
        self.assertEqual([w["name"] for w in shared.plan_windows(NOW)], ["week", "5h"])     # claude only
        os.environ["BOARD_CLIS"] = "claude codex"
        notes = []
        windows = shared.plan_windows(NOW, notes)
        self.assertEqual(notes, [])
        self.assertEqual([(w["name"], w["key"]) for w in windows],
                         [("claude week", "week"), ("claude 5h", "5h"), ("codex week", "codex-week"),
                          ("codex 5h", "codex-5h")])
        week, five = windows[2], windows[3]
        self.assertEqual((week["used"], week["state"]), (95.0, "critical"))     # over BOARD_QUOTA_CRITICAL_PCT
        self.assertEqual(five["used"], 3.0)
        self.assertEqual(five["state"], "ok")
        self.assertTrue(shared.quota_line(five, NOW).startswith("codex 5h 3% used"))
        os.environ["BOARD_CLIS"] = "codex"
        self.assertEqual([w["name"] for w in shared.plan_windows(NOW)], ["codex week", "codex 5h"])

    def test_a_plan_with_no_reading_has_an_unknown_window_only_for_claude(self):
        os.environ["BOARD_CLIS"] = "claude codex"
        self.assertEqual([(w["name"], w["state"]) for w in shared.plan_windows(NOW)],
                         [("claude week", "unknown"), ("claude 5h", "unknown")])


if __name__ == "__main__":
    unittest.main()
