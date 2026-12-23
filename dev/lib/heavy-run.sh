#!/bin/sh
# heavy-run.sh: start a heavy job so that it cannot outlive its launcher or crowd the machine.
#
# A heavy job is anything meant to use several cores or to outlive the command that started it:
# a load or stress test, a long build, a batch over many files. An agent starts one only through
# this script (.agents/rules/machine-resources.md). Hand runs by the human need not.
#
#   heavy-run.sh run [--name N] [--cores N] [--mem GB] [--timeout S] [--wait S] -- COMMAND [ARG...]
#       Take a slot and N cores (default 1), run COMMAND at low priority in its own process group, record it in the
#       jobs log, and stop the whole group when COMMAND ends, on INT/TERM/HUP, and after
#       --timeout seconds. Exit: COMMAND's own code; 124 on the time limit; 3 when there
#       was no room within --wait seconds; 4 on a usage error.
#       --cores is what the job is counted as: against HEAVY_CORES for the machine and
#       HEAVY_SESSION_CORES for the agent session that starts it. The job is told, through
#       HEAVY_JOB_CORES and the variables thread pools read (OMP_NUM_THREADS, PYTHON_CPU_COUNT,
#       GOMAXPROCS and the like; one already set is kept). Nothing makes a job obey: a command
#       with its own -j needs the same number there.
#       --mem is the memory the job needs, in whole gigabytes. It starts only when that much is
#       available above HEAVY_MEM_FLOOR_GB, and when the session's open jobs do not declare more
#       than MACHINE_SESSION_MEM_GB together. It is checked once and is no cap; two jobs that
#       start together can both be let in before either has taken its memory.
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
#   HEAVY_CORES      cores the jobs may be counted as together (default: three quarters of the
#                    cores, and no less than HEAVY_SLOTS)
#   HEAVY_SESSION_CORES  the same for the jobs of one agent session (default: a third of the
#                    cores, at least 1). A job no session starts has only the machine's limit
#   HEAVY_MEM_FLOOR_GB   memory --mem leaves available (default 2)
#   MACHINE_SESSION_MEM_GB  see machine-watch.sh (default: a quarter of memory; 0: no limit)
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
self=$0
while [ -L "$self" ]; do
  link=$(readlink "$self")
  case "$link" in /*) self=$link ;; *) self=$(dirname "$self")/$link ;; esac
done
HERE=$(cd "$(dirname "$self")" && pwd)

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
  most=$((cores * 3 / 4)); [ "$most" -ge "$HEAVY_SLOTS" ] 2>/dev/null || most=$HEAVY_SLOTS
  third=$((cores / 3)); [ "$third" -ge 1 ] || third=1
  HEAVY_CORES=${HEAVY_CORES:-$most}
  HEAVY_SESSION_CORES=${HEAVY_SESSION_CORES:-$third}
  HEAVY_MEM_FLOOR_GB=${HEAVY_MEM_FLOOR_GB:-2}
  for v in "$HEAVY_SLOTS" "$HEAVY_NICE" "$HEAVY_WAIT" "$HEAVY_TIMEOUT" "$HEAVY_CORES" "$HEAVY_SESSION_CORES" "$HEAVY_MEM_FLOOR_GB"; do
    _is_number "$v" || _die "HEAVY_SLOTS, HEAVY_CORES, HEAVY_SESSION_CORES, HEAVY_MEM_FLOOR_GB, HEAVY_NICE, HEAVY_WAIT and HEAVY_TIMEOUT must be whole numbers"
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
      printf '%s\t%s\t%s\n' "$JOB_CORES" "$JOB_MEM" "$AGENT" > "$d/share"
      SLOT=$d
      _fits && return 0
      _free_slot
      return 1
    fi
    holder=$(cat "$d/pid" 2>/dev/null || echo "")
    if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then
      rm -rf "$d"
      continue
    fi
    n=$((n + 1))
  done
  NO_ROOM="all $HEAVY_SLOTS heavy-job slot(s) are taken"
  return 1
}

# Whether the job fits beside the others. Its own slot is already written, so of two jobs that
# start at the same moment at least one sees both; both may then step back and try again.
_fits() {
  totals=$(for d in "$HEAVY_STATE"/slots/*; do
    holder=$(cat "$d/pid" 2>/dev/null || echo "")
    [ -z "$holder" ] || kill -0 "$holder" 2>/dev/null || continue
    cat "$d/share" 2>/dev/null || echo 1
  done | awk -F'\t' -v me="$AGENT" '{ all += $1; if (me != "" && $3 == me) { mine += $1; mem += $2 } } END { print all + 0, mine + 0, mem + 0 }')
  # shellcheck disable=SC2086  # three numbers
  set -- $totals
  if [ "$1" -gt "$HEAVY_CORES" ]; then
    NO_ROOM="$JOB_CORES core(s) asked for, $(($1 - JOB_CORES)) of the machine's $HEAVY_CORES are taken"
  elif [ -n "$AGENT" ] && [ "$2" -gt "$HEAVY_SESSION_CORES" ]; then
    NO_ROOM="$JOB_CORES core(s) asked for, this session has $(($2 - JOB_CORES)) of its $HEAVY_SESSION_CORES"
  elif [ "$JOB_MEM" -gt 0 ]; then
    _memory_fits "$3"
    return
  else
    return 0
  fi
  return 1
}

# Whether the declared memory fits; $1 is what the session's jobs declare, this one included.
_memory_fits() {
  read -r free_gb quarter_gb << EOF
$(python3 -B -c '
import sys
sys.path.insert(0, sys.argv[1])
import machine_watch
total, available = machine_watch.memory()
print(int(available // 1e9), int(total // 4e9))' "$HERE" 2>/dev/null || echo "- -")
EOF
  free_gb=${HEAVY_MEM_FREE_GB:-$free_gb}
  if ! _is_number "$free_gb"; then
    echo "heavy-run: free memory cannot be read here: --mem is not checked" >&2
    return 0
  fi
  share=${MACHINE_SESSION_MEM_GB:-$quarter_gb}
  share=${share%%.*}
  if [ -n "$AGENT" ] && _is_number "$share" && [ "$share" -gt 0 ] && [ "$1" -gt "$share" ]; then
    NO_ROOM="$JOB_MEM GB asked for, this session's jobs declare $(($1 - JOB_MEM)) of its $share GB"
    return 1
  fi
  [ "$((JOB_MEM + HEAVY_MEM_FLOOR_GB))" -gt "$free_gb" ] || return 0
  NO_ROOM="$JOB_MEM GB asked for, $free_gb GB available and $HEAVY_MEM_FLOOR_GB GB of it kept free"
  return 1
}

# Tell the job its share: a variable already set is the caller's choice.
_export_share() {
  HEAVY_JOB_CORES=$JOB_CORES
  export HEAVY_JOB_CORES
  for v in OMP_NUM_THREADS OPENBLAS_NUM_THREADS MKL_NUM_THREADS VECLIB_MAXIMUM_THREADS NUMEXPR_NUM_THREADS \
    RAYON_NUM_THREADS GOMAXPROCS PYTHON_CPU_COUNT CARGO_BUILD_JOBS CMAKE_BUILD_PARALLEL_LEVEL; do
    eval "[ -n \"\${$v:-}\" ] || { $v=$JOB_CORES; export $v; }"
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

_finish() {
  _stop_child
  if [ -n "${ID:-}" ] && [ -z "${CLOSED:-}" ]; then
    CLOSED=1
    _append close "$ID" "$$" "${GROUP:-0}" "" "" "" "exit=${RC:-1}${WHY:+ $WHY}" || true
  fi
  _free_slot
}

_cmd_run() {
  name=; timeout=; wait_s=; JOB_CORES=1; JOB_MEM=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --name) [ $# -ge 2 ] || _die "--name needs a value"; name=$2; shift 2 ;;
      --cores) [ $# -ge 2 ] || _die "--cores needs a value"; JOB_CORES=$2; shift 2 ;;
      --mem) [ $# -ge 2 ] || _die "--mem needs a value"; JOB_MEM=$2; shift 2 ;;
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
  _is_number "$JOB_CORES" && [ "$JOB_CORES" -ge 1 ] || _die "--cores takes a whole number, 1 or more"
  _is_number "$JOB_MEM" || _die "--mem takes whole gigabytes"
  AGENT=$(_clean "${HEAVY_AGENT:-${CLAUDE_CODE_SESSION_ID:-${CLAUDE_SESSION_ID:-}}}")
  limit=$HEAVY_CORES
  if [ -n "$AGENT" ] && [ "$HEAVY_SESSION_CORES" -lt "$limit" ]; then limit=$HEAVY_SESSION_CORES; fi
  if [ "$JOB_CORES" -gt "$limit" ]; then
    echo "heavy-run: REFUSED: --cores $JOB_CORES is more than the $limit it may ever have. Fix: run it with fewer" >&2
    exit "$REFUSED_RC"
  fi

  SLOT=; CHILD=; GROUP=0; ID=; CLOSED=; RC=1; WHY=; SIG=
  waited=0
  until _take_slot; do
    if [ "$waited" -ge "$wait_s" ]; then
      echo "heavy-run: REFUSED: $NO_ROOM. Fix: wait for a job to end (heavy-run.sh list), raise --wait, or ask for less" >&2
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
  _export_share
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
  _append open "$ID" "$$" "$GROUP" "$(_clean "${name:-$1}")" "$(_clean "$PWD")" "$AGENT" "$(_clean "$*")"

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
