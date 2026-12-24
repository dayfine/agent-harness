#!/bin/sh
# machine-watch.sh: who uses this machine's processor and memory, and what is wrong with it.
# No agent, no tokens: it reads the process table, the load, memory and disk, and the jobs log
# of heavy-run.sh. Rule: .agents/rules/machine-resources.md.
#
#   machine-watch.sh            one screen: load, memory and disk; processor and memory per agent
#                               session, and who is over budget; orphans; open heavy jobs; what is over a limit
#   machine-watch.sh --alert    for a scheduler: nothing on screen but what was sent. One push a
#                               day per finding through notify.sh beside this script. An orphan
#                               that heavy-run.sh started is stopped first (heavy-run.sh reap)
#                               and reported as done; any other orphan is only reported, with the
#                               command that stops it.
#   machine-watch.sh --enforce  for a scheduler: hold each session to its budget (below). One that is
#                               over its processor budget on two checks in a row has its busiest
#                               processes set to the lowest priority, until the rest fits; one that is
#                               over its memory budget on two checks is pushed to the human, once a
#                               day. The session is told by a notice (session-notices.sh). Nothing is
#                               ever stopped. May be given with --alert. Checks less than a minute
#                               apart count as one, and more than half an hour apart as unrelated.
#   machine-watch.sh --enforce --dry-run
#                               print what it would do if this were the second check; change nothing
#   --no-du                     do not measure the folders of MACHINE_DISK_BUDGETS
#
# An orphan is a process with no parent, started by an agent's shell (MACHINE_ORPHAN_PATTERNS) or
# by heavy-run.sh, and busy for a while.
#
# The session budget is a soft guard. Lowering a priority makes a process yield to others; it does
# not cap it, and an idle machine still gives it every core. It is one-way: only root can raise it
# again. A process belongs to the nearest session above it, else to the session its environment
# names in CLAUDE_CODE_SESSION_ID (only that id is read out; the rest is never printed or kept).
# Never lowered: a process of no session, the agent CLI's own process, and what matches
# MACHINE_EXEMPT_PATTERNS with everything it started.
#
# Settings, from the environment or the machine's config file
# (HEAVY_RUN_CONF, default ~/.config/agent-harness/machine.conf, assignments only):
#   MACHINE_ORPHAN_CPU       percent of one core an orphan must use to count (default 20)
#   MACHINE_ORPHAN_MINUTES   and for how long (default 10)
#   MACHINE_ORPHAN_PATTERNS  regex over the command line of a shell an agent started
#   MACHINE_LOAD_X           5-minute load, as a multiple of the cores, that is too much (default 1.5)
#   MACHINE_MEM_FREE_PCT     available memory under this percent is too little (default 5)
#   MACHINE_DISK_FREE_GB     free disk under this is too little (default 20)
#   MACHINE_SESSION_CPU      percent of one core a session may use at more than the lowest priority,
#                            exempt processes not counted (default a third of the cores; 0: none)
#   MACHINE_SESSION_MEM_GB   resident memory a session may hold (default a quarter; 0: none)
#   MACHINE_EXEMPT_PATTERNS  regex over a command line; replaces the default, which covers the
#                            gamepilot daemon, hub and programs, and scarce-run.sh
#   MACHINE_DISK_BUDGETS     one "FOLDER GIGABYTES" per line; sizes are measured at most hourly
#
# harness: reusable
set -eu
self=$0
while [ -L "$self" ]; do
  link=$(readlink "$self")
  case "$link" in /*) self=$link ;; *) self=$(dirname "$self")/$link ;; esac
done
case "${1:-}" in
  -h | --help) sed -n '2,/^# harness:/p' "$self" | sed -e 's/^# \{0,1\}//' -e '$d'; exit 0 ;;
esac
conf=${HEAVY_RUN_CONF:-${XDG_CONFIG_HOME:-$HOME/.config}/agent-harness/machine.conf}
if [ -f "$conf" ]; then
  set -a
  # shellcheck disable=SC1090  # the machine's own file
  . "$conf"
  set +a
fi
exec python3 -B "$(dirname "$self")/machine_watch.py" "$@"
