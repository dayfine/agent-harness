#!/bin/sh
# harness: reusable
# notify.sh -- reach the human: one push per thing that needs them, deduped, and a record of
# what is still open.
#
# Scripts call this; an agent rarely should (.agents/rules/human-status.md). The board,
# dev/lib/status-board.sh, shows the open items. Setting up the Discord webhook, the phone and
# the hook, step by step: docs/notify-setup.md.
#
# Usage:
#   notify.sh send --kind needs-you|done|info [--project NAME] [--key KEY] [--quiet-min N]
#                   [--discord-json FILE] TEXT...
#       Record the message and push it to every configured sink. A TEXT of "-" reads stdin.
#       Only needs-you opens an item, which stays open until it is resolved. A message is
#       "suppressed" (recorded, not pushed) when KEY already has an open item, or was pushed
#       in the last N minutes (default 30; 0 turns the window off). Without --key the key is
#       a checksum of kind, project and text, so a loop that repeats itself is deduped too.
#       --project defaults to the name of the git repo of the current directory.
#       --discord-json FILE: the Discord sink posts this JSON body (a message with embeds, say)
#       in place of the plain line. The file must parse as one object with no key but content,
#       embeds, allowed_mentions and username, hold a content or an embed, and keep Discord's
#       limits (content 2,000 characters; 10 embeds; 6,000 characters over all embeds; title
#       256, description 4,096, 25 fields, field name 256, field value 1,024, footer text
#       2,048, author name 256). With no allowed_mentions it is posted with none allowed. A
#       file that fails any of this is not posted: the plain line goes instead, and stderr
#       says why. Every other sink, the attention file and the dedupe use TEXT.
#   notify.sh resolve --key KEY [--note TEXT]    close an open item
#   notify.sh list                               open needs-you items, oldest first
#   notify.sh test                               one test line to each sink; says which worked
#   notify.sh hook                               Claude Code hook mode (below)
#
# Sinks:
#   Discord  A webhook URL from NOTIFY_DISCORD_WEBHOOK_URL, else from the first line of
#            NOTIFY_DISCORD_WEBHOOK_FILE (default ~/.config/agent-harness/discord-webhook; keep
#            it chmod 600 and outside every repo). The environment variable wins when both
#            are set. The URL is a secret: it is read and used in a subshell with xtrace off
#            and reaches curl as a config on stdin, never as an argument, so it is in no
#            process list, trace, message or file this script writes. Content is cut to 1,900
#            characters; a pass is HTTP 204.
#   Desktop  macOS: osascript "display notification", title and text passed as arguments.
#            Linux: notify-send when installed. For needs-you only by default;
#            NOTIFY_DESKTOP=all for every kind, NOTIFY_DESKTOP=0 for none.
#   With no sink the message is still recorded, and send says so on stderr.
#
# Attention file: append-only TSV, header "time event key kind project text", events
# open | resolve | sent | suppressed. Every send adds one sent or suppressed line, and a
# needs-you that opens an item adds an open line first. Tabs and newlines in text become
# spaces. The directory is created with mode 700.
#
# Hook mode reads a Claude Code hook's JSON on stdin and prints nothing:
#   Notification                       send needs-you, key session:<session_id>, project = the
#                                      repo of cwd, text = the event's message (200 characters).
#                                      Types that ask for nothing (auth_success, agent_completed,
#                                      elicitation_complete, ...) are ignored. When the
#                                      session's entry in the live registry names its Remote
#                                      Control page (bridgeSessionId), " · <link>" follows the
#                                      text, so the answer is one tap away (python3 only).
#   UserPromptSubmit, PostToolUse,     the session moved on: resolve its open item, so the next
#   Stop, SessionEnd                   Notification of that session pushes again.
#   anything else, or bad JSON         exit 0, nothing done.
# Settings (.claude/settings.json of a project, or ~/.claude/settings.json for every project
# with the script's full path in place of $CLAUDE_PROJECT_DIR/dev/lib):
#   "hooks": {
#     "Notification": [{ "matcher": "permission_prompt|idle_prompt|elicitation_dialog|agent_needs_input",
#       "hooks": [{ "type": "command", "async": true,
#                   "command": "sh \"$CLAUDE_PROJECT_DIR/dev/lib/notify.sh\" hook" }] }],
#     "UserPromptSubmit": [{ "hooks": [{ "type": "command", "async": true,
#                   "command": "sh \"$CLAUDE_PROJECT_DIR/dev/lib/notify.sh\" hook" }] }],
#     "Stop": [{ "hooks": [{ "type": "command", "async": true,
#                   "command": "sh \"$CLAUDE_PROJECT_DIR/dev/lib/notify.sh\" hook" }] }]
#   }
#
# Environment:
#   NOTIFY_ATTENTION_FILE        attention file (default
#                                ${XDG_STATE_HOME:-~/.local/state}/agent-harness/attention.tsv)
#   NOTIFY_DISCORD_WEBHOOK_URL   webhook URL (wins over the file)
#   NOTIFY_DISCORD_WEBHOOK_FILE  file whose first line is the webhook URL
#   NOTIFY_DISCORD_MENTION       e.g. <@USER_ID>; put in front of needs-you messages only, and
#                                only then is that one user allowed to be pinged
#   NOTIFY_DESKTOP               needs-you (default) | all | 0
#   NOTIFY_DISCORD_LINK_PREVIEWS 1 to let Discord show a preview card under each link. By default
#                                every link in the plain line is written <URL> (and [text](<URL>)),
#                                which Discord shows as a link with no card.
#   NOTIFY_QUIET_MIN             default for --quiet-min (30)
#   NOTIFY_SESSIONS_DIR          the agent CLI's live registry, for the hook's link (default
#                                ${CLAUDE_CONFIG_DIR:-~/.claude}/sessions)
#   NOTIFY_CURL, NOTIFY_OSASCRIPT, NOTIFY_PYTHON, NOTIFY_NOW (epoch seconds)   for tests
#
# Needs: curl for Discord, and python3 or jq to build the JSON. Each missing tool skips its
# sink with one line.
# Exit codes: 0, also when a sink fails or is missing (one stderr line; the caller never
# fails because the human could not be reached); 4 usage error. Hook mode always exits 0.

set -u

ATTN=${NOTIFY_ATTENTION_FILE:-${XDG_STATE_HOME:-${HOME:-}/.local/state}/agent-harness/attention.tsv}
WEBHOOK_FILE=${NOTIFY_DISCORD_WEBHOOK_FILE:-${XDG_CONFIG_HOME:-${HOME:-}/.config}/agent-harness/discord-webhook}
SESSIONS_DIR=${NOTIFY_SESSIONS_DIR:-${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}/sessions}
CURL=${NOTIFY_CURL:-curl}
PYTHON=${NOTIFY_PYTHON:-python3}
QUIET_DEFAULT=${NOTIFY_QUIET_MIN:-30}
case ${NOTIFY_DISCORD_LINK_PREVIEWS:-0} in 1|on|yes) QUOTE_LINKS=0 ;; *) QUOTE_LINKS=1 ;; esac
NOW=${NOTIFY_NOW:-$(date +%s)}
TEXT_MAX=400        # characters of text kept in the attention file
DESKTOP_MAX=240     # characters of text in a desktop notification
HOOK_TEXT_MAX=200   # characters of a hook event's message
TAB=$(printf '\t')
CR=$(printf '\r')

_usage() {
  [ $# -eq 0 ] || echo "notify: $*" >&2
  cat >&2 <<'EOF'
usage: notify.sh send --kind needs-you|done|info [--project NAME] [--key KEY] [--quiet-min N]
                      [--discord-json FILE] TEXT...
       notify.sh resolve --key KEY [--note TEXT]
       notify.sh list | test | hook
EOF
  exit 4
}

# Epoch seconds -> 2026-01-31T12:00:00Z (BSD date, then GNU date).
_iso() {
  date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ
}

# 2026-01-31T12:00:00Z -> epoch seconds; empty when it does not parse.
_epoch() {
  date -u -j -f %Y-%m-%dT%H:%M:%SZ "$1" +%s 2>/dev/null || date -u -d "$1" +%s 2>/dev/null
}

# Seconds -> 42s, 17m, 3h05m, 2d04h.
_age() {
  if [ "$1" -lt 60 ]; then echo "${1}s"
  elif [ "$1" -lt 3600 ]; then echo "$(($1 / 60))m"
  elif [ "$1" -lt 86400 ]; then printf '%dh%02dm\n' $(($1 / 3600)) $(($1 % 3600 / 60))
  else printf '%dd%02dh\n' $(($1 / 86400)) $(($1 % 86400 / 3600))
  fi
}

# stdin -> one line: tabs, newlines and returns become spaces, other control characters go.
_flat() {
  tr '\t\n\r' '   ' | tr -d '\000-\010\013\014\016-\037\177'
}

# The attention file with its header, in a directory only the owner can read.
_ensure_file() {
  [ -f "$ATTN" ] && return 0
  dir=$(dirname "$ATTN")
  [ -d "$dir" ] || (umask 077; mkdir -p "$dir") 2>/dev/null || return 1
  (umask 077; printf 'time\tevent\tkey\tkind\tproject\ttext\n' >> "$ATTN") 2>/dev/null
}

# _record EVENT KEY KIND PROJECT TEXT
_record() {
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(_iso "$NOW")" "$1" "$2" "$3" "$4" "$5" >> "$ATTN" 2>/dev/null
}

# _key_state KEY CUTOFF -> open (the key has an open item), quiet (pushed at or after the
# CUTOFF time; an empty CUTOFF turns that off), or clear. The key goes through the
# environment because awk -v would rewrite its backslashes.
_key_state() {
  [ -f "$ATTN" ] || { echo clear; return 0; }
  K=$1 C=$2 awk -F '\t' '
    BEGIN { k = ENVIRON["K"]; c = ENVIRON["C"] }
    NR > 1 && $3 == k {
      if ($2 == "open") o = 1
      else if ($2 == "resolve") o = 0
      else if ($2 == "sent") s = $1
    }
    END {
      if (o) print "open"
      else if (c != "" && s != "" && (s "") >= (c "")) print "quiet"
      else print "clear"
    }' "$ATTN"
}

# Open items as "time<TAB>key<TAB>project<TAB>text", oldest first.
_open_items() {
  [ -f "$ATTN" ] || return 0
  awk -F '\t' '
    NR > 1 && $2 == "open" && !o[$3] { o[$3] = 1; t[$3] = $1; p[$3] = $5; x[$3] = $6; order[++n] = $3 }
    NR > 1 && $2 == "resolve" { o[$3] = 0 }
    END { for (i = 1; i <= n; i++) { k = order[i]; if (o[k]) { print t[k] "\t" k "\t" p[k] "\t" x[k]; o[k] = 0 } } }
  ' "$ATTN" | sort
}

# _project_of DIR FALLBACK -> the name of DIR's git repo, else FALLBACK.
_project_of() {
  top=""
  if command -v git >/dev/null 2>&1; then
    top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null)
  fi
  if [ -n "$top" ]; then basename "$top"; else echo "$2"; fi
}

# The JSON body is built by python3 or jq from arguments and stdin, never by pasting strings.
PY_BODY='
import json, re, sys
head, mention, uid, quote = sys.argv[1:5]
text = sys.stdin.buffer.read().decode("utf-8", "replace")
if quote == "1":
    text = re.sub(r"\]\((https?://[^\s)<>]+)\)", r"](<\1>)", text)
    text = re.sub(r"(?<!<)(https?://[^\s<>)\]]*[^\s<>)\].,;:!?])", r"<\1>", text)
content = ((mention + " ") if mention else "") + head + text
if not mention:
    allowed = {"parse": []}
elif uid:
    allowed = {"users": [uid]}
else:
    allowed = {"parse": ["users"]}
json.dump({"content": content[:1900], "allowed_mentions": allowed}, sys.stdout)
'
# Checks a --discord-json file against Discord's limits and prints the body to post; on a file
# that must not be posted, one line on stderr and exit 1.
PY_CHECK='
import json, sys
LIMITS = {"title": 256, "description": 4096}
def refuse(why):
    sys.stderr.write(why + "\n")
    sys.exit(1)
def size(value, most, what, needed=False):
    if value is None and not needed:
        return 0
    if not isinstance(value, str) or (needed and not value.strip()):
        refuse(what + " is not a text" if not isinstance(value, str) else what + " is empty")
    if len(value) > most:
        refuse("%s has %d characters, over %d" % (what, len(value), most))
    return len(value)
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        body = json.load(f)
except (OSError, ValueError):
    refuse("it does not parse as JSON")
if not isinstance(body, dict):
    refuse("it is not a JSON object")
extra = sorted(set(body) - {"content", "embeds", "allowed_mentions", "username"})
if extra:
    refuse("it has the key " + str(extra[0])[:40])
size(body.get("content"), 2000, "content")
size(body.get("username"), 80, "username")
embeds = body.get("embeds", [])
if not isinstance(embeds, list) or len(embeds) > 10:
    refuse("embeds is not a list of at most 10")
if not embeds and not body.get("content"):
    refuse("it has no content and no embed")
if not isinstance(body.get("allowed_mentions", {}), dict):
    refuse("allowed_mentions is not an object")
total = 0
for n, embed in enumerate(embeds, 1):
    if not isinstance(embed, dict):
        refuse("embed %d is not an object" % n)
    for key, most in LIMITS.items():
        total += size(embed.get(key), most, "embed %d %s" % (n, key))
    colour = embed.get("color")
    if colour is not None and (not isinstance(colour, int) or isinstance(colour, bool) or not 0 <= colour <= 0xFFFFFF):
        refuse("embed %d color is not a number from 0 to 16777215" % n)
    fields = embed.get("fields", [])
    if not isinstance(fields, list) or len(fields) > 25:
        refuse("embed %d fields is not a list of at most 25" % n)
    for field in fields:
        if not isinstance(field, dict):
            refuse("embed %d has a field that is not an object" % n)
        total += size(field.get("name"), 256, "embed %d field name" % n, True)
        total += size(field.get("value"), 1024, "embed %d field value" % n, True)
    for part, key, most in (("footer", "text", 2048), ("author", "name", 256)):
        if isinstance(embed.get(part), dict):
            total += size(embed[part].get(key), most, "embed %d %s %s" % (n, part, key))
        elif embed.get(part) is not None:
            refuse("embed %d %s is not an object" % (n, part))
if total > 6000:
    refuse("its embeds have %d characters, over 6000" % total)
body.setdefault("allowed_mentions", {"parse": []})
json.dump(body, sys.stdout)
'
# shellcheck disable=SC2016  # $head, $mention, $uid and $quote are jq's variables, not the shell's
JQ_BODY='
(if $quote == "1" then
   gsub("\\]\\((?<u>https?://[^\\s)<>]+)\\)"; "](<\(.u)>)")
   | gsub("(?<!<)(?<u>https?://[^\\s<>)\\]]*[^\\s<>)\\].,;:!?])"; "<\(.u)>")
 else . end) |
{ content: (((if $mention != "" then $mention + " " else "" end) + $head + .)[0:1900]),
  allowed_mentions: (if $mention == "" then {parse: []}
                     elif $uid != "" then {users: [$uid]}
                     else {parse: ["users"]} end) }
'

# _discord HEAD MENTION TEXT -> one line: ok | none (no webhook) | skipped (why) | failed (why).
# With DISCORD_JSON set (send --discord-json), that file is the body when PY_CHECK passes it.
# A subshell with xtrace off: the URL exists only here. curl takes it as a config on stdin,
# because an argument (--url "$url") would show in the process list for as long as curl runs.
# curl's own output is dropped, so no curl message can carry the URL either.
_discord() (
  set +x
  url=${NOTIFY_DISCORD_WEBHOOK_URL:-}
  if [ -z "$url" ] && [ -r "$WEBHOOK_FILE" ]; then
    # shellcheck disable=SC2012  # ls is the portable way to read a mode (stat differs by system)
    case $(ls -lnL "$WEBHOOK_FILE" 2>/dev/null | cut -c5,8) in
      --) ;;
      *) echo "notify: the webhook file is readable by group or others; chmod 600 it" >&2 ;;
    esac
    # read returns non-zero at a last line with no newline (pbpaste > file writes one) and
    # has still read the line, so its status says nothing about whether there is a URL.
    IFS= read -r url < "$WEBHOOK_FILE" || :
  fi
  # A pasted line may end in a carriage return and carry blanks; the second read trims them.
  url=${url%"$CR"}
  read -r url <<EOF || :
$url
EOF
  url=${url%"$CR"}
  [ -n "$url" ] || { echo none; exit 0; }
  case $url in
    https://*) ;;
    *) echo "failed (the webhook URL does not start with https://)"; exit 0 ;;
  esac
  if grep -q '["\\[:space:][:cntrl:]]' <<EOF
$url
EOF
  then
    echo "failed (the webhook URL has a quote, backslash or space in it)"
    exit 0
  fi
  command -v "$CURL" >/dev/null 2>&1 || { echo "skipped (curl not found)"; exit 0; }
  uid=$(printf '%s' "$2" | sed -n 's/^<@!\{0,1\}\([0-9]\{1,\}\)>$/\1/p')
  body=$(mktemp "${TMPDIR:-/tmp}/notify.XXXXXX") || { echo "failed (mktemp)"; exit 0; }
  if [ -n "${DISCORD_JSON:-}" ]; then
    if ! command -v "$PYTHON" >/dev/null 2>&1; then
      echo "notify: --discord-json not used (no python3 to check it); sending the plain text" >&2
    elif why=$("$PYTHON" -I -c "$PY_CHECK" "$DISCORD_JSON" 2>&1 > "$body"); then
      :
    else
      : > "$body"
      echo "notify: --discord-json not used ($(printf '%s' "$why" | head -n 1 | cut -c1-120)); sending the plain text" >&2
    fi
  fi
  if [ -s "$body" ]; then
    :
  elif command -v "$PYTHON" >/dev/null 2>&1; then
    printf '%s' "$3" | "$PYTHON" -I -c "$PY_BODY" "$1" "$2" "$uid" "$QUOTE_LINKS" > "$body" 2>/dev/null
  elif command -v jq >/dev/null 2>&1; then
    printf '%s' "$3" | jq -Rs --arg head "$1" --arg mention "$2" --arg uid "$uid" --arg quote "$QUOTE_LINKS" "$JQ_BODY" > "$body" 2>/dev/null
  else
    rm -f "$body"
    echo "skipped (neither python3 nor jq to build the JSON)"
    exit 0
  fi
  if [ ! -s "$body" ]; then
    rm -f "$body"
    echo "failed (could not build the JSON)"
    exit 0
  fi
  code=$("$CURL" -q --silent --max-time 10 --output /dev/null --write-out '%{http_code}' \
    --header 'Content-Type: application/json' --data-binary "@$body" --config - 2>/dev/null <<EOF
url = "$url"
EOF
  )
  rc=$?
  rm -f "$body"
  if [ "$rc" -ne 0 ]; then echo "failed (curl exit $rc)"
  else
    case $code in
      2[0-9][0-9]) echo ok ;;   # Discord answers 204 No Content
      *) echo "failed (http ${code:-?})" ;;
    esac
  fi
)

# _desktop TITLE TEXT -> ok | none | failed (why). Title and text are arguments to the
# AppleScript's run handler, never part of the script.
_desktop() {
  if [ -n "${NOTIFY_OSASCRIPT:-}" ] || [ "$(uname -s)" = Darwin ]; then
    osa=${NOTIFY_OSASCRIPT:-osascript}
    command -v "$osa" >/dev/null 2>&1 || { echo none; return 0; }
    if "$osa" -e 'on run argv' \
      -e 'display notification (item 2 of argv) with title (item 1 of argv)' \
      -e 'end run' "$1" "$2" >/dev/null 2>&1
    then echo ok; else echo "failed (osascript)"; fi
  elif command -v notify-send >/dev/null 2>&1; then
    if notify-send -- "$1" "$2" >/dev/null 2>&1; then echo ok; else echo "failed (notify-send)"; fi
  else
    echo none
  fi
}

_desktop_wanted() {
  case ${NOTIFY_DESKTOP:-needs-you} in
    0|off|no) return 1 ;;
    all) return 0 ;;
    *) [ "$1" = needs-you ] ;;
  esac
}

# _tally SINK RESULT: sort a sink's result into PUSHED (worked) or PROBLEMS.
_tally() {
  case $2 in
    ok) PUSHED="${PUSHED:+$PUSHED, }$1" ;;
    none) ;;
    *) PROBLEMS="${PROBLEMS:+$PROBLEMS; }$1 $2" ;;
  esac
}

# _push KIND PROJECT TEXT FLAT_TEXT: sets PUSHED and PROBLEMS.
_push() {
  PUSHED=""
  PROBLEMS=""
  case $1 in
    needs-you) title="[needs you]" ;;
    *) title="[$1]" ;;
  esac
  head="$title "
  if [ "$2" != - ]; then
    title="$title $2"
    head="$title: "
  fi
  mention=""
  [ "$1" = needs-you ] && mention=${NOTIFY_DISCORD_MENTION:-}
  _tally discord "$(_discord "$head" "$mention" "$3")"
  if _desktop_wanted "$1"; then
    _tally desktop "$(_desktop "$title" "$(printf '%s' "$4" | cut -c1-"$DESKTOP_MAX")")"
  fi
}

# _send KIND PROJECT KEY QUIET_MIN TEXT
_send() {
  s_kind=$1
  s_quiet=$4
  s_text=$5
  s_flat=$(printf '%s' "$s_text" | _flat | cut -c1-"$TEXT_MAX")
  s_project=$(printf '%s' "$2" | _flat | cut -c1-60)
  [ -n "$s_project" ] || s_project=-
  s_key=$(printf '%s' "$3" | _flat | cut -c1-120)
  [ -n "$s_key" ] || s_key="auto:$(printf '%s|%s|%s' "$s_kind" "$s_project" "$s_flat" | cksum | cut -d ' ' -f 1)"
  _ensure_file || echo "notify: cannot write the attention file; pushing with no record" >&2

  cutoff=""
  [ "$s_quiet" -gt 0 ] && cutoff=$(_iso $((NOW - s_quiet * 60)))
  state=$(_key_state "$s_key" "$cutoff")
  if [ "$state" = open ]; then
    _record suppressed "$s_key" "$s_kind" "$s_project" "$s_flat"
    echo "notify: suppressed, this key already has an open item ($s_key)"
    return 0
  fi
  # A need is on the board from here, pushed or not.
  [ "$s_kind" = needs-you ] && _record open "$s_key" "$s_kind" "$s_project" "$s_flat"
  if [ "$state" = quiet ]; then
    _record suppressed "$s_key" "$s_kind" "$s_project" "$s_flat"
    echo "notify: suppressed, this key was pushed in the last $s_quiet min ($s_key)"
    return 0
  fi

  _push "$s_kind" "$s_project" "$s_text" "$s_flat"
  if [ -n "$PUSHED" ]; then
    _record sent "$s_key" "$s_kind" "$s_project" "$s_flat"
    echo "notify: sent by $PUSHED ($s_key)"
    [ -z "$PROBLEMS" ] || echo "notify: $PROBLEMS" >&2
  else
    _record suppressed "$s_key" "$s_kind" "$s_project" "$s_flat"
    if [ -n "$PROBLEMS" ]; then
      echo "notify: not pushed, $PROBLEMS; recorded only ($s_key)" >&2
    else
      echo "notify: no sink configured; recorded only ($s_key)" >&2
    fi
  fi
  return 0
}

_send_cmd() {
  kind=""
  project=""
  key=""
  quiet=$QUIET_DEFAULT
  DISCORD_JSON=""
  while [ $# -gt 0 ]; do
    case $1 in
      --discord-json) [ $# -ge 2 ] || _usage "--discord-json needs a file"; DISCORD_JSON=$2; shift 2 ;;
      --kind) [ $# -ge 2 ] || _usage "--kind needs a value"; kind=$2; shift 2 ;;
      --project) [ $# -ge 2 ] || _usage "--project needs a value"; project=$2; shift 2 ;;
      --key) [ $# -ge 2 ] || _usage "--key needs a value"; key=$2; shift 2 ;;
      --quiet-min) [ $# -ge 2 ] || _usage "--quiet-min needs a value"; quiet=$2; shift 2 ;;
      --) shift; break ;;
      -) break ;;
      -*) _usage "unknown option $1 (put -- before a text that starts with -)" ;;
      *) break ;;
    esac
  done
  case $kind in
    needs-you|done|info) ;;
    *) _usage "--kind must be needs-you, done or info" ;;
  esac
  case $quiet in
    ''|*[!0-9]*) _usage "--quiet-min must be a whole number of minutes" ;;
  esac
  if [ $# -eq 1 ] && [ "$1" = - ]; then text=$(cat); else text="$*"; fi
  [ -n "$text" ] || _usage "no text"
  [ -n "$project" ] || project=$(_project_of . -)
  _send "$kind" "$project" "$key" "$quiet" "$text"
}

_resolve_cmd() {
  key=""
  note=""
  while [ $# -gt 0 ]; do
    case $1 in
      --key) [ $# -ge 2 ] || _usage "--key needs a value"; key=$2; shift 2 ;;
      --note) [ $# -ge 2 ] || _usage "--note needs a value"; note=$2; shift 2 ;;
      *) _usage "unknown argument $1" ;;
    esac
  done
  [ -n "$key" ] || _usage "resolve needs --key"
  key=$(printf '%s' "$key" | _flat | cut -c1-120)
  if [ "$(_key_state "$key" "")" = open ]; then
    _record resolve "$key" needs-you - "$(printf '%s' "$note" | _flat | cut -c1-"$TEXT_MAX")"
    echo "notify: resolved ($key)"
  else
    echo "notify: no open item with this key ($key)" >&2
  fi
}

_list_cmd() {
  _open_items | while IFS=$TAB read -r t k p x; do
    e=$(_epoch "$t")
    if [ -n "$e" ]; then a=$(_age $((NOW - e))); else a="?"; fi
    printf '%6s  %s  %s  [%s]\n' "$a" "$p" "$x" "$k"
  done
}

_test_cmd() {
  r=$(_discord "[info] " "" "notify.sh test: this sink works")
  case $r in
    none) echo "discord: not configured" ;;
    *) echo "discord: $r" ;;
  esac
  case ${NOTIFY_DESKTOP:-needs-you} in
    0|off|no) echo "desktop: off (NOTIFY_DESKTOP=${NOTIFY_DESKTOP})" ;;
    *)
      r=$(_desktop "[info] notify.sh" "test: this sink works")
      case $r in
        none) echo "desktop: not available" ;;
        *) echo "desktop: $r" ;;
      esac
      ;;
  esac
}

# One field per line: event, session, notification type, cwd, message. Exits 1 on anything
# that is not a JSON object.
PY_HOOK='
import json, sys
try:
    d = json.loads(sys.stdin.buffer.read().decode("utf-8", "replace"))
except ValueError:
    sys.exit(1)
if not isinstance(d, dict):
    sys.exit(1)
def field(key, cap):
    v = d.get(key)
    return " ".join(v.split())[:cap] if isinstance(v, str) else ""
for key, cap in (("hook_event_name", 40), ("session_id", 100), ("notification_type", 40),
                 ("cwd", 4000), ("message", int(sys.argv[1]))):
    print(field(key, cap))
# The Remote Control page of the session, when its entry in the live registry names one. An
# entry may carry data after its JSON object, and every field is optional.
import os, re
link = ""
try:
    names = os.listdir(sys.argv[2]) if d.get("hook_event_name") == "Notification" else []
except OSError:
    names = []
for name in names:
    if not name.endswith(".json"):
        continue
    try:
        with open(os.path.join(sys.argv[2], name), encoding="utf-8", errors="replace") as f:
            entry = json.JSONDecoder().raw_decode(f.read().lstrip())[0]
    except (OSError, ValueError):
        continue
    if isinstance(entry, dict) and entry.get("sessionId") == d.get("session_id"):
        bridge = entry.get("bridgeSessionId")
        if isinstance(bridge, str) and re.match(r"^session_[A-Za-z0-9]+$", bridge):
            link = "https://claude.ai/code/" + bridge
print(link)
'
# shellcheck disable=SC2016  # $cap is jq's variable
JQ_HOOK='
def field: if type == "string" then gsub("\\s+"; " ") else "" end;
if type == "object" then
  (.hook_event_name | field), (.session_id | field), (.notification_type | field),
  (.cwd | field), (.message | field | .[0:($cap | tonumber)])
else error("not an object") end
'

_hook_cmd() {
  payload=$(cat)
  if command -v "$PYTHON" >/dev/null 2>&1; then
    fields=$(printf '%s' "$payload" | "$PYTHON" -I -c "$PY_HOOK" "$HOOK_TEXT_MAX" "$SESSIONS_DIR") || return 0
  elif command -v jq >/dev/null 2>&1; then
    fields=$(printf '%s' "$payload" | jq -r --arg cap "$HOOK_TEXT_MAX" "$JQ_HOOK") || return 0
  else
    return 0
  fi
  {
    IFS= read -r h_event
    IFS= read -r h_session
    IFS= read -r h_type
    IFS= read -r h_cwd
    IFS= read -r h_message
    IFS= read -r h_link || :
  } <<EOF
$fields
EOF
  [ -n "${h_session:-}" ] || return 0
  case ${h_event:-} in
    Notification)
      case ${h_type:-} in
        auth_success|elicitation_complete|elicitation_response|agent_completed|quota_auto_resume_fired)
          return 0 ;;
      esac
      [ -n "${h_message:-}" ] || h_message="a session is waiting for you"
      h_project=-
      [ -n "${h_cwd:-}" ] && h_project=$(_project_of "$h_cwd" "$(basename "$h_cwd")")
      case ${h_link:-} in
        https://claude.ai/code/session_*) h_message="$h_message · $h_link" ;;
      esac
      _send needs-you "$h_project" "session:$h_session" "$QUIET_DEFAULT" "$h_message"
      ;;
    UserPromptSubmit|PostToolUse|Stop|SessionEnd)
      if [ "$(_key_state "session:$h_session" "")" = open ]; then
        _record resolve "session:$h_session" needs-you - "session moved on (${h_event})"
      fi
      ;;
  esac
  return 0
}

case $QUIET_DEFAULT in
  ''|*[!0-9]*) QUIET_DEFAULT=30 ;;
esac

cmd=${1:-}
[ $# -eq 0 ] || shift
case $cmd in
  send) _send_cmd "$@" ;;
  resolve) _resolve_cmd "$@" ;;
  list) _list_cmd ;;
  test) _test_cmd ;;
  hook) _hook_cmd >/dev/null 2>&1 ;;
  -h|--help) sed -n '3,/^$/p' "$0" | sed 's/^# \{0,1\}//' ;;
  *) _usage ;;
esac
exit 0
