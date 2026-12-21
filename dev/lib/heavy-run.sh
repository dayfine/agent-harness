#!/bin/sh
# heavy-run.sh: start a heavy job so that it cannot outlive its launcher or crowd the machine.
#
# A heavy job is anything meant to use several cores or to outlive the command that started it:
# a load or stress test, a long build, a batch over many files. An agent starts one only through
# this script (.agents/rules/machine-resources.md). Hand runs by the human need not.
#
#   heavy-run.sh run [--name N] [--timeout S] [--wait S] -- COMMAND [ARG...]
#       Take a slot, run COMMAND at low priority in its own process group, record it in the
#       jobs log, and stop the whole group when COMMAND ends, on INT/TERM/HUP, and after
#       --timeout seconds. Exit: COMMAND's own code; 124 on the time limit; 3 when no slot
#       came free within --wait seconds; 4 on a usage error.
#   heavy-run.sh list
#       The jobs that are open: id, launcher pid and whether it lives, process group and
#       whether it lives, name, folder.
#   heavy-run.sh reap
#       For each open job whose launcher is gone: stop its process group and close it in the
#       log. Free the slots of launchers that are gone. Prints one line per job stopped.
#
# Settings, from the environment or from the machine's config file
# (HEAVY_RUN_CONF, default ~/.config/agent-harness/machine.conf, assignments only):
#   HEAVY_SLOTS      jobs that may run at once (default: half the cores, at least 1)
#   HEAVY_NICE       priority the job runs at (default 10; 19 is the lowest)
#   HEAVY_WAIT       seconds to wait for a slot before giving up (default 600; 0 gives up at once)
#   HEAVY_TIMEOUT    default time limit in seconds (default 0: none)
#   HEAVY_YIELD_CMD  a command that exits 0 while something that outranks background load is
#                    running (a scarce run on real hardware). While it does, the job starts at
#                    priority 19.
#   HEAVY_STATE      folder of the jobs log and the slots
#                    (default ~/.local/state/agent-harness/heavy)
#
# The jobs log, $HEAVY_STATE/jobs.tsv, one event per line:
#   time  event(open|close)  id  launcher-pid  process-group  name  folder  agent  note
#
# harness: reusable
set -eu

TAB=$(printf '\t')
REFUSED_RC=3
USAGE_RC=4

_die() { echo "heavy-run: $1" >&2; exit "${2:-$USAGE_RC}"; }
_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
_clean() { printf '%s' "$1" | tr '\t\n\r' '   '; }
_is_number() { case "$1" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac; }

_load_conf() {
  conf=${HEAVY_RUN_CONF:-${XDG_CONFIG_HOME:-$HOME/.config}/agent-harness/machine.conf}
  if [ -f "$conf" ]; then
    # shellcheck disable=SC1090  # the machine's own file
    . "$conf"
  fi
  cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)
  _is_number "$cores" || cores=2
  half=$((cores / 2)); [ "$half" -ge 1 ] || half=1
  HEAVY_SLOTS=${HEAVY_SLOTS:-$half}
  HEAVY_NICE=${HEAVY_NICE:-10}
  HEAVY_WAIT=${HEAVY_WAIT:-600}
  HEAVY_TIMEOUT=${HEAVY_TIMEOUT:-0}
  HEAVY_YIELD_CMD=${HEAVY_YIELD_CMD:-}
  HEAVY_STATE=${HEAVY_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-harness/heavy}
  for v in "$HEAVY_SLOTS" "$HEAVY_NICE" "$HEAVY_WAIT" "$HEAVY_TIMEOUT"; do
    _is_number "$v" || _die "HEAVY_SLOTS, HEAVY_NICE, HEAVY_WAIT and HEAVY_TIMEOUT must be whole numbers"
  done
  [ "$HEAVY_SLOTS" -ge 1 ] || _die "HEAVY_SLOTS must be 1 or more"
  JOBS=$HEAVY_STATE/jobs.tsv
  mkdir -p "$HEAVY_STATE/slots" 2>/dev/null || _die "cannot create $HEAVY_STATE" 1
}

_append() { # event id launcher-pid group name folder agent note
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(_now)" "$@" >> "$JOBS" || _die "cannot append to $JOBS" 1
}

# A slot is a folder; making it is the claim. One whose launcher is gone is taken over.
_take_slot() {
  n=1
  while [ "$n" -le "$HEAVY_SLOTS" ]; do
    d=$HEAVY_STATE/slots/$n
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
    n=$((n + 1))
  done
  return 1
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

_finish() {
  _stop_child
  if [ -n "${ID:-}" ] && [ -z "${CLOSED:-}" ]; then
    CLOSED=1
    _append close "$ID" "$$" "${GROUP:-0}" "" "" "" "exit=${RC:-1}${WHY:+ $WHY}" || true
  fi
  _free_slot
}

_cmd_run() {
  name=; timeout=; wait_s=
  while [ $# -gt 0 ]; do
    case "$1" in
      --name) [ $# -ge 2 ] || _die "--name needs a value"; name=$2; shift 2 ;;
      --timeout) [ $# -ge 2 ] || _die "--timeout needs a value"; timeout=$2; shift 2 ;;
      --wait) [ $# -ge 2 ] || _die "--wait needs a value"; wait_s=$2; shift 2 ;;
      --) shift; break ;;
      *) _die "run: unknown option $1 (the command goes after --)" ;;
    esac
  done
  [ $# -gt 0 ] || _die "run: the command goes after --"
  _load_conf
  timeout=${timeout:-$HEAVY_TIMEOUT}
  wait_s=${wait_s:-$HEAVY_WAIT}
  _is_number "$timeout" && _is_number "$wait_s" || _die "--timeout and --wait take whole seconds"

  SLOT=; CHILD=; GROUP=0; ID=; CLOSED=; RC=1; WHY=; SIG=
  waited=0
  until _take_slot; do
    if [ "$waited" -ge "$wait_s" ]; then
      echo "heavy-run: REFUSED: all $HEAVY_SLOTS heavy-job slot(s) are taken. Fix: wait for one (heavy-run.sh list), or raise --wait" >&2
      exit "$REFUSED_RC"
    fi
    waited=$((waited + 1))
    sleep 1
  done
  trap _finish EXIT
  trap 'SIG=2' INT
  trap 'SIG=15' TERM
  trap 'SIG=1' HUP

  nice_at=$HEAVY_NICE
  if [ -n "$HEAVY_YIELD_CMD" ] && sh -c "$HEAVY_YIELD_CMD" > /dev/null 2>&1; then
    nice_at=19
    echo "heavy-run: something that outranks background load is running: starting at priority 19" >&2
  fi
  ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
  # A group of its own, so that the whole job can be stopped. Job control does not give one in
  # every shell when there is no terminal, so the command is started as a session leader: its
  # group is then its own pid, also after it has ended and left others behind in the group.
  if command -v python3 > /dev/null 2>&1; then
    python3 -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' nice -n "$nice_at" "$@" &
    CHILD=$!
    GROUP=$CHILD
  else
    set -m 2>/dev/null || true
    nice -n "$nice_at" "$@" &
    CHILD=$!
    set +m 2>/dev/null || true
    GROUP=$(ps -o pgid= -p "$CHILD" 2>/dev/null | tr -d ' ' || echo 0)
    [ "$GROUP" = "$CHILD" ] || GROUP=0
  fi
  agent=${HEAVY_AGENT:-${CLAUDE_CODE_SESSION_ID:-${CLAUDE_SESSION_ID:-}}}
  _append open "$ID" "$$" "$GROUP" "$(_clean "${name:-$1}")" "$(_clean "$PWD")" "$(_clean "$agent")" "$(_clean "$*")"

  ran=0
  while [ -z "$SIG" ] && kill -0 "$CHILD" 2>/dev/null; do
    if [ "$timeout" -gt 0 ] && [ "$ran" -ge "$timeout" ]; then
      WHY="timeout=${timeout}s"
      break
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

# The open jobs, one per line: id, launcher pid, group, name, folder.
_open_jobs() {
  [ -f "$JOBS" ] || return 0
  awk -F'\t' '
    $2 == "open" { order[++n] = $3; lpid[$3] = $4; grp[$3] = $5; name[$3] = $6; dir[$3] = $7 }
    $2 == "close" { closed[$3] = 1 }
    END { for (i = 1; i <= n; i++) { id = order[i]; if (!(id in closed)) printf "%s\t%s\t%s\t%s\t%s\n", id, lpid[id], grp[id], name[id], dir[id] } }
  ' "$JOBS"
}

_cmd_list() {
  _load_conf
  _open_jobs | while IFS="$TAB" read -r id lpid grp name dir; do
    l=gone; kill -0 "$lpid" 2>/dev/null && l=alive
    g=gone; _group_alive "$grp" && g=alive
    printf '%s\tlauncher %s %s\tgroup %s %s\t%s\t%s\n' "$id" "$lpid" "$l" "$grp" "$g" "$name" "$dir"
  done
}

_cmd_reap() {
  _load_conf
  _open_jobs | while IFS="$TAB" read -r id lpid grp name dir; do
    kill -0 "$lpid" 2>/dev/null && continue
    was=gone
    if _group_alive "$grp"; then
      _stop_group "$grp"
      was=stopped
      echo "heavy-run: reaped $id ($name, group $grp, from $dir): its launcher $lpid was gone"
    fi
    _append close "$id" "$lpid" "$grp" "" "" "" "reaped: launcher gone, group $was"
  done
  for d in "$HEAVY_STATE"/slots/*; do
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
