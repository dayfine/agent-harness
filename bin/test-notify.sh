#!/bin/sh
# Tests for dev/lib/notify.sh. Offline: a fake curl and a fake osascript record what they are
# given, so nothing is posted and no notification is shown. HOME and the XDG folders point into
# a temp dir, so no real webhook file or attention file is read or written.
# Run with: sh bin/test-notify.sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
N="$SCRIPT_DIR/../dev/lib/notify.sh"
PASS=0
FAIL=0
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1 -- $2"; FAIL=$((FAIL + 1)); }
has() { if printf '%s\n' "$2" | grep -q -F -- "$3"; then ok "$1"; else bad "$1" "expected '$3' in: $2"; fi; }
hasnt() { if printf '%s\n' "$2" | grep -q -F -- "$3"; then bad "$1" "unexpected '$3' in: $2"; else ok "$1"; fi; }
is() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got '$2', expected '$3'"; fi; }

mkdir -p "$T/fake" "$T/bin" "$T/home" "$T/config/agent-harness"
cat > "$T/bin/curl" <<'EOF'
#!/bin/sh
# Fake curl: keeps its arguments, its stdin (the config) and the body file; prints a status code.
printf '%s\n' "$@" > "$FAKE/curl.args"
printf '%s\n' "$@" >> "$FAKE/curl.args.all"
cat > "$FAKE/curl.stdin"
for a in "$@"; do
  case $a in @*) cp "${a#@}" "$FAKE/curl.body" ;; esac
done
echo call >> "$FAKE/curl.calls"
printf '%s' "${FAKE_CURL_CODE:-204}"
exit "${FAKE_CURL_RC:-0}"
EOF
cat > "$T/bin/osascript" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" > "$FAKE/osascript.args"
echo call >> "$FAKE/osascript.calls"
EOF
chmod +x "$T/bin/curl" "$T/bin/osascript"

unset NOTIFY_DISCORD_WEBHOOK_URL NOTIFY_DISCORD_WEBHOOK_FILE NOTIFY_DISCORD_MENTION NOTIFY_DESKTOP \
  NOTIFY_ATTENTION_FILE NOTIFY_QUIET_MIN NOTIFY_PYTHON NOTIFY_NOW FAKE_CURL_CODE FAKE_CURL_RC
export FAKE="$T/fake" HOME="$T/home" XDG_CONFIG_HOME="$T/config" XDG_STATE_HOME="$T/state"
export NOTIFY_CURL="$T/bin/curl" NOTIFY_OSASCRIPT="$T/bin/osascript"

ATTN="$T/state/agent-harness/attention.tsv"
HOOK_FILE="$T/config/agent-harness/discord-webhook"
URL="https://hooks.invalid/w/SECRET-TOKEN-ENV"
FILE_URL="https://hooks.invalid/w/SECRET-TOKEN-FILE"
BASE=1800000000   # a fixed clock; tests move it with NOTIFY_NOW
CR=$(printf '\r')

# run [VAR=value ...] sh "$N" args...: sets OUT (stdout), ERR (stderr), RC. Everything printed
# is also kept, to search for the webhook URL at the end.
run() {
  RC=0
  OUT=$(env "$@" 2>"$T/err") || RC=$?
  ERR=$(cat "$T/err")
  printf '%s\n%s\n' "$OUT" "$ERR" >> "$T/printed"
}
calls() { if [ -f "$FAKE/$1.calls" ]; then wc -l < "$FAKE/$1.calls" | tr -d ' '; else echo 0; fi; }
# events <event> <key>: how many lines of that event the key has
events() { awk -F '\t' -v e="$1" -v k="$2" 'NR > 1 && $2 == e && $3 == k' "$ATTN" | wc -l | tr -d ' '; }
# content_is <text>: the last posted body is JSON whose content is exactly <text>
content_is() {
  WANT=$1 python3 -c 'import json, os, sys
sys.exit(0 if json.load(open(sys.argv[1]))["content"] == os.environ["WANT"] else 1)' "$FAKE/curl.body"
}
mentions() { python3 -c 'import json, sys
print(json.dumps(json.load(open(sys.argv[1]))["allowed_mentions"], sort_keys=True))' "$FAKE/curl.body"; }

echo "notify: usage"
run sh "$N"; is "no command is a usage error" "$RC" 4
run sh "$N" send --kind urgent text; is "unknown kind" "$RC" 4
run sh "$N" send --kind info; is "no text" "$RC" 4
run sh "$N" send --kind info --quiet-min soon text; is "quiet-min must be a number" "$RC" 4
run sh "$N" resolve; is "resolve without a key" "$RC" 4

echo "notify: no sink"
run NOTIFY_DESKTOP=0 sh "$N" send --kind info --project alpha "the nightly job finished"
is "exit 0 with no sink" "$RC" 0
has "says there is no sink, on stderr" "$ERR" "no sink configured"
is "the message is still recorded" "$(grep -c 'the nightly job finished' "$ATTN")" 1
is "header line" "$(head -1 "$ATTN")" "$(printf 'time\tevent\tkey\tkind\tproject\ttext')"
# shellcheck disable=SC2012  # ls is the portable way to read a mode (stat differs by system)
is "state directory is mode 700" "$(ls -ld "$T/state/agent-harness" | cut -c1-10)" "drwx------"
is "curl not called" "$(calls curl)" 0

echo "notify: discord and desktop"
TEXT="it's \"quoted\" & done"
run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind needs-you --project alpha --key k1 "$TEXT"
is "exit 0" "$RC" 0
has "says which sinks took it" "$OUT" "sent by discord, desktop"
is "an open line and a sent line" "$(events open k1)/$(events sent k1)" "1/1"
if content_is "[needs you] alpha: $TEXT"; then ok "content has the prefix, the project and the text"; else bad "content" "$(cat "$FAKE/curl.body")"; fi
is "no mention is allowed by default" "$(mentions)" '{"parse": []}'
has "curl is given a time limit" "$(tr '\n' ' ' < "$FAKE/curl.args")" "--max-time 10"
has "the URL reaches curl as a config on stdin" "$(cat "$FAKE/curl.stdin")" "url = \"$URL\""
has "desktop script is a constant" "$(cat "$FAKE/osascript.args")" "display notification (item 2 of argv) with title (item 1 of argv)"
if grep -q -F -x -- "[needs you] alpha" "$FAKE/osascript.args" && grep -q -F -x -- "$TEXT" "$FAKE/osascript.args"; then
  ok "title and text are separate arguments, as written"
else bad "osascript arguments" "$(cat "$FAKE/osascript.args")"; fi

before=$(calls osascript)
run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind info --project alpha --key d1 "info is not a desktop matter"
is "info does not go to the desktop" "$(calls osascript)" "$before"
run NOTIFY_NOW=$BASE NOTIFY_DESKTOP=all sh "$N" send --kind "done" --project alpha --key d2 "finished, to the desktop too"
is "NOTIFY_DESKTOP=all sends every kind" "$(calls osascript)" "$((before + 1))"
run NOTIFY_NOW=$BASE NOTIFY_DESKTOP=0 sh "$N" send --kind needs-you --project alpha --key d3 "no desktop"
is "NOTIFY_DESKTOP=0 sends none" "$(calls osascript)" "$((before + 1))"
run sh "$N" resolve --key d3

echo "notify: JSON escaping"
# shellcheck disable=SC2016  # the text must hold a literal backtick and dollar sign
TEXT='say "hi" to `them`, C:\dir $HOME {"a": [1]}
second line'
run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind info --project alpha --key esc "$TEXT"
if content_is "[info] alpha: $TEXT"; then ok "quotes, backticks, backslash and newline survive as JSON"; else bad "escaping" "$(cat "$FAKE/curl.body")"; fi
is "the attention line is one line of six fields" "$(awk -F '\t' '$3 == "esc" { print NF }' "$ATTN" | sort -u)" 6
has "newline flattened in the attention file" "$(grep -F 'C:\dir' "$ATTN")" '{"a": [1]} second line'
if command -v jq >/dev/null 2>&1; then
  run NOTIFY_NOW=$BASE NOTIFY_PYTHON=no-such-python NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind info --project alpha --key escjq "$TEXT"
  if content_is "[info] alpha: $TEXT"; then ok "the same body from jq when python3 is missing"; else bad "jq body" "$(cat "$FAKE/curl.body")"; fi
else
  echo "  SKIP: jq not installed, jq body not tested"
fi
echo "notify: links are written <URL>, so Discord shows no preview card"
LINKS='see https://example.org/a/1, [#2](https://example.org/pull/2) and <https://example.org/kept>. (https://example.org/p)'
WANT_LINKS='see <https://example.org/a/1>, [#2](<https://example.org/pull/2>) and <https://example.org/kept>. (<https://example.org/p>)'
run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind info --project alpha --key lk1 "$LINKS"
if content_is "[info] alpha: $WANT_LINKS"; then ok "bare, masked, already quoted and bracketed links"; else bad "links" "$(cat "$FAKE/curl.body")"; fi
if command -v jq >/dev/null 2>&1; then
  run NOTIFY_NOW=$BASE NOTIFY_PYTHON=no-such-python NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind info --project alpha --key lk2 "$LINKS"
  if content_is "[info] alpha: $WANT_LINKS"; then ok "the same from jq"; else bad "links by jq" "$(cat "$FAKE/curl.body")"; fi
fi
run NOTIFY_NOW=$BASE NOTIFY_DISCORD_LINK_PREVIEWS=1 NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind info --project alpha --key lk3 "$LINKS"
if content_is "[info] alpha: $LINKS"; then ok "NOTIFY_DISCORD_LINK_PREVIEWS=1 leaves links as written"; else bad "previews on" "$(cat "$FAKE/curl.body")"; fi
long=$(awk 'BEGIN { while (i++ < 3000) printf "x" }')
run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind info --key long "$long"
is "content is cut to 1,900 characters" "$(python3 -c 'import json, sys; print(len(json.load(open(sys.argv[1]))["content"]))' "$FAKE/curl.body")" 1900
printf 'from stdin\nline two' > "$T/stdin-text"
run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind info --project alpha --key stdin - < "$T/stdin-text"
if content_is "[info] alpha: from stdin
line two"; then ok "a text of - reads stdin"; else bad "stdin text" "$(cat "$FAKE/curl.body")"; fi

echo "notify: mention"
run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="$URL" NOTIFY_DISCORD_MENTION='<@1234567890>' sh "$N" send --kind needs-you --project alpha --key m1 "come and look"
if content_is "<@1234567890> [needs you] alpha: come and look"; then ok "mention leads a needs-you"; else bad "mention" "$(cat "$FAKE/curl.body")"; fi
is "only that user may be pinged" "$(mentions)" '{"users": ["1234567890"]}'
run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="$URL" NOTIFY_DISCORD_MENTION='<@1234567890>' sh "$N" send --kind info --project alpha --key m2 "for the record"
if content_is "[info] alpha: for the record"; then ok "no mention on info"; else bad "info mention" "$(cat "$FAKE/curl.body")"; fi
is "and none allowed" "$(mentions)" '{"parse": []}'
run sh "$N" resolve --key m1

echo "notify: dedupe"
before=$(calls curl)
run NOTIFY_NOW=$((BASE + 60)) NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind needs-you --project alpha --key k1 "asking again"
has "a key with an open item is suppressed" "$OUT" "suppressed"
is "and recorded as suppressed" "$(events suppressed k1)" 1
is "and not pushed" "$(calls curl)" "$before"
run NOTIFY_NOW=$((BASE + 60)) sh "$N" list
has "list shows the open item" "$OUT" "[k1]"
has "with its age" "$OUT" "1m  alpha"

run NOTIFY_NOW=$((BASE + 120)) sh "$N" resolve --key k1 --note "answered"
has "resolve reports it" "$OUT" "resolved"
is "a resolve line" "$(events resolve k1)" 1
run NOTIFY_NOW=$((BASE + 120)) sh "$N" list
hasnt "resolve closes the item" "$OUT" "[k1]"
run sh "$N" resolve --key k1
is "resolving a closed key is not a failure" "$RC" 0
has "but says so" "$ERR" "no open item"

run NOTIFY_NOW=$((BASE + 300)) NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind needs-you --project alpha --key k1 "needed again soon"
has "inside the quiet window: not pushed" "$OUT" "pushed in the last 30 min"
is "curl not called" "$(calls curl)" "$before"
is "but the need is open again" "$(events open k1)" 2
run sh "$N" resolve --key k1
run NOTIFY_NOW=$((BASE + 31 * 60)) NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind needs-you --project alpha --key k1 "needed again later"
has "after the quiet window: pushed" "$OUT" "sent by discord"
run sh "$N" resolve --key k1

run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind info --project alpha --key q1 "tick"
before=$(calls curl)
run NOTIFY_NOW=$((BASE + 300)) NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind info --project alpha --key q1 "tick"
is "an info key is quiet for 30 min" "$(calls curl)" "$before"
run NOTIFY_NOW=$((BASE + 300)) NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind info --project alpha --key q1 --quiet-min 2 "tick"
is "--quiet-min shortens the window" "$(calls curl)" "$((before + 1))"
run NOTIFY_NOW=$((BASE + 310)) NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind info --project alpha --key q1 --quiet-min 0 "tick"
is "--quiet-min 0 turns it off" "$(calls curl)" "$((before + 2))"
run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind info --project alpha "the same words"
before=$(calls curl)
run NOTIFY_NOW=$((BASE + 60)) NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" send --kind info --project alpha "the same words"
is "without --key, the same message is deduped" "$(calls curl)" "$before"

echo "notify: a sink that fails"
run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="$URL" FAKE_CURL_CODE=404 sh "$N" send --kind info --project alpha --key f1 "to a deleted webhook"
is "exit 0 on HTTP 404" "$RC" 0
has "one stderr line with the status" "$ERR" "discord failed (http 404)"
is "not recorded as sent" "$(events sent f1)" 0
run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="$URL" FAKE_CURL_RC=28 sh "$N" send --kind info --project alpha --key f2 "to a slow network"
is "exit 0 on a curl timeout" "$RC" 0
has "names curl's exit code" "$ERR" "curl exit 28"
run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="$URL" NOTIFY_CURL=no-such-curl sh "$N" send --kind info --project alpha --key f3 "with no curl"
is "exit 0 with no curl" "$RC" 0
has "says curl is missing" "$ERR" "skipped (curl not found)"
run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="http://plain.invalid/w/SECRET-TOKEN-HTTP" sh "$N" send --kind info --project alpha --key f4 "to a plain http URL"
has "a URL that is not https is refused" "$ERR" "does not start with https://"

echo "notify: webhook file"
printf '%s' "$FILE_URL" > "$HOOK_FILE"
chmod 600 "$HOOK_FILE"
run sh "$N" test
has "a file with no trailing newline is read (HTTP 204 passes)" "$OUT" "discord: ok"
is "its URL is used as written" "$(cat "$FAKE/curl.stdin")" "url = \"$FILE_URL\""
has "test reports the desktop too" "$OUT" "desktop: ok"
hasnt "no warning for a 600 file" "$ERR" "readable"
printf '%s\r\n' "$FILE_URL" > "$HOOK_FILE"
run sh "$N" test
has "a CRLF file is read" "$OUT" "discord: ok"
is "without the carriage return" "$(cat "$FAKE/curl.stdin")" "url = \"$FILE_URL\""
printf '  %s \r' "$FILE_URL" > "$HOOK_FILE"
run sh "$N" test
is "blanks and a bare CR are stripped" "$(cat "$FAKE/curl.stdin")" "url = \"$FILE_URL\""
is "no CR reaches curl" "$(grep -c "$CR" "$FAKE/curl.stdin" || true)" 0
chmod 644 "$HOOK_FILE"
run sh "$N" test
has "a file others can read is warned about" "$ERR" "readable by group or others"
chmod 600 "$HOOK_FILE"
run NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" test
is "the environment variable wins over the file" "$(cat "$FAKE/curl.stdin")" "url = \"$URL\""
run FAKE_CURL_CODE=401 sh "$N" test
has "test says which sink failed" "$OUT" "discord: failed (http 401)"
is "and still exits 0" "$RC" 0
: > "$HOOK_FILE"
run NOTIFY_DESKTOP=0 sh "$N" test
has "an empty file is no webhook" "$OUT" "discord: not configured"
has "desktop off is reported" "$OUT" "desktop: off"
rm -f "$HOOK_FILE"

echo "notify: hook mode"
if command -v git >/dev/null 2>&1; then
  git init -q "$T/alpha"
  mkdir "$T/alpha/src"
  hook_cwd="$T/alpha/src"
else
  mkdir -p "$T/alpha"
  hook_cwd="$T/alpha"
fi
long=$(awk 'BEGIN { while (i++ < 300) printf "m" }')
cat > "$T/notification.json" <<EOF
{"session_id": "s-123", "transcript_path": "$T/none.jsonl", "cwd": "$hook_cwd",
 "hook_event_name": "Notification", "message": "Needs your\tpermission\nto run a command $long",
 "notification_type": "permission_prompt"}
EOF
run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh "$N" hook < "$T/notification.json"
is "hook exits 0" "$RC" 0
is "hook prints nothing" "$OUT$ERR" ""
is "a Notification opens an item for the session" "$(events open session:s-123)" 1
line=$(awk -F '\t' '$2 == "open" && $3 == "session:s-123"' "$ATTN")
is "project is the repo of cwd" "$(printf '%s' "$line" | cut -f 5)" alpha
has "message is flattened" "$line" "Needs your permission to run a command"
is "message is cut to 200 characters" "$(printf '%s' "$line" | cut -f 6 | awk '{ print length($0) }')" 200
has "the hook pushes it" "$(cat "$FAKE/curl.body")" "[needs you] alpha: Needs your permission"
hasnt "with no registry entry there is no link" "$line" "claude.ai"
# Remote Control: the session's registry entry names its page (with data after the JSON object,
# as the CLI may leave it); an id that is not one gives no link.
mkdir -p "$T/reg"
printf '{"pid": 1, "sessionId": "s-link", "bridgeSessionId": "session_MadeUp0002"}\n{"left": "over"}\n' > "$T/reg/1.json"
printf '{"pid": 2, "sessionId": "s-odd", "bridgeSessionId": "session_../made/up"}\n' > "$T/reg/2.json"
printf 'not json\n' > "$T/reg/3.json"
for s in s-link s-odd; do
  printf '{"session_id": "%s", "cwd": "%s", "hook_event_name": "Notification", "message": "Waiting for you", "notification_type": "idle_prompt"}\n' "$s" "$hook_cwd" > "$T/link.json"
  run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="$URL" NOTIFY_SESSIONS_DIR="$T/reg" sh "$N" hook < "$T/link.json"
  if [ "$s" = s-link ]; then
    if content_is "[needs you] alpha: Waiting for you · <https://claude.ai/code/session_MadeUp0002>"; then ok "the push ends with the session's Remote Control page"; else bad "hook link" "$(cat "$FAKE/curl.body")"; fi
    has "and so does the open item" "$(awk -F '\t' '$2 == "open" && $3 == "session:s-link"' "$ATTN")" "Waiting for you · https://claude.ai/code/session_MadeUp0002"
  else
    if content_is "[needs you] alpha: Waiting for you"; then ok "an id that is not one: nothing is appended"; else bad "hook bad id" "$(cat "$FAKE/curl.body")"; fi
  fi
done

before=$(wc -l < "$ATTN")
sed 's/"Notification"/"PreToolUse"/' "$T/notification.json" > "$T/other.json"
run sh "$N" hook < "$T/other.json"
is "another event does nothing" "$RC/$(wc -l < "$ATTN")" "0/$before"
sed 's/permission_prompt/auth_success/; s/s-123/s-456/' "$T/notification.json" > "$T/auth.json"
run sh "$N" hook < "$T/auth.json"
is "a notification that asks for nothing is ignored" "$(wc -l < "$ATTN")" "$before"
printf 'not json {{{\n' > "$T/junk"
run sh "$N" hook < "$T/junk"
is "junk input: exit 0, silent, nothing written" "$RC/$OUT$ERR/$(wc -l < "$ATTN")" "0//$before"
printf '[1, 2]\n' > "$T/list.json"
run sh "$N" hook < "$T/list.json"
is "JSON that is not an object: exit 0" "$RC/$(wc -l < "$ATTN")" "0/$before"
sed 's/"Notification"/"UserPromptSubmit"/' "$T/notification.json" > "$T/prompt.json"
run sh "$N" hook < "$T/prompt.json"
is "the user's next prompt resolves the session's item" "$(events resolve session:s-123)" 1
run sh "$N" hook < "$T/prompt.json"
is "and only once" "$(events resolve session:s-123)" 1
if command -v jq >/dev/null 2>&1; then
  sed 's/s-123/s-789/' "$T/notification.json" > "$T/jq.json"
  run NOTIFY_NOW=$BASE NOTIFY_PYTHON=no-such-python sh "$N" hook < "$T/jq.json"
  is "hook mode works with jq alone" "$(events open session:s-789)" 1
  run NOTIFY_PYTHON=no-such-python sh "$N" hook < "$T/junk"
  is "junk through jq: exit 0" "$RC" 0
fi

echo "notify: --discord-json"
# same_json FILE: the last posted body is the JSON of FILE
same_json() { python3 -c 'import json, sys
sys.exit(0 if json.load(open(sys.argv[1])) == json.load(open(sys.argv[2])) else 1)' "$FAKE/curl.body" "$1"; }
# write_json PYTHON-EXPRESSION: the file that --discord-json names
write_json() { python3 -c 'import json, sys
json.dump(eval(sys.argv[2]), open(sys.argv[1], "w"))' "$T/embeds.json" "$1"; }
dj() {
  key=$1
  shift
  run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="$URL" NOTIFY_DESKTOP=all "$@" sh "$N" send --kind info \
    --project alpha --key "$key" --discord-json "$T/embeds.json" "the short line"
}
cat > "$T/embeds.json" <<'JSON'
{"embeds": [{"title": "Report", "description": "**3** sessions", "color": 5763719,
  "fields": [{"name": "Calls", "value": "`12`", "inline": true}]}],
 "allowed_mentions": {"parse": []}}
JSON
dj j1
has "sent" "$OUT" "sent by discord, desktop"
if same_json "$T/embeds.json"; then ok "the body posted is the file"; else bad "json body" "$(cat "$FAKE/curl.body")"; fi
has "the desktop sink gets the text" "$(cat "$FAKE/osascript.args")" "the short line"
has "the attention file gets the text" "$(awk -F '\t' '$3 == "j1"' "$ATTN")" "the short line"
hasnt "and none of the JSON" "$(cat "$ATTN")" "embeds"
is "nothing on stderr" "$ERR" ""
before=$(calls curl)
dj j1
is "dedupe is by the key, as with a text" "$(calls curl)" "$before"
write_json '{"embeds": [{"title": "T"}]}'
dj j2
is "a file with no allowed_mentions is posted with none allowed" "$(mentions)" '{"parse": []}'
# fallback NAME WHY: the file in place is refused, the plain line is posted, stderr says why
FB=0
fallback() {
  FB=$((FB + 1))
  dj "fb-$FB"
  if content_is "[info] alpha: the short line"; then ok "$1: the plain text is posted"; else bad "$1" "$(cat "$FAKE/curl.body")"; fi
  has "$1: stderr says why" "$ERR" "--discord-json not used ($2"
  has "$1: still sent" "$OUT" "sent by discord"
}
printf '{"embeds": [' > "$T/embeds.json"
fallback "a file that does not parse" "it does not parse as JSON"
rm -f "$T/embeds.json"
fallback "a missing file" "it does not parse as JSON"
write_json '{"embeds": [{"title": "T"}], "tts": True}'
fallback "a key outside the four" "it has the key tts"
write_json '{"allowed_mentions": {}}'
fallback "no content and no embed" "it has no content and no embed"
write_json '{"embeds": [{"title": "T"}] * 11}'
fallback "11 embeds" "embeds is not a list of at most 10"
write_json '{"embeds": [{"title": "T" * 257}]}'
fallback "a long title" "embed 1 title has 257 characters, over 256"
write_json '{"embeds": [{"fields": [{"name": "n", "value": "v" * 1025}]}]}'
fallback "a long field value" "embed 1 field value has 1025 characters, over 1024"
write_json '{"embeds": [{"fields": [{"name": "n", "value": ""}]}]}'
fallback "an empty field value" "embed 1 field value is empty"
write_json '{"embeds": [{"description": "d" * 3001}, {"description": "d" * 3000}]}'
fallback "over 6,000 characters in all" "its embeds have 6001 characters, over 6000"
write_json '{"embeds": [{"description": "d" * 3000}, {"description": "d" * 3000}], "allowed_mentions": {"parse": []}}'
dj j3
if same_json "$T/embeds.json"; then ok "exactly 6,000 characters pass"; else bad "6,000" "$ERR"; fi
run sh "$N" send --kind info --discord-json; is "--discord-json with no file is a usage error" "$RC" 4

echo "notify: the webhook URL stays secret"
printf '%s\n' "$FILE_URL" > "$HOOK_FILE"
chmod 600 "$HOOK_FILE"
run NOTIFY_NOW=$BASE sh -x "$N" send --kind info --project alpha --key trace1 "traced, URL from the file"
has "the traced run still pushed" "$OUT" "sent by discord"
run NOTIFY_NOW=$BASE NOTIFY_DISCORD_WEBHOOK_URL="$URL" sh -x "$N" send --kind info --project alpha --key trace2 "traced, URL from the environment"
has "the trace is on" "$ERR" "+ "
if grep -q "SECRET-TOKEN" "$FAKE/curl.stdin"; then ok "curl received the URL on stdin"; else bad "curl stdin" "no URL"; fi
for where in "$T/printed" "$ATTN" "$FAKE/curl.args.all" "$FAKE/osascript.args"; do
  if grep -q "SECRET-TOKEN" "$where"; then bad "URL leaked" "found in $(basename "$where")"; else ok "no URL in $(basename "$where")"; fi
done

echo "notify: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
