#!/bin/sh
# lane-run.sh: start an unattended run of another agent CLI, one run per plan at a time.
#
# Each model plan is reached only through its vendor's own CLI, with at most one unattended run
# per plan at a time (.agents/rules/lanes.md). An agent starts such a run only through this
# script, so that it is recorded, watched, stopped whole and reported to the human.
#
#   lane-run.sh run --cli NAME --task FILE [--timeout S] [--stall S] [--wait S] -- COMMAND [ARG...]
#       Take the single slot of plan NAME (codex, agy, ...), run COMMAND in its own process
#       group with its stdout and stderr passed through and also kept in a per-run log, record
#       the start and the end in the runs log, and stop the whole group when COMMAND ends, on
#       INT/TERM/HUP and after --timeout seconds. When the output has not grown for --stall
#       seconds, the human is told once (the run goes on). At the end the human is told how it
#       went: CLI, lane, task file, duration, exit code, and the usage summary when the last
#       lines of output hold one. FILE is the brief the run was given; it must exist.
#       COMMAND's environment has LANE_RUN_NOTICES, a file of the harness notices this CLI and
#       lane have not been given (session-notices.sh show), when there are any: a caller that
#       builds a prompt puts the file's lines in front of it. Unset when there are none.
#       Exit: COMMAND's own code; 124 on the time limit; 128+N on signal N; 3 when the slot did
#       not come free within --wait seconds; 4 on a usage error.
#   lane-run.sh list
#       The runs that are open: id, CLI, launcher pid and whether it lives, process group and
#       whether it lives, lane, task file.
#   lane-run.sh reap
#       For each open run whose launcher is gone: stop its process group, close it in the log
#       and tell the human. Free the slots of launchers that are gone. One line per run stopped.
#
# Settings, from the environment:
#   LANE_TIMEOUT       default time limit in seconds (default 0: none)
#   LANE_STALL         default seconds without output before the human is told (default 900;
#                      0: never)
#   LANE_WAIT          seconds to wait for the slot before giving up (default 0: give up at once)
#   LANE_RUN_USAGE_RE  extended regex of a usage summary line (default 'tokens? used|usage',
#                      case ignored), looked for in the last LANE_RUN_TAIL lines (default 20)
#   LANE_RUN_NOTIFY    the command that reaches the human, called with notify.sh's arguments
#                      (default: sh notify.sh beside this script; "true" for none)
#   LANE_RUN_STATE     folder of the runs log, the slots and the output logs
#                      (default ${XDG_STATE_HOME:-~/.local/state}/agent-harness/lanes)
#
# The runs log, $LANE_RUN_STATE/runs.tsv, one event per line:
#   time  event(open|close)  id  cli  launcher-pid  process-group  lane  task  note
# The lane is the git top-level folder and branch of the current folder, "folder@branch". The
# open note is the command line (cut short); the close note is "exit=N dur=Ns", then the
# reason it was stopped, "stalled" if it was, and "usage: <line>". A run's output is in
# $LANE_RUN_STATE/logs/<id>.log.
#
# harness: reusable
set -eu

TAB=$(printf '\t')
REFUSED_RC=3
USAGE_RC=4
HERE=$(cd "$(dirname "$0")" && pwd)

_die() { echo "lane-run: $1" >&2; exit "${2:-$USAGE_RC}"; }
_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
_clean() { printf '%s' "$1" | tr '\t\n\r' '   ' | cut -c "1-${2:-300}"; }
_is_number() { case "$1" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac; }

_load_conf() {
  LANE_TIMEOUT=${LANE_TIMEOUT:-0}
  LANE_STALL=${LANE_STALL:-900}
  LANE_WAIT=${LANE_WAIT:-0}
  LANE_RUN_USAGE_RE=${LANE_RUN_USAGE_RE:-'tokens? used|usage'}
  LANE_RUN_TAIL=${LANE_RUN_TAIL:-20}
  LANE_RUN_NOTIFY=${LANE_RUN_NOTIFY:-}
  LANE_RUN_STATE=${LANE_RUN_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-harness/lanes}
  for v in "$LANE_TIMEOUT" "$LANE_STALL" "$LANE_WAIT" "$LANE_RUN_TAIL"; do
    _is_number "$v" || _die "LANE_TIMEOUT, LANE_STALL, LANE_WAIT and LANE_RUN_TAIL must be whole numbers"
  done
  RUNS=$LANE_RUN_STATE/runs.tsv
  mkdir -p "$LANE_RUN_STATE/slots" "$LANE_RUN_STATE/logs" 2>/dev/null || _die "cannot create $LANE_RUN_STATE" 1
}

_append() { # event id cli launcher-pid group lane task note
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(_now)" "$@" >> "$RUNS" || _die "cannot append to $RUNS" 1
}

# The human is told through notify.sh. Its output goes to a log of its own, so the run's
# stdout stays the command's, and its failure never changes the run's exit code.
_notify() {
  if [ -n "$LANE_RUN_NOTIFY" ]; then
    sh -c "$LANE_RUN_NOTIFY \"\$@\"" notify "$@" >> "$LANE_RUN_STATE/notify.log" 2>&1 || true
  else
    sh "$HERE/notify.sh" "$@" >> "$LANE_RUN_STATE/notify.log" 2>&1 || true
  fi
}

_lane() {
  top=$(git rev-parse --show-toplevel 2>/dev/null || true)
  if [ -n "$top" ]; then
    printf '%s@%s' "$top" "$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')"
  else
    printf '%s' "$PWD"
  fi
}

# The lane in a push: the folder's name and the branch.
_where() { printf '%s' "$(basename "${LANE%@*}")"; case "$LANE" in *@*) printf '@%s' "${LANE##*@}" ;; esac; }

_dur() { # seconds -> 1h02m, 3m05s, 9s
  if [ "$1" -ge 3600 ]; then printf '%dh%02dm' $(($1 / 3600)) $(($1 % 3600 / 60))
  elif [ "$1" -ge 60 ]; then printf '%dm%02ds' $(($1 / 60)) $(($1 % 60))
  else printf '%ds' "$1"; fi
}

# The slot of a plan is a folder; making it is the claim. One whose launcher is gone is taken
# over. Two launchers that find the same dead holder at the same moment can both take it over;
# the window is a few milliseconds and only after a launcher was killed hard.
_take_slot() {
  d=$LANE_RUN_STATE/slots/$1
  while :; do
    if mkdir "$d" 2>/dev/null; then
      echo $$ > "$d/pid"
      SLOT=$d
      return 0
    fi
    holder=$(cat "$d/pid" 2>/dev/null || echo "")
    if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then
      rm -rf "$d"
      continue
    fi
    return 1
  done
}

_free_slot() {
  [ -z "${SLOT:-}" ] || rm -rf "$SLOT"
  SLOT=
}

_group_alive() { [ "$1" -gt 1 ] 2>/dev/null && kill -s 0 -- "-$1" 2>/dev/null; }

# Stop a process group: TERM, a few seconds, then KILL.
# `kill -s SIG -- -GROUP` is the one spelling that every sh takes for a group.
_stop_group() {
  _group_alive "$1" || return 0
  kill -s TERM -- "-$1" 2>/dev/null || true
  i=0
  while _group_alive "$1" && [ "$i" -lt 5 ]; do i=$((i + 1)); sleep 1; done
  ! _group_alive "$1" || kill -s KILL -- "-$1" 2>/dev/null || true
}

_stop_child() {
  [ -n "${CHILD:-}" ] || return 0
  if [ "${GROUP:-0}" -gt 1 ]; then
    _stop_group "$GROUP"
  else
    kill "$CHILD" 2>/dev/null || true
  fi
}

# The tees end when the last writer of their pipe is gone; give them a moment, then stop them.
_stop_tees() {
  for p in ${TEES:-}; do
    i=0
    while kill -0 "$p" 2>/dev/null && [ "$i" -lt 3 ]; do i=$((i + 1)); sleep 1; done
    kill "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
  done
  TEES=
  [ -z "${FIFOS:-}" ] || rm -rf "$FIFOS"
  FIFOS=
}

# The last usage line in the run's output, if any.
_usage_line() {
  [ -f "$LOG" ] || return 0
  tail -n "$LANE_RUN_TAIL" "$LOG" 2>/dev/null | grep -Ei -- "$LANE_RUN_USAGE_RE" 2>/dev/null | tail -n 1 || true
}

_finish() {
  _stop_child
  _stop_tees
  if [ -n "${ID:-}" ] && [ -z "${CLOSED:-}" ]; then
    CLOSED=1
    secs=$(($(date +%s) - T0))
    usage=$(_clean "$(_usage_line)" 200)
    note="exit=${RC:-1} dur=${secs}s${WHY:+ $WHY}${STALLED:+ stalled}${usage:+ usage: $usage}"
    _append close "$ID" "$CLI" "$$" "${GROUP:-0}" "$LANE" "$TASK" "$(_clean "$note" 400)" || true
    kind=done; how=done
    [ "${RC:-1}" -eq 0 ] || { kind=needs-you; how="failed${WHY:+ ($WHY)}"; }
    text="$CLI run $how: $(_where) · task $(basename "$TASK") · $(_dur "$secs") · exit ${RC:-1}${usage:+ · $usage}"
    _notify send --kind "$kind" --key "lane-run:$ID" "$text"
    [ -z "${STALLED:-}" ] || _notify resolve --key "lane-run:$ID:stall" --note "run ended"
  fi
  _free_slot
}

_cmd_run() {
  CLI=; TASK=; timeout=; stall=; wait_s=
  while [ $# -gt 0 ]; do
    case "$1" in
      --cli) [ $# -ge 2 ] || _die "--cli needs a value"; CLI=$2; shift 2 ;;
      --task) [ $# -ge 2 ] || _die "--task needs a value"; TASK=$2; shift 2 ;;
      --timeout) [ $# -ge 2 ] || _die "--timeout needs a value"; timeout=$2; shift 2 ;;
      --stall) [ $# -ge 2 ] || _die "--stall needs a value"; stall=$2; shift 2 ;;
      --wait) [ $# -ge 2 ] || _die "--wait needs a value"; wait_s=$2; shift 2 ;;
      --) shift; break ;;
      *) _die "run: unknown option $1 (the command goes after --)" ;;
    esac
  done
  [ $# -gt 0 ] || _die "run: the command goes after --"
  case "$CLI" in
    '') _die "run: --cli NAME is needed (the plan's CLI: codex, agy, ...)" ;;
    *[!A-Za-z0-9._-]* | .*) _die "run: --cli takes letters, digits, '.', '_' and '-' only" ;;
  esac
  [ -n "$TASK" ] || _die "run: --task FILE is needed (the brief the run was given)"
  [ -f "$TASK" ] || _die "run: the task file $TASK does not exist"
  TASK=$(cd "$(dirname "$TASK")" && pwd)/$(basename "$TASK")
  _load_conf
  timeout=${timeout:-$LANE_TIMEOUT}
  stall=${stall:-$LANE_STALL}
  wait_s=${wait_s:-$LANE_WAIT}
  _is_number "$timeout" && _is_number "$stall" && _is_number "$wait_s" ||
    _die "--timeout, --stall and --wait take whole seconds"

  SLOT=; CHILD=; GROUP=0; ID=; CLOSED=; RC=1; WHY=; SIG=; STALLED=; TEES=; FIFOS=; T0=$(date +%s)
  waited=0
  until _take_slot "$CLI"; do
    if [ "$waited" -ge "$wait_s" ]; then
      holder=$(cat "$LANE_RUN_STATE/slots/$CLI/pid" 2>/dev/null || echo "?")
      echo "lane-run: REFUSED: the $CLI plan already has an unattended run (launcher $holder). Fix: wait for it (lane-run.sh list), or raise --wait" >&2
      exit "$REFUSED_RC"
    fi
    waited=$((waited + 1))
    sleep 1
  done
  trap _finish EXIT
  trap 'SIG=2' INT
  trap 'SIG=15' TERM
  trap 'SIG=1' HUP

  ID="$(date -u +%Y%m%dT%H%M%SZ)-$CLI-$$"
  LANE=$(_clean "$(_lane)")
  LOG=$LANE_RUN_STATE/logs/$ID.log
  : > "$LOG"
  # What changed since this lane's last run (session-notices.sh): the command finds it in the
  # file LANE_RUN_NOTICES names, to put in front of its prompt. Unset when there is nothing.
  unset LANE_RUN_NOTICES
  if [ -f "$HERE/session-notices.sh" ]; then
    NOTICES=$LANE_RUN_STATE/logs/$ID.notices
    sh "$HERE/session-notices.sh" show --as "lane-$CLI-$LANE" > "$NOTICES" 2>/dev/null || true
    if [ -s "$NOTICES" ]; then LANE_RUN_NOTICES=$NOTICES; export LANE_RUN_NOTICES; else rm -f "$NOTICES"; fi
  fi
  # The command's stdout and stderr each go through a tee into the one log, and on to this
  # script's own stdout and stderr, so a caller's redirections see what they saw before.
  FIFOS=$LANE_RUN_STATE/logs/$ID.pipes
  mkdir "$FIFOS" && mkfifo "$FIFOS/out" "$FIFOS/err" || _die "cannot make pipes in $FIFOS" 1
  tee -a "$LOG" < "$FIFOS/out" &
  TEES=$!
  tee -a "$LOG" < "$FIFOS/err" >&2 &
  TEES="$TEES $!"
  # A group of its own, so that the whole run can be stopped. Job control does not give one in
  # every shell when there is no terminal, so the command is started as a session leader: its
  # group is then its own pid, also after it has ended and left others behind in the group.
  if command -v python3 > /dev/null 2>&1; then
    python3 -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' "$@" \
      < /dev/null > "$FIFOS/out" 2> "$FIFOS/err" &
    CHILD=$!
    GROUP=$CHILD
  else
    set -m 2>/dev/null || true
    "$@" < /dev/null > "$FIFOS/out" 2> "$FIFOS/err" &
    CHILD=$!
    set +m 2>/dev/null || true
    GROUP=$(ps -o pgid= -p "$CHILD" 2>/dev/null | tr -d ' ' || echo 0)
    [ "$GROUP" = "$CHILD" ] || GROUP=0
  fi
  _append open "$ID" "$CLI" "$$" "$GROUP" "$LANE" "$(_clean "$TASK")" "$(_clean "$*" 200)"

  ran=0; quiet=0; size=0
  while [ -z "$SIG" ] && kill -0 "$CHILD" 2>/dev/null; do
    if [ "$timeout" -gt 0 ] && [ "$ran" -ge "$timeout" ]; then
      WHY="timeout=${timeout}s"
      break
    fi
    now_size=$(wc -c < "$LOG" 2>/dev/null | tr -d ' ' || echo 0)
    if [ "$now_size" != "$size" ]; then size=$now_size; quiet=0; else quiet=$((quiet + 1)); fi
    if [ "$stall" -gt 0 ] && [ "$quiet" -ge "$stall" ] && [ -z "$STALLED" ]; then
      STALLED=1
      echo "lane-run: no output from the $CLI run for ${stall}s; it goes on" >&2
      _notify send --kind needs-you --key "lane-run:$ID:stall" \
        "$CLI run quiet for $(_dur "$stall"): $(_where) · task $(basename "$TASK") · lane-run.sh list"
    fi
    ran=$((ran + 1))
    sleep 1
  done
  set +e
  if [ -n "$SIG" ]; then
    _stop_child; wait "$CHILD" 2>/dev/null; RC=$((128 + SIG)); WHY="signal=$SIG"
  elif [ -n "$WHY" ]; then
    _stop_child; wait "$CHILD" 2>/dev/null; RC=124
  else
    wait "$CHILD" 2>/dev/null; RC=$?
  fi
  set -e
  exit "$RC"
}

# The open runs, one per line: id, cli, launcher pid, group, lane, task.
_open_runs() {
  [ -f "$RUNS" ] || return 0
  awk -F'\t' '
    $2 == "open" { order[++n] = $3; cli[$3] = $4; lpid[$3] = $5; grp[$3] = $6; lane[$3] = $7; task[$3] = $8 }
    $2 == "close" { closed[$3] = 1 }
    END { for (i = 1; i <= n; i++) { id = order[i]; if (!(id in closed)) printf "%s\t%s\t%s\t%s\t%s\t%s\n", id, cli[id], lpid[id], grp[id], lane[id], task[id] } }
  ' "$RUNS"
}

_cmd_list() {
  _load_conf
  _open_runs | while IFS="$TAB" read -r id cli lpid grp lane task; do
    l=gone; kill -0 "$lpid" 2>/dev/null && l=alive
    g=gone; _group_alive "$grp" && g=alive
    printf '%s\t%s\tlauncher %s %s\tgroup %s %s\t%s\t%s\n' "$id" "$cli" "$lpid" "$l" "$grp" "$g" "$lane" "$task"
  done
}

_cmd_reap() {
  _load_conf
  _open_runs | while IFS="$TAB" read -r id cli lpid grp lane task; do
    kill -0 "$lpid" 2>/dev/null && continue
    was=gone
    if _group_alive "$grp"; then
      _stop_group "$grp"
      was=stopped
      echo "lane-run: reaped $id ($cli, group $grp, lane $lane): its launcher $lpid was gone"
    fi
    _append close "$id" "$cli" "$lpid" "$grp" "$lane" "$task" "reaped: launcher gone, group $was"
    rm -rf "$LANE_RUN_STATE/logs/$id.pipes"
    _notify send --kind needs-you --key "lane-run:$id" \
      "$cli run lost its launcher; reaped (group $was): $(LANE=$lane _where) · task $(basename "$task")"
  done
  for d in "$LANE_RUN_STATE"/slots/*; do
    [ -d "$d" ] || continue
    holder=$(cat "$d/pid" 2>/dev/null || echo "")
    if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then rm -rf "$d"; fi
  done
}

case "${1:-}" in
  run) shift; _cmd_run "$@" ;;
  list) shift; _cmd_list ;;
  reap) shift; _cmd_reap ;;
  -h | --help | help) sed -n '2,/^# harness:/p' "$0" | sed -e 's/^# \{0,1\}//' -e '$d'; exit 0 ;;
  '') _die "a command is needed: run, list or reap" ;;
  *) _die "unknown command: $1" ;;
esac
