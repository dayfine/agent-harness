#!/bin/sh
# harness: reusable
# status-board.sh -- one screen: what needs you, what is running, where each PR stands.
#
# The pull view for the human; dev/lib/notify.sh is the push (.agents/rules/human-status.md).
# It reads files, git and gh only, so a look at the board costs no agent tokens.
#
# Usage:
#   status-board.sh [--watch SECONDS] [--digest] [--no-gh] [--plain] [--config FILE]
#     --watch N   redraw every N seconds until Ctrl-C (one write per frame, no flicker)
#     --digest    plain text of at most 1,500 characters: the NEEDS YOU items and one count
#                 line per other section, to post with notify.sh:
#                   status-board.sh --digest | notify.sh send --kind info --key board-digest -
#     --no-gh     no GitHub calls: the PRS section is skipped
#     --plain     no colour (also when NO_COLOR is set or the output is not a terminal)
#     --config    config file (default ${XDG_CONFIG_HOME:-~/.config}/agent-harness/board.conf,
#                 or STATUS_BOARD_CONF)
#
# Sections. One whose source is absent is one "skipped" line, never an error.
#   NEEDS YOU       open items of the attention file (notify.sh), targets parked in a
#                   project's scarce-run ledger, and PRs that are ready (not draft) with green
#                   checks. Oldest first.
#   RUNNING         Scarce launches not yet closed. Agent sessions: every session in the live
#                   registry (BOARD_SESSIONS_DIR) whose process is alive, and every session
#                   whose transcript was written in the last BOARD_SESSION_WINDOW_MIN minutes,
#                   with its subagents under it. Per session: context size (OVER above the
#                   budget), time since the last write, status and its age (STALE: busy with
#                   no write for an hour), project, branch, PR, name, and the latest recap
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
#
# Scarce-run ledger of a project, found as dev/lib/scarce-run.sh finds it: SCARCE_LEDGER from
# its dev/scarce-run.conf (or the file SCARCE_RUN_CONF names; a linked worktree falls back to
# the main worktree's config), else ${XDG_STATE_HOME:-~/.local/state}/agent-harness/<main
# worktree's folder name>/scarce-runs.tsv.
#
# Other environment: GH (the gh executable, default gh), HANDOFF_TZ (the zone that defines
# "today" for handoff age, default UTC), STATUS_BOARD_NOW (epoch seconds, for tests).
#
# Needs python3. git and gh are optional: what needs a missing one is skipped with a reason.
# Exit codes: 0 whenever the board was drawn, also with skipped sections; 4 usage error;
# 1 no python3.

set -u

SELF_ROOT=$(cd "$(dirname "$0")/../.." && pwd)
BOARD_VARS="BOARD_PROJECTS BOARD_SESSION_WINDOW_MIN BOARD_CONTEXT_BUDGET BOARD_TRANSCRIPTS_DIR
BOARD_SESSIONS_DIR BOARD_ATTENTION_FILE BOARD_PR_AUTHOR BOARD_GH_CACHE_SEC BOARD_HANDOFF_GLOB"

conf=""
named=0
prev=""
for arg in "$@"; do
  [ "$prev" = --config ] && { conf=$arg; named=1; }
  case $arg in
    --config=*) conf=${arg#--config=}; named=1 ;;
  esac
  prev=$arg
done
if [ "$named" -eq 0 ] && [ -n "${STATUS_BOARD_CONF:-}" ]; then
  conf=$STATUS_BOARD_CONF
  named=1
fi
[ "$named" -eq 1 ] || conf=${XDG_CONFIG_HOME:-${HOME:-}/.config}/agent-harness/board.conf
case $conf in
  */*) ;;
  *) conf=./$conf ;;
esac

if [ -f "$conf" ]; then
  # A variable already in the environment wins over the file: keep it, source, put it back.
  for v in $BOARD_VARS; do eval "[ -z \"\${$v+x}\" ] || _env_$v=\$$v"; done
  # shellcheck disable=SC1090  # the config is the user's file
  . "$conf"
  for v in $BOARD_VARS; do eval "[ -z \"\${_env_$v+x}\" ] || $v=\$_env_$v"; done
elif [ "$named" -eq 1 ]; then
  echo "status-board: no config file at $conf" >&2
  exit 4
fi
for v in $BOARD_VARS; do
  # shellcheck disable=SC2163  # exporting the variable that $v names is the point
  export "$v"
done
STATUS_BOARD_SELF_ROOT=$SELF_ROOT
export STATUS_BOARD_SELF_ROOT

command -v python3 >/dev/null 2>&1 || { echo "status-board: python3 not found" >&2; exit 1; }

self=$0
while [ -L "$self" ]; do
  link=$(readlink "$self")
  case "$link" in /*) self=$link ;; *) self=$(dirname "$self")/$link ;; esac
done
exec python3 -I "$(dirname "$self")/status_board.py" "$@"
