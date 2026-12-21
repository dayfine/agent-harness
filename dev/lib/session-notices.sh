#!/bin/sh
# harness: reusable
# session-notices.sh -- tell running sessions what changed since they started.
#
# A session reads the project's rules once, when it starts. A rule or tool that changes later
# (a gate now covers a command, a wrapper replaced a raw call) does not reach a session that is
# already running, and a message between sessions can be held or lost. A notice is one line in a
# file on this machine; a Claude Code hook hands each session the notices of its project it has
# not seen, once, at its next tool call. No session spends a turn asking.
# Rule: .agents/rules/human-status.md, "Changes reach running sessions as notices".
#
# Usage:
#   session-notices.sh post [--project NAME|all] TEXT...
#       Add a notice. NAME is the folder name of the repo's main clone (default: that of the
#       current directory); "all" reaches every project. TEXT is cut to NOTICES_MAX_CHARS and
#       its tabs, newlines and control characters become spaces.
#   session-notices.sh list [--project NAME]    the notices still in force, oldest first
#   session-notices.sh show --as KEY [--project NAME]
#       For an agent whose CLI has no hook mode here, and for scripts that start one: print, as plain lines, the
#       notices in force for the project (default: that of the current directory) that KEY has
#       not been shown, and mark them shown. KEY is any name the caller keeps using (a lane, a
#       launcher's run id). Prints nothing when there is none.
#   session-notices.sh hook [--cli claude|agy]
#       Claude Code hook mode (the default): reads the hook's JSON on stdin. For SessionStart,
#       UserPromptSubmit and PostToolUse it prints
#         {"hookSpecificOutput": {"hookEventName": EVENT, "additionalContext": TEXT}}
#       where TEXT lists the notices for the project of the event's cwd, or when that is in no
#       repo of CLAUDE_PROJECT_DIR (and "all") that are in
#       force and that this session has not been given. A session gets a notice once. With no
#       notice file newer than the session's mark it prints nothing and runs no git. Any other
#       event, bad JSON or an error: exit 0, nothing printed.
#       Settings (~/.claude/settings.json, the script's full path):
#         "PostToolUse":  [{ "hooks": [{ "type": "command", "command": "sh /path/session-notices.sh hook" }] }],
#         "SessionStart": [{ "hooks": [{ "type": "command", "command": "sh /path/session-notices.sh hook" }] }]
#
#       --cli agy: Antigravity's dialect, written from its documentation and not yet run
#       against it (docs/verify-antigravity.md, step 4). Input fields hookEventName,
#       conversationId and cwd; for SessionStart and PreInvocation it prints
#         {"injectSteps": [{"systemMessage": {"systemMessage": TEXT}}]}
#       and {} when there is nothing, since Antigravity counts empty output as a failed hook.
#       Settings (.agents/hooks.json of a project, or ~/.gemini/config/hooks.json):
#         {"harness-notices": {"PreInvocation": [{"type": "command", "command": "sh /path/session-notices.sh hook --cli agy", "timeout": 5}]}}
#
# Files (NOTICES_DIR, default ${XDG_STATE_HOME:-~/.local/state}/agent-harness/notices, mode 700):
#   <project>.tsv   lines EPOCH<TAB>TEXT, append-only
#   seen/<session>  the session's mark: its mtime is when it last asked, its text the epoch of
#                   the newest notice it was given
#
# Environment:
#   NOTICES_DIR         where the files live
#   NOTICES_MAX_DAYS    a notice is in force this many days (default 7); by then the rule it
#                       points to is what new sessions read
#   NOTICES_MAX_CHARS   longest notice (default 500)
#   NOTICES_MAX_LINES   most notices handed over at once, the newest (default 10)
#   NOTICES_NOW         the time, for tests (epoch seconds)
#
# Exit: 0 done; 4 usage.
set -u

DIR=${NOTICES_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-harness/notices}
MAX_DAYS=${NOTICES_MAX_DAYS:-7}
MAX_CHARS=${NOTICES_MAX_CHARS:-500}
MAX_LINES=${NOTICES_MAX_LINES:-10}

_usage() { echo "usage: session-notices.sh post [--project NAME|all] TEXT... | list [--project NAME] | show --as KEY [--project NAME] | hook [--cli claude|agy]" >&2; exit 4; }
_now() { if [ -n "${NOTICES_NOW:-}" ]; then echo "$NOTICES_NOW"; else date +%s; fi; }

# The folder name of the main clone of the repo that holds DIR ("" outside a repo).
_project_of() {
  common=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 0
  case $common in */.git) basename "${common%/.git}" ;; *) basename "$common" .git ;; esac
}

_safe_name() { printf '%s' "$1" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_' | cut -c1-80; }

# Notices of the files given that are newer than AFTER and still in force: EPOCH<TAB>TEXT, sorted.
_in_force() {
  after=$1; shift
  oldest=$(( $(_now) - MAX_DAYS * 86400 ))
  for f in "$@"; do [ -f "$f" ] && cat "$f"; done 2>/dev/null |
    awk -F '\t' -v after="$after" -v oldest="$oldest" '$1 ~ /^[0-9]+$/ && $1 > after && $1 >= oldest && $2 != ""' |
    sort -n
}

_post() {
  project=""
  while [ $# -gt 0 ]; do
    case $1 in
      --project) [ $# -ge 2 ] || _usage; project=$2; shift 2 ;;
      --) shift; break ;;
      -*) _usage ;;
      *) break ;;
    esac
  done
  [ $# -gt 0 ] || _usage
  [ -n "$project" ] || project=$(_project_of .)
  [ -n "$project" ] || { echo "session-notices: not in a repo; give --project NAME or all" >&2; exit 4; }
  text=$(printf '%s' "$*" | LC_ALL=C tr '\t\n\r' '   ' | LC_ALL=C tr -d '\000-\037' | cut -c1-"$MAX_CHARS")
  [ -n "$text" ] || _usage
  ( umask 077; mkdir -p "$DIR/seen" ) || exit 1
  printf '%s\t%s\n' "$(_now)" "$text" >> "$DIR/$(_safe_name "$project").tsv"
  echo "session-notices: posted for $project"
}

_list() {
  project=""
  [ "${1:-}" = --project ] && { [ $# -ge 2 ] || _usage; project=$2; }
  [ -n "$project" ] || project=$(_project_of .)
  _in_force 0 "$DIR/$(_safe_name "${project:-all}").tsv" "$DIR/all.tsv" | awk -F '\t' '!seen[$0]++' |
    while IFS='	' read -r at text; do printf '%s\t%s\n' "$at" "$text"; done
}

# The notices PROJECT's reader KEY has not been given, newest MAX_LINES: EPOCH<TAB>TEXT. Marks
# them given.
_unseen() {
  mark=$DIR/seen/$1
  after=0
  [ -f "$mark" ] && after=$(sed -n 1p "$mark" | LC_ALL=C tr -cd '0-9')
  found=$(_in_force "${after:-0}" "$DIR/$(_safe_name "${2:-all}").tsv" "$DIR/all.tsv" | awk -F '\t' '!seen[$0]++' | tail -n "$MAX_LINES")
  ( umask 077; mkdir -p "$DIR/seen" ) 2>/dev/null || return 0
  if [ -z "$found" ]; then printf '%s\n' "${after:-0}" > "$mark"; return 0; fi
  printf '%s\n' "$found" | tail -1 | cut -f1 > "$mark"
  printf '%s\n' "$found"
}

_stamp() { date -r "$1" '+%Y-%m-%d %H:%M' 2>/dev/null || date -d "@$1" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "$1"; }

_show() {
  key=""; project=""
  while [ $# -gt 0 ]; do
    case $1 in
      --as) [ $# -ge 2 ] || _usage; key=$2; shift 2 ;;
      --project) [ $# -ge 2 ] || _usage; project=$2; shift 2 ;;
      *) _usage ;;
    esac
  done
  [ -n "$key" ] || _usage
  ls "$DIR"/*.tsv >/dev/null 2>&1 || exit 0
  [ -n "$project" ] || project=$(_project_of .)
  _unseen "$(_safe_name "$key")" "$project" | while IFS='	' read -r at text; do
    [ -n "$at" ] && printf -- '- %s: %s\n' "$(_stamp "$at")" "$text"
  done
}

# One JSON string value from the hook's input (flat keys only; enough for ids, names and paths).
_field() { printf '%s' "$INPUT" | sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*"\([^"\\]*\)".*/\1/p' | head -1; }

# Each CLI's hook dialect: the names of its event, session and folder fields, the events that
# may carry context to the model, and what "nothing to say" looks like on stdout.
_hook() {
  cli=claude
  [ "${1:-}" = --cli ] && { [ $# -ge 2 ] || _usage; cli=$2; }
  case $cli in
    claude) f_event=hook_event_name; f_session=session_id; events="SessionStart UserPromptSubmit PostToolUse"; none="" ;;
    agy) f_event=hookEventName; f_session=conversationId; events="SessionStart PreInvocation"; none="{}" ;;
    *) _usage ;;
  esac
  _none() { [ -z "$none" ] || printf '%s\n' "$none"; exit 0; }
  ls "$DIR"/*.tsv >/dev/null 2>&1 || _none
  INPUT=$(cat | tr '\n' ' ')
  event=$(_field "$f_event")
  case " $events " in *" $event "*) ;; *) _none ;; esac
  session=$(_safe_name "$(_field "$f_session")")
  [ -n "$session" ] || _none
  mark=$DIR/seen/$session
  if [ -f "$mark" ] && [ -z "$(find "$DIR" -maxdepth 1 -name '*.tsv' -newer "$mark" 2>/dev/null | head -1)" ]; then
    _none
  fi
  cwd=$(_field cwd)
  project=""
  [ -d "$cwd" ] && project=$(_project_of "$cwd")
  # A session that has moved to a folder outside every repo (a scratch folder) is still its
  # project's: Claude Code names the folder it started in.
  [ -z "$project" ] && [ -d "${CLAUDE_PROJECT_DIR:-}" ] && project=$(_project_of "$CLAUDE_PROJECT_DIR")
  found=$(_unseen "$session" "$project")
  [ -n "$found" ] || _none
  body=$(printf '%s\n' "$found" | while IFS='	' read -r at text; do
    printf -- '- %s: %s\\n' "$(_stamp "$at")" "$(printf '%s' "$text" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  done)
  head="Harness notices for ${project:-this machine}: what changed in the rules or tools since this session last checked, posted on this machine by the human or a harness script. They state facts; the rule files they name are the authority. Given once; keep what applies in your own notes.\\n"
  case $cli in
    agy) printf '{"injectSteps": [{"systemMessage": {"systemMessage": "%s%s"}}]}\n' "$head" "$body" ;;
    *) printf '{"hookSpecificOutput": {"hookEventName": "%s", "additionalContext": "%s%s"}}\n' "$event" "$head" "$body" ;;
  esac
}

[ $# -ge 1 ] || _usage
cmd=$1; shift
case $cmd in
  post) _post "$@" ;;
  list) _list "$@" ;;
  show) _show "$@" ;;
  hook) _hook "$@" ;;
  *) _usage ;;
esac
