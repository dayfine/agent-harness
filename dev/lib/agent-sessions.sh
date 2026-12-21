#!/bin/sh
# harness: reusable
# agent-sessions.sh -- the board's config, for the scripts that show the human where things
# stand: status-board.sh and team-report.sh. Their session reader is dev/lib/agent_sessions.py.
#
# Not run on its own. A script in this folder sources it and gets one function.
#
#   agent_sessions_conf PROG "MORE_VARS" "$@"
#       Find the board's config: --config FILE or --config=FILE among the arguments, else
#       STATUS_BOARD_CONF, else ${XDG_CONFIG_HOME:-~/.config}/agent-harness/board.conf. Source it
#       and export the BOARD_* variables below and MORE_VARS. A variable that is set in the
#       environment wins over the file. A named file that does not exist is a usage error
#       (exit 4, message "PROG: ..."); a missing default file is not. Also exports
#       STATUS_BOARD_SELF_ROOT, the repo this folder is in, which is the one project when
#       BOARD_PROJECTS is empty.
#
# The board's variables (dev/status-board.conf.example says what each is for):
#   BOARD_PROJECTS BOARD_SESSION_WINDOW_MIN BOARD_CONTEXT_BUDGET BOARD_TRANSCRIPTS_DIR
#   BOARD_SESSIONS_DIR BOARD_ATTENTION_FILE BOARD_PR_AUTHOR BOARD_GH_CACHE_SEC BOARD_HANDOFF_GLOB
#   BOARD_QUOTA_LOG BOARD_QUOTA_CRITICAL_HOURS BOARD_QUOTA_CRITICAL_PCT BOARD_QUOTA_RUNAWAY_X
#   BOARD_QUOTA_ALERT_FAST BOARD_CLIS BOARD_CODEX_DIR BOARD_CONTEXT_BUDGET_CODEX BOARD_AGY_DIR
#   BOARD_AGY_BIN BOARD_AGY_USAGE_SEC BOARD_CONTEXT_BUDGET_AGY
# and REPORT_NAMES_FILE, the file that gives sessions their names (see "session names" in
# agent_sessions.py).
#
# The registry and transcript formats are not a documented interface and may change: every
# field is read as optional.

BOARD_VARS="BOARD_PROJECTS BOARD_SESSION_WINDOW_MIN BOARD_CONTEXT_BUDGET BOARD_TRANSCRIPTS_DIR
BOARD_SESSIONS_DIR BOARD_ATTENTION_FILE BOARD_PR_AUTHOR BOARD_GH_CACHE_SEC BOARD_HANDOFF_GLOB
BOARD_QUOTA_LOG BOARD_QUOTA_CRITICAL_HOURS BOARD_QUOTA_CRITICAL_PCT BOARD_QUOTA_RUNAWAY_X
BOARD_QUOTA_ALERT_FAST BOARD_CLIS BOARD_CODEX_DIR BOARD_CONTEXT_BUDGET_CODEX BOARD_AGY_DIR
BOARD_AGY_BIN BOARD_AGY_USAGE_SEC BOARD_CONTEXT_BUDGET_AGY
REPORT_NAMES_FILE"

agent_sessions_conf() {
  prog=$1
  conf_vars="$BOARD_VARS $2"
  shift 2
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
    for v in $conf_vars; do eval "[ -z \"\${$v+x}\" ] || _env_$v=\$$v"; done
    # shellcheck disable=SC1090  # the config is the user's file
    . "$conf"
    for v in $conf_vars; do eval "[ -z \"\${_env_$v+x}\" ] || $v=\$_env_$v"; done
  elif [ "$named" -eq 1 ]; then
    echo "$prog: no config file at $conf" >&2
    exit 4
  fi
  for v in $conf_vars; do
    # shellcheck disable=SC2163  # exporting the variable that $v names is the point
    export "$v"
  done
  STATUS_BOARD_SELF_ROOT=$(cd "$(dirname "$0")/../.." && pwd)
  export STATUS_BOARD_SELF_ROOT
}
