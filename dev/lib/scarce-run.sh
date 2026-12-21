#!/bin/sh
# harness: reusable
# scarce-run.sh — ledger, gate and watched run for a scarce verifier.
#
# A scarce verifier is an acceptance check whose runs are the limiting
# resource, for example one serial, real-time device. This script records
# every run of it in an append-only ledger, refuses a launch the ledger says
# should not happen, and waits on an allowed run so that the agent reads a
# short verdict instead of the raw output. Rules: .agents/rules/scarce-runs.md.
#
# usage:
#   scarce-run.sh run    --target T [--target T2 ...] --kind K [--resource R]
#                        [--question Q --prediction P --change C] [--measure N]
#                        -- CMD ARGS...
#   scarce-run.sh check  --target T ... --kind K [--resource R] [--question Q ...]
#   scarce-run.sh open   (the options of check)          prints the launch id
#   scarce-run.sh trial  ID --target T --result pass|fail|aborted
#                        [--at STEP] [--measure N] [--note TEXT]
#   scarce-run.sh close  ID [--exit N]
#   scarce-run.sh amend  ID --target T --measure N [--note TEXT]
#   scarce-run.sh replan --target T --approach split|cheaper-tier|hand-demo|other
#                        --note TEXT
#   scarce-run.sh unpark --target T --note TEXT          needs SCARCE_RUN_HUMAN=1
#   scarce-run.sh tier   --target T --tier NAME --result pass|fail [--case TEXT]
#                        [--note TEXT]
#   scarce-run.sh tier   --target T --tier NAME --trust --note TEXT
#                                                        needs SCARCE_RUN_HUMAN=1
#   scarce-run.sh status [--target T]
#   scarce-run.sh verify [--resource R] [--command NAME]
#   scarce-run.sh shims  --dir DIR
#   K is probe, baseline, verification or recording. -h or --help prints this.
#
# A launch is one command an agent starts; it may produce several trials (runs
# of the verifier). A target is the thing verified. A resource is the device a
# launch occupies (default name: default).
#
#   run     checks the gate, runs CMD with its output going to a log file only,
#           records each trial and prints a verdict of about 12 lines: the
#           launch id, the trials, each target's state with the command to run
#           next, and the log path. Start it as a background task and read
#           only the verdict. CMD sees SCARCE_RUN_ID, SCARCE_TARGETS, SCARCE_LOG.
#   check   is the gate alone.
#   open, trial, close are the steps of run as separate commands, for a project
#           script that cannot wrap its command. close on a launch with no
#           trial records one per target from --exit, or as aborted (note
#           exit=-1) when --exit is missing.
#   amend   adds a graded number to a launch afterwards.
#   replan  records a different approach (--note of 20 characters or more) and
#           clears a streak stop. Refused once the re-plans are used up.
#   unpark  is the human's decision.
#   tier    records what a cheaper tier (a simulator, a replay, a unit test)
#           said about a case of the target. It is never refused. --trust is
#           the human's decision to trust an untrusted tier again.
#   verify  is the check at the resource, for any agent CLI: exit 0 only when
#           SCARCE_RUN_ID (which run gives the command it starts) names a
#           launch in the ledger that is open and on resource R, or with
#           SCARCE_RUN_HUMAN=1. Otherwise it prints the refusal and the fix
#           and exits 3. It prints nothing when it allows. A project's runner
#           calls it before it touches the resource; --command names the
#           command in the refusal. It trusts the environment, so it stops
#           mistakes and skipped rules, not a forged launch id.
#   shims   writes DIR/NAME for each SCARCE_GUARD_COMMANDS line: a small sh
#           script that calls verify for the line's resource and, when
#           allowed, runs the real NAME, the first one on PATH that is not a
#           shim. Put DIR first on PATH. Run it again after a change to the
#           list: it rewrites its own shims, removes the ones no longer
#           listed, and never overwrites a file in DIR that it did not write
#           (exit 1 when it left one).
#
# A launch runs its command as a session leader when python3 is there (else
# with job control), so the time limit or a signal stops everything the
# command started: TERM to its process group, KILL 5 s later.
#
# The gate refuses a launch (exit 3) and names the rule and the fix:
#   G1  a probe needs --question, --prediction and --change
#   G2  streak stop: SCARCE_STREAK_LIMIT fails in a row at the same step, over
#       all kinds (aborted trials are skipped; a pass, a replan or an unpark
#       resets the count). Cleared by replan.
#   G3  parked: stopped again after SCARCE_REPLAN_LIMIT re-plans since the last
#       acceptance or unpark. Cleared by unpark only.
#   G4  the target's latest closed probe or baseline launch has a trial with no
#       graded number. Cleared by amend.
#   G5  a launch on the same target or the same resource is not closed.
#       Cleared by close.
#   G6  only with SCARCE_BRIEF_DIR set: a probe or verification launch on a
#       target that no checked ramp-up brief covers (brief-check.sh covers)
#       and no SCARCE_BRIEF_EXEMPT pattern matches. Baseline and recording
#       launches are allowed. Cleared by a checked brief.
#   G7  untrusted tier: a cheaper tier's result on the target stands at pass
#       (tier --result pass) and the scarce verifier has since failed the
#       target SCARCE_TIER_FAILS times in a row (aborted trials are skipped; a
#       scarce pass resets the count, one more tier pass does not). A probe or
#       verification launch is refused on that target and, when a checked
#       brief covers it, on every target that brief covers. Baseline and
#       recording launches are allowed. Cleared by tier --result fail (the
#       tier now reproduces the failure) or by the human's tier --trust.
# Reported, never refused: accepted (SCARCE_ACCEPT_PASSES passes in a row at
# some point) and reopened (accepted, SCARCE_RATE_WINDOW trials on record, and
# a pass rate over the last window under SCARCE_RATE_FLOOR percent).
#
# Config: a shell file, sourced: SCARCE_RUN_CONF, else dev/scarce-run.conf in
# this worktree, else the one in the main worktree. What the file sets wins
# over the environment. Keys (dev/scarce-run.conf.example):
#   SCARCE_LEDGER        default ${XDG_STATE_HOME:-$HOME/.local/state}/agent-harness/<name>/scarce-runs.tsv
#                        where <name> is the main worktree's folder. Keep it
#                        outside every worktree: all worktrees share the device.
#   SCARCE_LOG_DIR       default: logs/ beside the ledger
#   SCARCE_STREAK_LIMIT  3     SCARCE_REPLAN_LIMIT  1    SCARCE_ACCEPT_PASSES  3
#   SCARCE_RATE_WINDOW   10    SCARCE_RATE_FLOOR    80   SCARCE_TIER_FAILS     2
#   SCARCE_RUN_TIMEOUT   seconds after which run stops CMD; default 0, no limit
#   SCARCE_RESULT_CMD    optional; run after CMD exits, with SCARCE_RUN_ID,
#                        SCARCE_TARGETS, SCARCE_STARTED_EPOCH, SCARCE_ENDED_EPOCH,
#                        SCARCE_EXIT and SCARCE_LOG set. It prints one line per
#                        trial: target<TAB>result<TAB>at<TAB>measure<TAB>reason
#                        with result pass, fail or aborted. With no command or
#                        no lines, each declared target gets one trial from
#                        CMD's exit code: 0 pass, 126 or 127 aborted, anything
#                        else fail at step `exit` (`timeout` at the time limit).
#   SCARCE_RAW_PATTERNS  read by scarce-run-hook.sh
#   SCARCE_BRIEF_DIR     the folder of ramp-up briefs; setting it turns G6 on.
#                        A relative path starts at the worktree's top folder.
#   SCARCE_BRIEF_EXEMPT  one extended regex (grep -E) per line: targets of an
#                        already known kind, which need no brief
#   SCARCE_KEYS          the gate holds the key: one line per key,
#                          RESOURCE VARIABLE COMMAND...
#                        For a run on RESOURCE, COMMAND (run by sh, in the
#                        launch's folder) prints the key and run puts it in
#                        VARIABLE for the launched command only: not for the
#                        result command, never in the ledger, the log or the
#                        verdict. When COMMAND fails or prints nothing, the
#                        command is not started and the trial is aborted.
#                        open / trial / close cannot hand out a key.
#   SCARCE_GUARD_COMMANDS  for shims: one line per command, NAME RESOURCE
#                        Blank lines and lines that start with # are skipped
#                        in both lists.
#
# Ledger: tab-separated, a header line, then one event per line, append-only:
#   time event id resource target kind result at measure cwd session question prediction change note
# Events: open, trial, close, replan, park, unpark, amend, tier. A tier line
# has the tier's name in kind, pass, fail or trust in result, and the case in
# note. Tabs and newlines in a text value become spaces, and a text value is
# cut at 500 characters.
#
# Exit: 0 every trial passed (or the command did its job), 10 a trial failed,
# 1 no trial failed but one was aborted, or the ledger could not be written,
# 3 refused, 4 usage. A shim exits 127 when no real command is on PATH.
set -eu

SELF="sh dev/lib/scarce-run.sh"
RULE=".agents/rules/scarce-runs.md"
REFUSED_RC=3
USAGE_RC=4
TEXT_MAX=500
TAB=$(printf '\t')
HEADER=$(printf 'time\tevent\tid\tresource\ttarget\tkind\tresult\tat\tmeasure\tcwd\tsession\tquestion\tprediction\tchange\tnote')
LOCKED=
CHILD=
GROUP=
KEYS_N=0
NO_KEY=
SIG=
TIMED_OUT=
NOTE=
LOG=
O_target=; O_kind=; O_resource=default; O_question=; O_prediction=; O_change=; O_measure=

_die() { echo "scarce-run: $1" >&2; exit "${2:-$USAGE_RC}"; }
_help() { awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "$0"; }
_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
_clean() { printf '%s' "$1" | tr '\t\n\r' '   ' | cut -c "1-$TEXT_MAX"; }
_src() { if [ -f "$SCARCE_LEDGER" ]; then echo "$SCARCE_LEDGER"; else echo /dev/null; fi; }

_word() { # value, option: one word without blanks
  case "$1" in
    '' | *[[:space:]]*) _die "$2 must be one word without blanks: '$1'" ;;
  esac
}

_number() {
  printf '%s\n' "$1" | grep -E -q '^-?[0-9]+(\.[0-9]+)?$' || _die "--measure must be a number: '$1'"
}

# "allowed names" ARGS...: sets O_<name> for each --<name> VALUE. O_target
# collects every --target. ARGN is the number of arguments read, up to and
# including a `--`.
_opts() {
  allowed=$1
  shift
  O_target=; O_kind=; O_resource=default; O_question=; O_prediction=; O_change=; O_measure=
  O_result=; O_at=; O_note=; O_approach=; O_exit=; O_tier=; O_case=; O_trust=; O_command=; O_dir=
  ARGN=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --) ARGN=$((ARGN + 1)); return 0 ;;
      -h | --help) _help; exit 0 ;;
      --*) ;;
      *) _die "unexpected argument: $1 (a command to run goes after --)" ;;
    esac
    name=${1#--}
    case " $allowed " in *" $name "*) ;; *) _die "unknown option: $1" ;; esac
    if [ "$name" = trust ]; then # the one option with no value
      O_trust=1
      shift
      ARGN=$((ARGN + 1))
      continue
    fi
    [ $# -ge 2 ] || _die "$1 needs a value"
    if [ "$name" = target ]; then
      _word "$2" --target
      case " $O_target " in *" $2 "*) ;; *) O_target="${O_target:+$O_target }$2" ;; esac
    else
      eval "O_$name=\$2"
    fi
    shift 2
    ARGN=$((ARGN + 2))
  done
}

_one_target() {
  case "$O_target" in '' | *" "*) _die "$1 takes exactly one --target" ;; esac
}

_launch_opts() { # checks the options of run / check / open
  [ -n "$O_target" ] || _die "--target is required"
  case "$O_kind" in
    probe | baseline | verification | recording) ;;
    *) _die "--kind must be probe, baseline, verification or recording" ;;
  esac
  _word "$O_resource" --resource
  [ -z "$O_measure" ] || _number "$O_measure"
  O_question=$(_clean "$O_question")
  O_prediction=$(_clean "$O_prediction")
  O_change=$(_clean "$O_change")
}

_load_conf() {
  SCARCE_REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || SCARCE_REPO_ROOT=$PWD
  main=$SCARCE_REPO_ROOT
  common=$(git rev-parse --git-common-dir 2>/dev/null) || common=
  [ -z "$common" ] || main=$(cd "$common/.." && pwd)
  conf=${SCARCE_RUN_CONF:-}
  if [ -n "$conf" ]; then
    [ -f "$conf" ] || _die "no config file: $conf (SCARCE_RUN_CONF)"
    case "$conf" in */*) ;; *) conf=./$conf ;; esac
  elif [ -f "$SCARCE_REPO_ROOT/dev/scarce-run.conf" ]; then
    conf=$SCARCE_REPO_ROOT/dev/scarce-run.conf
  elif [ -f "$main/dev/scarce-run.conf" ]; then
    conf=$main/dev/scarce-run.conf
  fi
  # shellcheck disable=SC1090
  [ -z "$conf" ] || . "$conf"
  SCARCE_LEDGER=${SCARCE_LEDGER:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-harness/$(basename "$main")/scarce-runs.tsv}
  SCARCE_LOG_DIR=${SCARCE_LOG_DIR:-$(dirname "$SCARCE_LEDGER")/logs}
  SCARCE_STREAK_LIMIT=${SCARCE_STREAK_LIMIT:-3}
  SCARCE_REPLAN_LIMIT=${SCARCE_REPLAN_LIMIT:-1}
  SCARCE_ACCEPT_PASSES=${SCARCE_ACCEPT_PASSES:-3}
  SCARCE_RATE_WINDOW=${SCARCE_RATE_WINDOW:-10}
  SCARCE_RATE_FLOOR=${SCARCE_RATE_FLOOR:-80}
  SCARCE_TIER_FAILS=${SCARCE_TIER_FAILS:-2}
  SCARCE_RUN_TIMEOUT=${SCARCE_RUN_TIMEOUT:-0}
  SCARCE_RESULT_CMD=${SCARCE_RESULT_CMD:-}
  SCARCE_BRIEF_DIR=${SCARCE_BRIEF_DIR:-}
  SCARCE_BRIEF_EXEMPT=${SCARCE_BRIEF_EXEMPT:-}
  SCARCE_KEYS=${SCARCE_KEYS:-}
  SCARCE_GUARD_COMMANDS=${SCARCE_GUARD_COMMANDS:-}
  case "$SCARCE_BRIEF_DIR" in '' | /*) ;; *) SCARCE_BRIEF_DIR=$SCARCE_REPO_ROOT/$SCARCE_BRIEF_DIR ;; esac
  for v in "$SCARCE_STREAK_LIMIT" "$SCARCE_REPLAN_LIMIT" "$SCARCE_ACCEPT_PASSES" \
    "$SCARCE_RATE_WINDOW" "$SCARCE_RATE_FLOOR" "$SCARCE_RUN_TIMEOUT" "$SCARCE_TIER_FAILS"; do
    case "$v" in '' | *[!0-9]*) _die "config: limits are whole numbers, got '$v'" ;; esac
  done
  [ "$SCARCE_STREAK_LIMIT" -ge 1 ] && [ "$SCARCE_ACCEPT_PASSES" -ge 1 ] && [ "$SCARCE_RATE_WINDOW" -ge 1 ] \
    && [ "$SCARCE_TIER_FAILS" -ge 1 ] \
    || _die "config: SCARCE_STREAK_LIMIT, SCARCE_ACCEPT_PASSES, SCARCE_RATE_WINDOW and SCARCE_TIER_FAILS must be 1 or more"
  export SCARCE_STREAK_LIMIT SCARCE_REPLAN_LIMIT SCARCE_ACCEPT_PASSES SCARCE_RATE_WINDOW SCARCE_RATE_FLOOR SCARCE_TIER_FAILS
}

# The header is linked into place, so two first writers cannot both add it.
_ensure_ledger() {
  mkdir -p "$(dirname "$SCARCE_LEDGER")" 2>/dev/null || _die "cannot create the ledger folder for $SCARCE_LEDGER" 1
  if [ ! -e "$SCARCE_LEDGER" ]; then
    printf '%s\n' "$HEADER" > "$SCARCE_LEDGER.$$.tmp" || _die "cannot write $SCARCE_LEDGER" 1
    ln "$SCARCE_LEDGER.$$.tmp" "$SCARCE_LEDGER" 2>/dev/null || true
    rm -f "$SCARCE_LEDGER.$$.tmp"
  fi
  [ -s "$SCARCE_LEDGER" ] || printf '%s\n' "$HEADER" >> "$SCARCE_LEDGER" || _die "cannot write $SCARCE_LEDGER" 1
}

# A short lock around "read the ledger, then append what it implies", so two
# launches cannot both pass the gate. A lock whose pid is dead is taken over.
# Only the process that took the lock gives it back: the EXIT trap is also
# seen by subshells ($(...), pipelines), which share $$ and LOCKED, and a
# shell that runs the trap when one of them ends would otherwise drop the
# lock in the middle of the locked part. So the lock holds the real process
# id, which a child started straight from this shell sees as its $PPID.
# SCARCE_LOCK_TRACE=FILE appends one line per lock step, for a test to print.
_ltrace() {
  [ -z "${SCARCE_LOCK_TRACE:-}" ] || echo "$(date -u +%H:%M:%S) $$ $*" >> "$SCARCE_LOCK_TRACE"
}

_lock() {
  tries=0
  until mkdir "$SCARCE_LEDGER.lock" 2>/dev/null; do
    holder=$(cat "$SCARCE_LEDGER.lock/pid" 2>/dev/null || echo "")
    _ltrace "wait holder='$holder'"
    if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then
      _ltrace "takeover from $holder"
      rm -rf "$SCARCE_LEDGER.lock"
      continue
    fi
    tries=$((tries + 1))
    [ "$tries" -le 20 ] || _die "the ledger lock is held (pid ${holder:-unknown}): $SCARCE_LEDGER.lock" 1
    sleep 1
  done
  sh -c 'echo "$PPID" > "$1"' sh "$SCARCE_LEDGER.lock/pid"
  LOCKED=1
  _ltrace "locked pid=$(cat "$SCARCE_LEDGER.lock/pid" 2>/dev/null)"
}

_unlock() {
  [ -n "$LOCKED" ] || return 0
  # Not in a command substitution: the child's $PPID must be this process.
  sh -c '[ "$(cat "$1" 2>/dev/null)" = "$PPID" ]' sh "$SCARCE_LEDGER.lock/pid" || { _ltrace "unlock skipped: not the owner"; return 0; }
  _ltrace "unlock"
  rm -rf "$SCARCE_LEDGER.lock"
  LOCKED=
}

# One event: a whole line in one printf with >>, so two writers cannot mix.
# event id resource target kind result at measure cwd session question prediction change note
_append() {
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(_now)" "$@" >> "$SCARCE_LEDGER" \
    || _die "cannot append to $SCARCE_LEDGER" 1
}

# Every target's state from the ledger, and what follows from it. S_MODE:
#   gate     refusals for a launch on S_TARGETS; exit 3 when there is one
#   replan   refusals for a re-plan of S_TARGETS; exit 3 when there is one
#   targets  one line per target in S_TARGETS: state and the command to run next
#   settle   "target<TAB>note" for each target that is owed a park event
#   status   the table
STATE_AWK='
function see(t) { if (!(t in seen)) { seen[t] = 1; tname[++nt] = t } }
function epoch(t,   y, m, era, yoe, doy) {
  y = substr(t, 1, 4) + 0; m = substr(t, 6, 2) + 0
  if (m <= 2) y--
  era = int(y / 400); yoe = y - era * 400
  doy = int((153 * (m > 2 ? m - 3 : m + 9) + 2) / 5) + substr(t, 9, 2) - 1
  return (era * 146097 + yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy - 719468) * 86400 \
    + substr(t, 12, 2) * 3600 + substr(t, 15, 2) * 60 + substr(t, 18, 2)
}
function age(t,   s) {
  s = NOW - epoch(t)
  if (s < 0) s = 0
  if (s < 120) return s "s"
  if (s < 7200) return int(s / 60) "m"
  return int(s / 3600) "h" int((s % 3600) / 60) "m"
}
function step(s) { return s == "" ? "(no step)" : s }
function derive(t,   k, lo, id) {
  d_s = streak[t] + 0; d_at = sat[t]; d_r = replans[t] + 0; d_pr = passrun[t] + 0
  d_state = "open"
  if (d_s >= LIMIT) d_state = (d_r >= RLIMIT) ? "parked" : "stopped"
  d_owed = (d_state == "parked" && !parked[t])
  if (parked[t]) d_state = "parked"
  d_wt = 0; d_wp = 0
  lo = wn[t] - WINDOW + 1
  if (lo < 1) lo = 1
  for (k = lo; k <= wn[t] + 0; k++) { d_wt++; d_wp += wres[t, k] }
  d_acc = (t in accepted)
  d_reo = (d_acc && d_wt >= WINDOW && d_wp * 100 < FLOOR * d_wt)
  d_need = ""
  for (k = graded_n[t] + 0; k >= 1; k--) {
    id = graded[t, k]
    if (id in closed) {
      if (((t, id) in unmeasured) && !((t, id) in amended)) d_need = id
      break
    }
  }
}
function summary(   s) {
  s = "streak " d_s "/" LIMIT
  if (d_s > 0) s = s " at " step(d_at)
  s = s ", re-plans " d_r "/" RLIMIT
  if (d_pr > 0) s = s ", passes in a row " d_pr "/" ACCEPT
  return s
}
function fix(t) {
  if (d_state == "parked")
    return "do not run it; take another ready task (" RULE "). Only a human unparks: SCARCE_RUN_HUMAN=1 " SELF " unpark --target " t " --note \"...\""
  if (d_state == "stopped")
    return SELF " replan --target " t " --approach split|cheaper-tier|hand-demo|other --note \"<the different approach>\" (another parameter change is not a re-plan)"
  if (d_need != "") return SELF " amend " d_need " --target " t " --measure N"
  return ""
}
function refuse(rule, text) { print "refused [" rule "] " text; refused = 1 }
# G7. A tier is tk_n[i] on target tk_t[i]: tpass is whether its result stands
# at pass, tfails the scarce fails in a row on that target since it has.
function tier_trial(t, passed,   i) {
  for (i = 1; i <= ntk; i++) if (tk_t[i] == t) tfails[t, tk_n[i]] = passed ? 0 : tfails[t, tk_n[i]] + 1
}
function distrusted(i) { return tpass[tk_t[i], tk_n[i]] && tfails[tk_t[i], tk_n[i]] >= TFAILS }
function same_class(a, b) {
  return a == b || ((a in brief) && (b in brief) && brief[a] == brief[b] && brief[a] != "(exempt)")
}
function untrusted(t,   i, m) { # the untrusted tiers that reach t: ut[1..m]
  m = 0
  for (i = 1; i <= ntk; i++) if (distrusted(i) && same_class(tk_t[i], t)) ut[++m] = i
  return m
}
function tier_why(i,   u, note) {
  u = tk_t[i]; note = tnote[u, tk_n[i]]
  return "tier " tk_n[i] " is UNTRUSTED: it passed " u (note == "" ? "" : " (" note ")") ", and the scarce verifier then failed " u " " tfails[u, tk_n[i]] " times in a row"
}
function tier_fix(i) {
  return "reproduce the failure in tier " tk_n[i] " (a regression case built from a recording), then " SELF " tier --target " tk_t[i] " --tier " tk_n[i] " --result fail --case \"<the case>\""
}
function target_line(t,   line, f) {
  line = "target " t ": " (d_state == "open" ? "open" : toupper(d_state)) " (" summary() ")"
  if (d_acc && d_state == "open") line = line ", accepted" (d_reo ? ", reopened" : "")
  f = fix(t)
  if (f != "") line = line ". Next: " f
  if (untrusted(t) > 0) line = line ". Tier " tk_n[ut[1]] " UNTRUSTED [G7]: baseline and recording runs only; " tier_fix(ut[1])
  return line
}
BEGIN {
  FS = "\t"
  MODE = ENVIRON["S_MODE"]; WANT = ENVIRON["S_TARGETS"]; KIND = ENVIRON["S_KIND"]
  RES = ENVIRON["S_RESOURCE"]; SELF = ENVIRON["S_SELF"]; RULE = ENVIRON["S_RULE"]
  NOW = ENVIRON["S_NOW"] + 0
  LIMIT = ENVIRON["SCARCE_STREAK_LIMIT"] + 0; RLIMIT = ENVIRON["SCARCE_REPLAN_LIMIT"] + 0
  ACCEPT = ENVIRON["SCARCE_ACCEPT_PASSES"] + 0; WINDOW = ENVIRON["SCARCE_RATE_WINDOW"] + 0
  FLOOR = ENVIRON["SCARCE_RATE_FLOOR"] + 0; TFAILS = ENVIRON["SCARCE_TIER_FAILS"] + 0
  BRIEF_ON = (ENVIRON["S_BRIEF_ON"] != ""); BRIEF = "sh dev/lib/brief-check.sh"
  nb = split(ENVIRON["S_BRIEFS"], bline, "\n")
  for (i = 1; i <= nb; i++) if (split(bline[i], bf, "\t") >= 2) brief[bf[1]] = bf[2]
}
$1 == "time" || NF < 5 { next }
{ ev = $2; id = $3; tg = $5 }
ev == "open" {
  if (!(id in opened)) { opened[id] = $1; lres[id] = $4; launch[++nl] = id }
  ltargets[id] = (ltargets[id] == "" ? "" : ltargets[id] " ") tg
  see(tg); next
}
ev == "close" { closed[id] = 1; next }
ev == "trial" {
  see(tg)
  if ($7 == "pass") {
    wres[tg, ++wn[tg]] = 1; streak[tg] = 0; sat[tg] = ""; tier_trial(tg, 1)
    if (++passrun[tg] >= ACCEPT) { accepted[tg] = 1; replans[tg] = 0 }
  } else if ($7 == "fail") {
    wres[tg, ++wn[tg]] = 0; passrun[tg] = 0; tier_trial(tg, 0)
    if (streak[tg] > 0 && sat[tg] == $8) streak[tg]++
    else { streak[tg] = 1; sat[tg] = $8 }
  } else next
  if ($6 == "probe" || $6 == "baseline") {
    if (!((tg, id) in graded_seen)) { graded_seen[tg, id] = 1; graded[tg, ++graded_n[tg]] = id }
    if ($9 == "") unmeasured[tg, id] = 1
  }
  next
}
ev == "amend" { see(tg); if ($9 != "") amended[tg, id] = 1; next }
ev == "replan" { see(tg); streak[tg] = 0; sat[tg] = ""; replans[tg]++; next }
ev == "park" { see(tg); parked[tg] = 1; next }
ev == "unpark" { see(tg); parked[tg] = 0; streak[tg] = 0; sat[tg] = ""; replans[tg] = 0; next }
ev == "tier" { # $6 the tier, $7 pass, fail or trust. A pass on a tier that stands at pass keeps the count.
  see(tg)
  if (!((tg, $6) in tpass)) { tk_t[++ntk] = tg; tk_n[ntk] = $6; tpass[tg, $6] = 0 }
  if ($7 != "pass") tpass[tg, $6] = 0
  else {
    if (!tpass[tg, $6]) { tpass[tg, $6] = 1; tfails[tg, $6] = 0; tnote[tg, $6] = "" }
    if ($15 != "") tnote[tg, $6] = $15
  }
  next
}
END {
  n = split(WANT, want, " ")
  if (MODE == "gate") {
    if (KIND == "probe") {
      miss = ""
      if (ENVIRON["S_QUESTION"] == "") miss = miss ", --question"
      if (ENVIRON["S_PREDICTION"] == "") miss = miss ", --prediction"
      if (ENVIRON["S_CHANGE"] == "") miss = miss ", --change"
      if (miss != "") refuse("G1", "a probe needs " substr(miss, 3) ". Fix: give the question the run answers, the result you expect and the one thing you changed")
    }
    for (i = 1; i <= n; i++) {
      t = want[i]; derive(t)
      if (d_state == "parked") refuse("G3", t " is PARKED (" summary() "). Fix: " fix(t))
      else if (d_state == "stopped") refuse("G2", t " is STOPPED (" summary() "). Fix: " fix(t))
      if (d_need != "") refuse("G4", t ": launch " d_need " has a trial with no graded number. Fix: " SELF " amend " d_need " --target " t " --measure N")
      if (BRIEF_ON && (KIND == "probe" || KIND == "verification") && !(t in brief))
        refuse("G6", t " is covered by no checked ramp-up brief, and a " KIND " run on a new kind of target needs one. Fix: " BRIEF " new <class> --targets \"" t "\" --resource " RES ", fill it in and set status: checked once " BRIEF " check passes; for one more target of a known kind, add it to that brief. Baseline and recording runs are allowed meanwhile (.agents/rules/ramp-up-brief.md)")
      m = (KIND == "probe" || KIND == "verification") ? untrusted(t) : 0
      for (j = 1; j <= m; j++)
        refuse("G7", t ": " tier_why(ut[j]) (tk_t[ut[j]] == t ? "" : " (the same class, " brief[t] ")") ", so a " KIND " run would test a change that this tier cannot judge. Fix: " tier_fix(ut[j]) ". Baseline and recording runs are allowed meanwhile, and they feed the tier. One more pass of the tier does not clear it; only a human trusts it by hand: SCARCE_RUN_HUMAN=1 " SELF " tier --target " tk_t[ut[j]] " --tier " tk_n[ut[j]] " --trust --note \"...\"")
    }
    for (i = 1; i <= nl; i++) {
      id = launch[i]
      if (id in closed) continue
      hit = (lres[id] == RES)
      m = split(ltargets[id], lt, " ")
      for (j = 1; j <= m; j++) for (k = 1; k <= n; k++) if (lt[j] == want[k]) hit = 1
      if (hit) refuse("G5", "launch " id " is not closed (resource " lres[id] ", targets " ltargets[id] ", age " age(opened[id]) "). Fix: wait for it, or if it is dead: " SELF " close " id)
    }
    exit (refused ? 3 : 0)
  }
  if (MODE == "replan") {
    t = want[1]; derive(t)
    if (d_state == "parked") refuse("G3", t " is PARKED (" summary() "): a re-plan does not clear parking. Fix: " fix(t))
    else if (d_r >= RLIMIT) refuse("G3", t " has used its re-plans (" d_r "/" RLIMIT ") since its last acceptance or unpark; its next streak stop parks it")
    exit (refused ? 3 : 0)
  }
  if (MODE == "targets") {
    max = (n > 4) ? 3 : n
    shown = 0
    for (pass = 1; pass <= 2; pass++)
      for (i = 1; i <= n && shown < max; i++) {
        t = want[i]; derive(t)
        if ((pass == 1) == (d_state != "open" || d_need != "")) { print target_line(t); shown++ }
      }
    if (n > shown) print "... " (n - shown) " more targets: " SELF " status"
    exit 0
  }
  if (MODE == "settle") {
    for (i = 1; i <= nt; i++) {
      t = tname[i]; derive(t)
      if (d_owed) print t "\tstreak " d_s " at " step(d_at) " after " d_r " re-plan(s)"
    }
    exit 0
  }
  if (n == 0) { n = nt; for (i = 1; i <= nt; i++) want[i] = tname[i] }
  fmt = "%-24s %-8s %-20s %-9s %-16s %-9s %-9s %s\n"
  printf fmt, "target", "state", "streak", "re-plans", "rate (last " WINDOW ")", "accepted", "reopened", (BRIEF_ON ? sprintf("%-16s ", "brief") : "") "next"
  for (i = 1; i <= n; i++) {
    t = want[i]; derive(t)
    printf fmt, t, d_state, d_s "/" LIMIT (d_s > 0 ? " at " step(d_at) : ""), d_r "/" RLIMIT, \
      (d_wt > 0 ? int(d_wp * 100 / d_wt) "% (" d_wp "/" d_wt ")" : "-"), (d_acc ? "yes" : "no"), (d_reo ? "yes" : "no"), \
      (BRIEF_ON ? sprintf("%-16s ", (t in brief) ? brief[t] : "none") : "") \
      (d_state == "parked" ? "unpark (human)" : d_state == "stopped" ? "replan" : d_need != "" ? "amend " d_need : \
        untrusted(t) > 0 ? "baseline or recording only (tier " tk_n[ut[1]] " untrusted)" : "-")
    for (j = untrusted(t); j >= 1; j--) told[ut[j]] = 1
  }
  if (n == 0) print "(no target on record)"
  for (i = 1; i <= ntk; i++) if (i in told) print tier_why(i) ". Clear: " tier_fix(i)
  for (i = 1; i <= nl; i++) {
    id = launch[i]
    if (!(id in closed)) print "open launch " id ": resource " lres[id] ", targets " ltargets[id] ", age " age(opened[id])
  }
}
'

# G6: "target<TAB>class" for each target that a checked brief covers, and
# "target<TAB>(exempt)" for each one that a SCARCE_BRIEF_EXEMPT pattern matches.
_briefs() { # targets
  [ -n "$SCARCE_BRIEF_DIR" ] && [ -n "$1" ] || return 0
  all=$1
  set --
  while IFS= read -r pattern; do
    case "$pattern" in '' | '#'*) continue ;; esac
    set -- "$@" -e "$pattern"
  done << EOF
$(printf '%s\n' "$SCARCE_BRIEF_EXEMPT" | sed 's/^[[:space:]]*//')
EOF
  need=
  for t in $all; do
    if [ $# -gt 0 ] && printf '%s\n' "$t" | grep -E -q "$@"; then
      printf '%s\t(exempt)\n' "$t"
    else
      need="$need $t"
    fi
  done
  # shellcheck disable=SC2086
  [ -z "$need" ] || sh "$(dirname "$0")/brief-check.sh" covers --dir "$SCARCE_BRIEF_DIR" $need 2>/dev/null | cut -f 1,2
}

_state() { # mode, targets
  briefs=
  tiered=$(awk -F '\t' '$2 == "tier" && !s[$5]++ { printf "%s ", $5 }' "$(_src)") # G7 asks for their class
  case "$1" in
    gate | status) briefs=$(_briefs "${2:-$(awk -F '\t' 'NR > 1 && $5 != "" && !s[$5]++ { printf "%s ", $5 }' "$(_src)")} $tiered") ;;
    targets) [ -z "$tiered" ] || briefs=$(_briefs "$2 $tiered") ;;
  esac
  S_MODE=$1 S_TARGETS=$2 S_KIND=$O_kind S_RESOURCE=$O_resource S_QUESTION=$O_question \
    S_PREDICTION=$O_prediction S_CHANGE=$O_change S_SELF=$SELF S_RULE=$RULE S_NOW=$(date +%s) \
    S_BRIEF_ON=$SCARCE_BRIEF_DIR S_BRIEFS=$briefs awk "$STATE_AWK" "$(_src)"
}

# One launch: found, resource, kind, targets, closed, trials, trials not passed.
LAUNCH_AWK='
BEGIN { FS = "\t"; ID = ENVIRON["L_ID"] }
$3 != ID { next }
$2 == "open" { found = 1; kind = $6; resource = $4; targets = (targets == "" ? "" : targets " ") $5 }
$2 == "trial" { trials++; if ($7 != "pass") bad++ }
$2 == "close" { closed = 1 }
END { print found + 0; print resource; print kind; print targets; print closed + 0; print trials + 0; print bad + 0 }
'

_launch() { # id: sets L_FOUND L_KIND L_TARGETS L_CLOSED L_TRIALS L_BAD L_RESOURCE
  {
    IFS= read -r L_FOUND; IFS= read -r L_RESOURCE; IFS= read -r L_KIND; IFS= read -r L_TARGETS
    IFS= read -r L_CLOSED; IFS= read -r L_TRIALS; IFS= read -r L_BAD
  } << EOF
$(L_ID=$1 awk "$LAUNCH_AWK" "$(_src)")
EOF
}

# Result lines (target, result, at, measure, reason) to ledger trial lines.
# A line with a bad target or result is dropped. A lone trial with no measure
# takes N_MEASURE.
TRIAL_AWK='
BEGIN { FS = "\t"; OFS = "\t"; max = ENVIRON["N_MAX"] + 0 }
{ sub(/\r$/, "") }
/^[[:space:]]*$/ { next }
{
  note = $5
  for (i = 6; i <= NF; i++) note = note " " $i
  if ($1 == "" || $1 ~ /[[:space:]]/ || ($2 != "pass" && $2 != "fail" && $2 != "aborted")) next
  m = $4
  if (m != "" && m !~ /^-?[0-9]+(\.[0-9]+)?$/) { note = "(measure not a number: " m ") " note; m = "" }
  n++; T[n] = $1; R[n] = $2; A[n] = ($2 == "pass" ? "" : substr($3, 1, max)); M[n] = m; N[n] = substr(note, 1, max)
}
END {
  if (n == 1 && M[1] == "" && R[1] != "aborted") M[1] = ENVIRON["N_MEASURE"]
  for (i = 1; i <= n; i++)
    print ENVIRON["N_TIME"], "trial", ENVIRON["N_ID"], "", T[i], ENVIRON["N_KIND"], R[i], A[i], M[i], "", "", "", "", "", N[i]
}
'

_record() { # measure for a lone trial; result lines on stdin
  N_TIME=$(_now) N_ID=$ID N_KIND=$KIND N_MEASURE=$1 N_MAX=$TEXT_MAX awk "$TRIAL_AWK" \
    | while IFS= read -r line; do
      printf '%s\n' "$line" >> "$SCARCE_LEDGER"
    done
}

# Result lines for a launch that reported none: one per declared target.
_fallback() { # exit code
  if [ -n "$SIG" ]; then
    res=aborted; at=; why="interrupted by signal $SIG"
  elif [ -n "$TIMED_OUT" ]; then
    res=fail; at=timeout; why="no exit after ${SCARCE_RUN_TIMEOUT}s"
  elif [ "$1" = -1 ]; then
    res=aborted; at=; why="closed without a result"
  elif [ "$1" -eq 0 ]; then
    res=pass; at=; why=
  elif [ "$1" -eq 126 ] || [ "$1" -eq 127 ]; then
    res=aborted; at=; why="the command could not start (exit $1)"
  else
    res=fail; at="exit"; why="exit=$1"
  fi
  for t in $TARGETS; do
    printf '%s\t%s\t%s\t\t%s\n' "$t" "$res" "$at" "$why"
  done
}

# Append the park event a target is owed: it is stopped and its re-plans are used.
_settle() {
  _lock
  _state settle "" | while IFS= read -r line; do
    [ -n "$line" ] || continue
    _append park "" "" "${line%%"$TAB"*}" "" "" "" "" "" "" "" "" "" "${line#*"$TAB"}"
  done
  _unlock
}

VERDICT_AWK='
function row(i) { return "  trial " T[i] "  " R[i] "  at=" (A[i] == "" ? "-" : A[i]) "  measure=" (M[i] == "" ? "-" : M[i]) }
BEGIN { FS = "\t"; ID = ENVIRON["L_ID"] }
$2 == "trial" && $3 == ID { n++; T[n] = $5; R[n] = $7; A[n] = $8; M[n] = $9; c[$7]++ }
END {
  printf "scarce-run %s: kind=%s exit=%s trials=%d (%d pass, %d fail, %d aborted)\n", \
    ID, ENVIRON["L_KIND"], ENVIRON["L_EXIT"], n, c["pass"], c["fail"], c["aborted"]
  if (n <= 5) for (i = 1; i <= n; i++) print row(i)
  else {
    shown = 0
    for (i = 1; i <= n && shown < 4; i++) if (R[i] != "pass") { print row(i); shown++ }
    for (i = 1; i <= n && shown < 4; i++) if (R[i] == "pass") { print row(i); shown++ }
    print "  ... " (n - shown) " more trials in the ledger"
  }
  exit (c["fail"] > 0 ? 10 : (n == 0 || c["aborted"] > 0 ? 1 : 0))
}
'

# Print the verdict of launch $ID; VRC is the exit code it stands for.
_verdict() { # exit code of the command
  set +e
  L_ID=$ID L_KIND=$KIND L_EXIT=$1 awk "$VERDICT_AWK" "$SCARCE_LEDGER"
  VRC=$?
  set -e
  seen_targets=$(L_ID=$ID awk -F '\t' '$3 == ENVIRON["L_ID"] && ($2 == "open" || $2 == "trial") && !s[$5]++ { printf "%s ", $5 }' "$SCARCE_LEDGER")
  _state targets "$seen_targets"
  [ -z "$NOTE" ] || echo "note: $NOTE"
  [ -z "$LOG" ] || echo "log: $LOG"
}

_gate() { _state gate "$O_target" >&2; }

_open() { # appends one open line per target; sets ID KIND TARGETS
  ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
  KIND=$O_kind
  TARGETS=$O_target
  session=${SCARCE_SESSION:-${CLAUDE_CODE_SESSION_ID:-${CLAUDE_SESSION_ID:-}}}
  for t in $TARGETS; do
    _append open "$ID" "$O_resource" "$t" "$KIND" "" "" "" "$SCARCE_REPO_ROOT" "$(_clean "$session")" \
      "$O_question" "$O_prediction" "$O_change" ""
  done
}

# The launch, not closed, that opened before this one on the same resource
# or one of the same targets: its id, or nothing. The ledger is append-only,
# so of two launches that both passed the gate, the one whose open line comes
# second always sees the other one here.
FIRST_AWK='
BEGIN { FS = "\t"; ID = ENVIRON["L_ID"] }
$2 == "open" {
  if (!($3 in at)) { at[$3] = NR; res[$3] = $4; order[++n] = $3 }
  tg[$3] = tg[$3] " " $5 " "
}
$2 == "close" { closed[$3] = 1 }
END {
  if (!(ID in at)) exit
  m = split(tg[ID], mine, " ")
  for (i = 1; i <= n; i++) {
    id = order[i]
    if (id == ID || (id in closed) || at[id] > at[ID]) continue
    hit = (res[id] == res[ID])
    for (j = 1; j <= m; j++) if (index(tg[id], " " mine[j] " ")) hit = 1
    if (hit) { print id; exit }
  }
}
'

_gate_and_open() {
  _ensure_ledger
  _lock
  if ! _gate; then
    _unlock
    exit "$REFUSED_RC"
  fi
  _open
  # The lock should make this impossible; it has been seen lost on Linux,
  # cause unknown. The ledger settles it: the later open line gives way.
  first=$(L_ID=$ID awk "$FIRST_AWK" "$SCARCE_LEDGER")
  if [ -n "$first" ]; then
    _append close "$ID" "" "" "" "" "" "" "" "" "" "" "" "refused: launch $first opened first"
    _unlock
    echo "refused (G5): launch $first opened on this resource or target first, at the same moment. Fix: wait for it, or if it is dead: $SELF close $first" >&2
    exit "$REFUSED_RC"
  fi
  _unlock
}

# The command's own process group: stop it all. `kill -s SIG -- -GROUP` is the
# one spelling that every sh takes for a group.
_group_alive() { [ "${1:-0}" -gt 1 ] 2>/dev/null && kill -s 0 -- "-$1" 2>/dev/null; }

_stop_child() {
  [ -n "$CHILD" ] || return 0
  if _group_alive "$GROUP"; then
    kill -s TERM -- "-$GROUP" 2>/dev/null || true
  else
    kill -s TERM "$CHILD" 2>/dev/null || true
  fi
}

# After the command itself has been waited for: what it started and left in
# its group gets 5 s more, then KILL.
_reap_group() {
  _group_alive "$GROUP" || return 0
  i=0
  while _group_alive "$GROUP" && [ "$i" -lt 5 ]; do i=$((i + 1)); sleep 1; done
  ! _group_alive "$GROUP" || kill -s KILL -- "-$GROUP" 2>/dev/null || true
}

# SCARCE_KEYS: fetch the keys of resource $1 into _SCARCE_KEY_<n>, which is
# not exported, and their names into _SCARCE_VAR_<n>. Sets KEYS_N. On a
# failure sets NOTE and returns 1. No value is printed or logged.
_fetch_keys() {
  KEYS_N=0
  [ -n "$SCARCE_KEYS" ] || return 0
  while read -r k_res k_var k_cmd; do
    case "$k_res" in '' | '#'*) continue ;; esac
    [ "$k_res" = "$1" ] || continue
    k_rc=0
    k_val=$(sh -c "$k_cmd" 2> /dev/null < /dev/null) || k_rc=$?
    if [ "$k_rc" -ne 0 ] || [ -z "$k_val" ]; then
      k_val=
      NOTE="the key $k_var for resource $1 could not be had (its command exited $k_rc or printed nothing); the command was not started"
      return 1
    fi
    KEYS_N=$((KEYS_N + 1))
    eval "_SCARCE_KEY_$KEYS_N=\$k_val; _SCARCE_VAR_$KEYS_N=\$k_var"
    k_val=
  done << KEYS
$SCARCE_KEYS
KEYS
}

# Before a launch opens: every SCARCE_KEYS line is RESOURCE VARIABLE COMMAND.
_check_keys() {
  [ -n "$SCARCE_KEYS" ] || return 0
  while read -r k_res k_var k_cmd; do
    case "$k_res" in '' | '#'*) continue ;; esac
    case "$k_var" in
      '' | [0-9]* | *[!A-Za-z0-9_]*) _die "config: SCARCE_KEYS: '$k_var' is not a variable name (line: RESOURCE VARIABLE COMMAND)" ;;
    esac
    [ -n "$k_cmd" ] || _die "config: SCARCE_KEYS: $k_var has no command (line: RESOURCE VARIABLE COMMAND)"
  done << KEYS
$SCARCE_KEYS
KEYS
}

# In the launched command's subshell only: export the keys.
_export_keys() {
  k=1
  while [ "$k" -le "$KEYS_N" ]; do
    eval "k_var=\$_SCARCE_VAR_$k"
    eval "$k_var=\$_SCARCE_KEY_$k"
    export "${k_var?}"
    k=$((k + 1))
  done
}

_forget_keys() {
  k=1
  while [ "$k" -le "$KEYS_N" ]; do
    unset "_SCARCE_KEY_$k"
    k=$((k + 1))
  done
}

# Starts its arguments as a session leader, so that their group is their pid,
# also after they have ended and left others behind in it.
SETSID_PY='
import os, sys
try:
    os.setsid()
except OSError:
    pass
try:
    os.execvp(sys.argv[1], sys.argv[1:])
except OSError as e:
    sys.stderr.write("scarce-run: cannot start %s: %s\n" % (sys.argv[1], e.strerror))
    sys.exit(127 if e.errno == 2 else 126)
'

# Run CMD with its output in $LOG and wait for it. Sets RC. The command gets
# a process group of its own, so the time limit or a signal stops everything
# it started. Started as a session leader it has one in every shell. Job
# control (set -m), the fallback without python3, gives none in some shells
# when there is no terminal (dash), and then only the command itself is
# stopped.
_watch() {
  trap 'SIG=2; _stop_child' INT
  trap 'SIG=15; _stop_child' TERM
  trap 'SIG=1; _stop_child' HUP
  if command -v python3 > /dev/null 2>&1; then
    (_export_keys && exec python3 -c "$SETSID_PY" "$@") >> "$LOG" 2>&1 < /dev/null &
    CHILD=$!
    GROUP=$CHILD
  else
    set -m 2>/dev/null || true
    (_export_keys && exec "$@") >> "$LOG" 2>&1 < /dev/null &
    CHILD=$!
    set +m 2>/dev/null || true
    GROUP=$(ps -o pgid= -p "$CHILD" 2>/dev/null | tr -d ' ') || GROUP=
    [ "$GROUP" = "$CHILD" ] || GROUP=
  fi
  _forget_keys
  waited=0
  while [ "$SCARCE_RUN_TIMEOUT" -gt 0 ] && [ -z "$SIG" ] && kill -0 "$CHILD" 2>/dev/null; do
    waited=$((waited + 1))
    if [ "$waited" -gt "$SCARCE_RUN_TIMEOUT" ]; then
      TIMED_OUT=1
      _stop_child
      break
    fi
    sleep 1
  done
  set +e
  wait "$CHILD" 2>/dev/null
  RC=$?
  if [ -n "$SIG" ]; then
    wait "$CHILD" 2>/dev/null
    RC=$((128 + SIG))
    trap '' INT TERM HUP
  else
    trap - INT TERM HUP
  fi
  set -e
  [ -z "$SIG$TIMED_OUT" ] || _reap_group
  [ -z "$TIMED_OUT" ] || RC=124
  CHILD=
}

_cmd_run() {
  _opts "target kind resource question prediction change measure" "$@"
  shift "$ARGN"
  [ $# -gt 0 ] || _die "run: the command goes after --"
  _launch_opts
  _load_conf
  mkdir -p "$SCARCE_LOG_DIR" 2>/dev/null || _die "cannot create the log folder $SCARCE_LOG_DIR" 1
  _check_keys
  _gate_and_open
  LOG=$SCARCE_LOG_DIR/$ID.log
  {
    echo "=== scarce-run $ID $(_now)"
    echo "=== targets: $TARGETS | kind: $KIND | resource: $O_resource"
    echo "=== command: $*"
  } > "$LOG"
  SCARCE_RUN_ID=$ID
  SCARCE_TARGETS=$TARGETS
  SCARCE_LOG=$LOG
  SCARCE_STARTED_EPOCH=$(date +%s)
  export SCARCE_RUN_ID SCARCE_TARGETS SCARCE_LOG SCARCE_STARTED_EPOCH
  if _fetch_keys "$O_resource"; then
    [ "$KEYS_N" -eq 0 ] || echo "=== keys given: $KEYS_N (SCARCE_KEYS)" >> "$LOG"
    _watch "$@"
  else
    echo "=== not started: $NOTE" >> "$LOG"
    NO_KEY=1
    RC=126
  fi
  SCARCE_ENDED_EPOCH=$(date +%s)
  SCARCE_EXIT=$RC
  export SCARCE_ENDED_EPOCH SCARCE_EXIT
  echo "=== exit $RC" >> "$LOG"
  raw=
  if [ -n "$SCARCE_RESULT_CMD" ] && [ -z "$NO_KEY" ]; then
    raw=$(sh -c "$SCARCE_RESULT_CMD" 2>> "$LOG" < /dev/null) || echo "=== result command exited $?" >> "$LOG"
  fi
  printf '%s\n' "$raw" | _record "$O_measure"
  _launch "$ID"
  given=$(printf '%s\n' "$raw" | grep -c '[^[:space:]]' || true)
  [ "$given" -le "$L_TRIALS" ] || NOTE="$((given - L_TRIALS)) result line(s) ignored: not target<TAB>pass|fail|aborted<TAB>at<TAB>measure<TAB>reason"
  [ "$L_TRIALS" -gt 0 ] || _fallback "$RC" | _record "$O_measure"
  _launch "$ID"
  if [ -n "$O_measure" ] && [ "$L_TRIALS" -gt 1 ]; then
    NOTE="${NOTE:+$NOTE; }--measure not used: the launch has $L_TRIALS trials"
  fi
  _settle
  _append close "$ID" "" "" "" "" "" "" "" "" "" "" "" "exit=$RC"
  _verdict "$RC"
  exit "$VRC"
}

_cmd_check() {
  _opts "target kind resource question prediction change measure" "$@"
  shift "$ARGN"
  [ $# -eq 0 ] || _die "check takes no command"
  _launch_opts
  _load_conf
  _gate || exit "$REFUSED_RC"
  echo "allowed: kind=$O_kind resource=$O_resource"
  _state targets "$O_target"
}

_cmd_open() {
  _opts "target kind resource question prediction change" "$@"
  shift "$ARGN"
  [ $# -eq 0 ] || _die "open takes no command; use run to wrap one"
  _launch_opts
  _load_conf
  _gate_and_open
  echo "$ID"
}

_launch_id() { # the ID argument of trial / close / amend
  case "${1:-}" in
    -h | --help) _help; exit 0 ;;
    '' | -*) _die "the launch id comes first" ;;
  esac
  _word "$1" "the launch id"
  ID=$1
}

_cmd_trial() {
  _launch_id "$@"
  shift
  _opts "target result at measure note" "$@"
  _one_target trial
  case "$O_result" in pass | fail | aborted) ;; *) _die "--result must be pass, fail or aborted" ;; esac
  [ -z "$O_measure" ] || _number "$O_measure"
  _load_conf
  _launch "$ID"
  [ "$L_FOUND" = 1 ] || _die "no launch $ID in the ledger"
  [ "$L_CLOSED" = 0 ] || _die "launch $ID is closed; amend adds a graded number to it"
  KIND=$L_KIND
  printf '%s\t%s\t%s\t%s\t%s\n' "$O_target" "$O_result" "$(_clean "$O_at")" "$O_measure" "$(_clean "$O_note")" | _record ""
  _settle
  _state targets "$O_target"
}

_cmd_close() {
  _launch_id "$@"
  shift
  _opts "exit" "$@"
  case "$O_exit" in *[!0-9]*) _die "--exit must be a whole number" ;; esac
  _load_conf
  _launch "$ID"
  [ "$L_FOUND" = 1 ] || _die "no launch $ID in the ledger"
  [ "$L_CLOSED" = 0 ] || _die "launch $ID is already closed"
  KIND=$L_KIND
  TARGETS=$L_TARGETS
  if [ "$L_TRIALS" -eq 0 ]; then
    O_exit=${O_exit:--1}
    _fallback "$O_exit" | _record ""
  elif [ -z "$O_exit" ]; then
    if [ "$L_BAD" -eq 0 ]; then O_exit=0; else O_exit=1; fi
  fi
  _settle
  _append close "$ID" "" "" "" "" "" "" "" "" "" "" "" "exit=$O_exit"
  _verdict "$O_exit"
  exit "$VRC"
}

_cmd_amend() {
  _launch_id "$@"
  shift
  _opts "target measure note" "$@"
  _one_target amend
  [ -n "$O_measure" ] || _die "amend needs --measure"
  _number "$O_measure"
  _load_conf
  has=$(L_ID=$ID L_T=$O_target awk -F '\t' '$2 == "trial" && $3 == ENVIRON["L_ID"] && $5 == ENVIRON["L_T"] { n++ } END { print n + 0 }' "$(_src)")
  [ "$has" -gt 0 ] || _die "launch $ID has no trial for target $O_target"
  _append amend "$ID" "" "$O_target" "" "" "" "$O_measure" "" "" "" "" "" "$(_clean "$O_note")"
  echo "amended: launch $ID target $O_target measure=$O_measure"
}

_cmd_replan() {
  _opts "target approach note" "$@"
  _one_target replan
  case "$O_approach" in
    split | cheaper-tier | hand-demo | other) ;;
    *) _die "--approach must be split, cheaper-tier, hand-demo or other" ;;
  esac
  O_note=$(_clean "$O_note")
  [ "${#O_note}" -ge 20 ] || _die "replan needs --note of 20 characters or more: say what the different approach is"
  _load_conf
  _ensure_ledger
  _lock
  if ! _state replan "$O_target" >&2; then
    _unlock
    exit "$REFUSED_RC"
  fi
  _append replan "" "" "$O_target" "$O_approach" "" "" "" "" "" "" "" "" "$O_note"
  _unlock
  echo "re-plan recorded: $O_target ($O_approach)"
  _state targets "$O_target"
}

_cmd_unpark() {
  _opts "target note" "$@"
  _one_target unpark
  if [ "${SCARCE_RUN_HUMAN:-}" != 1 ]; then
    echo "refused: unpark is the human's decision (SCARCE_RUN_HUMAN=1). An agent takes another ready task: $RULE" >&2
    exit "$REFUSED_RC"
  fi
  O_note=$(_clean "$O_note")
  [ -n "$O_note" ] || _die "unpark needs --note"
  _load_conf
  _ensure_ledger
  _append unpark "" "" "$O_target" "" "" "" "" "" "" "" "" "" "$O_note"
  echo "unparked: $O_target"
  _state targets "$O_target"
}

_cmd_tier() {
  _opts "target tier result case note trust" "$@"
  _one_target tier
  _word "$O_tier" --tier
  O_note=$(_clean "$O_note")
  if [ -n "$O_trust" ]; then
    [ -z "$O_result$O_case" ] || _die "--trust takes --note only, not --result or --case"
    if [ "${SCARCE_RUN_HUMAN:-}" != 1 ]; then
      echo "refused: trusting a tier by hand is the human's decision (SCARCE_RUN_HUMAN=1). An agent clears it by reproducing the failure in the tier: $SELF tier --target $O_target --tier $O_tier --result fail ($RULE)" >&2
      exit "$REFUSED_RC"
    fi
    [ -n "$O_note" ] || _die "tier --trust needs --note"
    O_result=trust
  else
    case "$O_result" in pass | fail) ;; *) _die "--result must be pass or fail" ;; esac
    [ -z "$O_case" ] || O_note=$(_clean "case: $O_case${O_note:+; $O_note}")
  fi
  _load_conf
  _ensure_ledger
  _append tier "" "" "$O_target" "$O_tier" "$O_result" "" "" "" "" "" "" "" "$O_note"
  echo "tier recorded: $O_tier $O_result on $O_target"
  _state targets "$O_target"
}

_cmd_status() {
  _opts "target" "$@"
  _load_conf
  _state status "$O_target"
}

# The check at the resource. Prints nothing when it allows.
_cmd_verify() {
  _opts "resource command" "$@"
  _word "$O_resource" --resource
  [ "${SCARCE_RUN_HUMAN:-}" != 1 ] || exit 0
  _load_conf
  id=${SCARCE_RUN_ID:-}
  L_FOUND=0
  case "$id" in '' | *[[:space:]]*) ;; *) _launch "$id" ;; esac
  if [ -z "$id" ]; then
    why="SCARCE_RUN_ID is not set: this is not inside a launch"
  elif [ "$L_FOUND" != 1 ]; then
    why="SCARCE_RUN_ID=$id names no launch in the ledger $SCARCE_LEDGER"
  elif [ "$L_CLOSED" != 0 ]; then
    why="launch $id is closed"
  elif [ "$L_RESOURCE" != "$O_resource" ]; then
    why="launch $id is on resource $L_RESOURCE, not $O_resource"
  else
    exit 0
  fi
  echo "scarce-run: refused [verify] ${O_command:-this command} uses resource $O_resource, and $why. Fix: start it through the gate: $SELF run --target <target> --kind <kind> --resource $O_resource -- ${O_command:-<command>} ... ($RULE)" >&2
  exit "$REFUSED_RC"
}

SHIM_MARK="# scarce-run shim, written by scarce-run.sh shims: run that again to rewrite it, do not edit"

_is_shim() { [ -f "$1" ] && sed -n '2{p;q;}' "$1" 2>/dev/null | grep -q -x -F "$SHIM_MARK"; }

# The shim for command $1 on resource $2. SHIM_DIR, SHIM_ROOT and SHIM_SR are
# absolute and hold no single quote.
_shim() {
  cat << SHIM
#!/bin/sh
$SHIM_MARK
# $1 runs only inside a scarce-run launch on resource $2 (.agents/rules/scarce-runs.md).
# PATH without this folder, so that nothing verify runs comes back here.
rest=
set -f
IFS=:
for d in \$PATH; do
  case "\$d" in '' | '$SHIM_DIR') continue ;; esac
  [ "\$(cd "\$d" 2>/dev/null && pwd -P)" != '$SHIM_DIR' ] || continue
  rest=\${rest:+\$rest:}\$d
done
unset IFS
(PATH=\$rest && cd '$SHIM_ROOT' && exec sh '$SHIM_SR' verify --resource '$2' --command '$1') || exit
# The real $1: the first on that PATH that is not a shim (builtins only here).
real=
IFS=:
for d in \$rest; do
  [ -f "\$d/$1" ] && [ -x "\$d/$1" ] || continue
  line2=
  { read -r _ && read -r line2; } < "\$d/$1" 2>/dev/null || true
  [ "\$line2" != '$SHIM_MARK' ] || continue
  real=\$d/$1
  break
done
unset IFS
set +f
[ -n "\$real" ] || { echo "scarce-run shim: no $1 on PATH besides the shims" >&2; exit 127; }
exec "\$real" "\$@"
SHIM
}

# Each SCARCE_GUARD_COMMANDS line, "NAME<TAB>RESOURCE", after checking them all.
_guard_lines() {
  while read -r g_name g_res g_rest; do
    case "$g_name" in '' | '#'*) continue ;; esac
    case "$g_name" in
      .* | *[!A-Za-z0-9._+-]*) _die "config: SCARCE_GUARD_COMMANDS: '$g_name' is not a command name (line: NAME RESOURCE)" ;;
    esac
    [ -n "$g_res" ] && [ -z "$g_rest" ] || _die "config: SCARCE_GUARD_COMMANDS: the line for $g_name is not NAME RESOURCE"
    case "$g_res" in *"'"*) _die "config: SCARCE_GUARD_COMMANDS: a resource name with a quote: $g_res" ;; esac
    printf '%s\t%s\n' "$g_name" "$g_res"
  done << GUARD
$SCARCE_GUARD_COMMANDS
GUARD
}

_cmd_shims() {
  _opts "dir" "$@"
  [ -n "${O_dir:-}" ] || _die "shims needs --dir DIR"
  _load_conf
  lines=$(_guard_lines) || exit "$USAGE_RC"
  mkdir -p "$O_dir" 2>/dev/null || _die "cannot create $O_dir" 1
  SHIM_DIR=$(cd "$O_dir" && pwd -P)
  SHIM_SR=$(cd "$(dirname "$0")" && pwd -P)/$(basename "$0")
  SHIM_ROOT=$(cd "$SCARCE_REPO_ROOT" && pwd -P)
  case "$SHIM_DIR$SHIM_SR$SHIM_ROOT" in *"'"*) _die "a path with a single quote cannot go in a shim" ;; esac
  left=0
  names=" "
  while IFS="$TAB" read -r g_name g_res; do
    [ -n "$g_name" ] || continue
    names="$names$g_name "
    f=$SHIM_DIR/$g_name
    if [ -e "$f" ] && ! _is_shim "$f"; then
      echo "scarce-run: left $f as it is: it is not a shim that this script wrote" >&2
      left=1
      continue
    fi
    _shim "$g_name" "$g_res" > "$SHIM_DIR/.$g_name.$$.tmp" || _die "cannot write in $SHIM_DIR" 1
    chmod 755 "$SHIM_DIR/.$g_name.$$.tmp"
    mv -f "$SHIM_DIR/.$g_name.$$.tmp" "$f"
    echo "shim: $f (resource $g_res)"
  done << GUARD
$lines
GUARD
  for f in "$SHIM_DIR"/*; do
    case "$names" in *" ${f##*/} "*) continue ;; esac
    if _is_shim "$f"; then
      rm -f "$f"
      echo "removed: $f (no longer in SCARCE_GUARD_COMMANDS)"
    fi
  done
  if [ "$names" = " " ]; then
    echo "scarce-run: SCARCE_GUARD_COMMANDS lists no command" >&2
  else
    echo "Put $SHIM_DIR first on PATH, for agents and for the human alike."
  fi
  exit "$left"
}

trap _unlock EXIT
cmd=${1:-}
[ $# -eq 0 ] || shift
case "$cmd" in
  run) _cmd_run "$@" ;;
  check) _cmd_check "$@" ;;
  open) _cmd_open "$@" ;;
  trial) _cmd_trial "$@" ;;
  close) _cmd_close "$@" ;;
  amend) _cmd_amend "$@" ;;
  replan) _cmd_replan "$@" ;;
  unpark) _cmd_unpark "$@" ;;
  tier) _cmd_tier "$@" ;;
  status) _cmd_status "$@" ;;
  verify) _cmd_verify "$@" ;;
  shims) _cmd_shims "$@" ;;
  -h | --help | help) _help ;;
  *) _die "usage: scarce-run.sh run|check|open|trial|close|amend|replan|unpark|tier|status|verify|shims ... (--help for all of it)" ;;
esac
