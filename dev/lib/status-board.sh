#!/bin/sh
# harness: reusable
# status-board.sh -- one screen: what needs you, what is running, where each PR stands.
#
# The pull view for the human; dev/lib/notify.sh is the push (.agents/rules/human-status.md).
# It reads files, git and gh only, so a look at the board costs no agent tokens.
#
# Usage:
#   status-board.sh [--watch SECONDS] [--digest] [--no-gh] [--plain] [--config FILE]
#   status-board.sh --quota-alert [--config FILE]
#     --watch N   redraw every N seconds until Ctrl-C (one write per frame, no flicker)
#     --digest    plain text of at most 1,500 characters: the NEEDS YOU items and one count
#                 line per other section, to post with notify.sh:
#                   status-board.sh --digest | notify.sh send --kind info --key board-digest -
#     --quota-alert
#                 for a scheduler: no board. For each plan window that is CRITICAL or RUNAWAY
#                 (and FAST, only with BOARD_QUOTA_ALERT_FAST=1), one push with the percentage,
#                 the pace, the projected end and the reset time:
#                   notify.sh send --kind needs-you --project quota \
#                     --key quota-<week|5h>-<reset time, epoch to the minute>-<state> TEXT
#                 where a runaway's key ends -runaway-<YYYYMMDD>; another CLI's window has the
#                 plan in its key (quota-codex-5h-...). What notify.sh answered is
#                 printed. With no such window nothing is sent or printed. notify.sh keeps the
#                 item open, so each state of a window is pushed once, a runaway at most once
#                 a day. Exit 0 either way.
#                 RUNAWAY: the pace of the last BOARD_QUOTA_RUNAWAY_HOURS (3) is BOARD_QUOTA_RUNAWAY_X (4) times the even
#                 pace (100% over the window's length) or more, and the window is projected to
#                 run out before its reset: use that has run away, not a week that merely ends
#                 early (FAST).
#     --no-gh     no GitHub calls: the PRS section is skipped
#     --plain     no colour (also when NO_COLOR is set or the output is not a terminal)
#     --config    config file (default ${XDG_CONFIG_HOME:-~/.config}/agent-harness/board.conf,
#                 or STATUS_BOARD_CONF)
#
# Under the title, one QUOTA line per plan window that the quota log has a reading for (the
# week, the 5-hour window):
#   QUOTA week 21% used, 5% elapsed, pace 2.5%/h (last hour 4.0%/h): out in ~32h, 5d before reset  FAST
# The pace is over the whole window so far, "last hour" over the log's rows of the last hour,
# and the state says where the pace leads: ok (the window lasts to its reset), FAST (it runs
# out before the reset at the whole window's pace), CRITICAL (it runs out within
# BOARD_QUOTA_CRITICAL_HOURS at either pace, or BOARD_QUOTA_CRITICAL_PCT is used; the line
# then leads with the pace that says so), STALE (no reading for 30 minutes: the last one and
# its age). A pace needs 10 minutes behind it; before that the window is ok. A window whose
# reset time has passed is shown as reset, at 0%. The log is written by a status line script;
# with no log there is no line.
# With another CLI in BOARD_CLIS there is a line per plan and every line names its plan:
#   QUOTA claude week 21% used, ...
#   QUOTA codex 5h 32% used, ...
# Another CLI's readings come from its adapter (below), by the same rule and states.
#
# Other agent CLIs. BOARD_CLIS lists the CLIs this machine runs (default "claude"; e.g.
# "claude codex"). Claude Code is read as below; another CLI by its adapter,
# dev/lib/agent_sessions_<cli>.py (agent_sessions.py, "other agent CLIs", has the contract;
# today: codex, dev/lib/agent_sessions_codex.py, and agy, Antigravity,
# dev/lib/agent_sessions_agy.py). Its sessions written in the last
# BOARD_SESSION_WINDOW_MIN minutes are listed among Claude's, labelled "<cli> · <project> ·
# <name>", with the CLI in place of "main" under them and a subagent under its parent;
# RUNNING has a "sessions:" line per CLI. A field the CLI does not record is "?". A CLI with no
# adapter, or whose files surprise its adapter, is a note under NEEDS YOU, never an error.
# Without "claude" in the list, Claude's sessions and plan are not read.
#
# Sections. One whose source is absent is one "skipped" line, never an error.
#   NEEDS YOU       open items of the attention file (notify.sh), targets parked in a
#                   project's scarce-run ledger, PRs that are ready (not draft) with green
#                   checks, and a plan window that is FAST, RUNAWAY or CRITICAL (the items that
#                   --quota-alert opened are not listed beside it). Oldest first.
#   RUNNING         Scarce launches not yet closed. Agent sessions: every session in the live
#                   registry (BOARD_SESSIONS_DIR) whose process is alive, and every session
#                   whose transcript was written in the last BOARD_SESSION_WINDOW_MIN minutes,
#                   with its subagents under it. Per session: context size (OVER above the
#                   budget), time since the last write, status and its age (STALE: busy with
#                   no write for an hour), project, branch, PR, its label (the name the names
#                   file or a "Name: ..." line of the human gives it, else its title, with
#                   its project: dev/lib/agent_sessions.py), and the latest recap
#                   the session wrote for an absent user. Only the last 256 KB of a transcript
#                   is read. The registry and transcript formats are not documented and may
#                   change: every field is optional, and a missing one is a "?" or a blank.
#   PROJECTS        branch of each root, newest handoff doc by the date in its name and its
#                   age (the rule of session-brief.sh), linked worktrees.
#   PRS             open PRs by BOARD_PR_AUTHOR per project: #N draft|ready ci:ok|fail|run|none
#                   age title. gh answers are cached for BOARD_GH_CACHE_SEC seconds.
#   SCARCE TARGETS  the output of "dev/lib/scarce-run.sh status" for each project that has
#                   that script and its config.
#
# Config: a shell file that is sourced (dev/status-board.conf.example). With none, the board
# covers the repo this script lives in. A variable set in the environment wins over the file.
#   BOARD_PROJECTS            project roots, absolute, one per line
#   BOARD_SESSION_WINDOW_MIN  minutes a session counts as running after its last write (15)
#   BOARD_CONTEXT_BUDGET      context tokens above which a session is marked OVER (150000)
#   BOARD_TRANSCRIPTS_DIR     session transcripts (default ~/.claude/projects)
#   BOARD_SESSIONS_DIR        live session registry (default ~/.claude/sessions)
#   BOARD_ATTENTION_FILE      attention file (default: NOTIFY_ATTENTION_FILE, else
#                             ${XDG_STATE_HOME:-~/.local/state}/agent-harness/attention.tsv)
#   BOARD_PR_AUTHOR           whose PRs to list (@me)
#   BOARD_GH_CACHE_SEC        seconds a gh answer is reused (120)
#   BOARD_HANDOFF_GLOB        handoff docs, relative to a project root
#                             (dev/notes/next-session-priorities-*.md)
#   BOARD_QUOTA_LOG           the quota log: a TSV with the header epoch, five_hour_pct,
#                             five_hour_resets, seven_day_pct, seven_day_resets (default
#                             ${XDG_STATE_HOME:-~/.local/state}/agent-harness/quota-log.tsv)
#   BOARD_QUOTA_CRITICAL_HOURS  CRITICAL when a window runs out within this many hours (12)
#   BOARD_QUOTA_CRITICAL_PCT    CRITICAL at this percentage used (90)
#   BOARD_CLIS                the agent CLIs to read: claude, codex, agy (claude)
#   BOARD_CODEX_DIR           Codex's folder (default CODEX_HOME, else ~/.codex)
#   BOARD_CONTEXT_BUDGET_CODEX  the context budget of Codex sessions (BOARD_CONTEXT_BUDGET)
#   BOARD_AGY_DIR             Antigravity's folder (~/.gemini/antigravity-cli)
#   BOARD_AGY_USAGE_SEC       ask `agy usage` for the plan's quota at most this often (600; 0 never)
#   BOARD_AGY_BIN             the Antigravity program (agy)
#   BOARD_CONTEXT_BUDGET_AGY  the context budget of Antigravity sessions (BOARD_CONTEXT_BUDGET)
#
# Scarce-run ledger of a project, found as dev/lib/scarce-run.sh finds it: SCARCE_LEDGER from
# its dev/scarce-run.conf (or the file SCARCE_RUN_CONF names; a linked worktree falls back to
# the main worktree's config), else ${XDG_STATE_HOME:-~/.local/state}/agent-harness/<main
# worktree's folder name>/scarce-runs.tsv.
#
# Other environment: GH (the gh executable, default gh), HANDOFF_TZ (the zone that defines
# "today" for handoff age, default UTC), STATUS_BOARD_NOTIFY (the notify.sh that --quota-alert
# posts with, default the one beside this script), STATUS_BOARD_NOW (epoch seconds, for tests).
#
# The program is dev/lib/status_board.py. The config is read by dev/lib/agent-sessions.sh, which
# this script sources; the session reader, the quota reader and the ledger's location are in
# dev/lib/agent_sessions.py, which dev/lib/team_report.py shares.
#
# Needs python3. git and gh are optional: what needs a missing one is skipped with a reason.
# Exit codes: 0 whenever the board was drawn, also with skipped sections; 4 usage error;
# 1 no python3.

set -u

LIB=$(dirname "$0")/agent-sessions.sh
[ -f "$LIB" ] || { echo "status-board: $LIB not found (this script sources it)" >&2; exit 1; }
# shellcheck source=dev/lib/agent-sessions.sh
. "$LIB"
agent_sessions_conf status-board "" "$@"
STATUS_BOARD_NOTIFY=${STATUS_BOARD_NOTIFY:-$(dirname "$0")/notify.sh}
export STATUS_BOARD_NOTIFY

command -v python3 >/dev/null 2>&1 || { echo "status-board: python3 not found" >&2; exit 1; }

exec python3 -I "$(dirname "$0")/status_board.py" "$@"
