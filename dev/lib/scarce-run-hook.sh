#!/bin/sh
# harness: reusable
# scarce-run-hook.sh — Claude Code PreToolUse hook for the Bash tool: refuse
# the project's raw scarce-run command when it is not started through
# dev/lib/scarce-run.sh. See .agents/rules/scarce-runs.md.
#
# Register it in the consuming project's .claude/settings.json:
#
#   "hooks": { "PreToolUse": [ { "matcher": "Bash", "hooks": [
#     { "type": "command",
#       "command": "sh \"$CLAUDE_PROJECT_DIR/dev/lib/scarce-run-hook.sh\"",
#       "timeout": 10 } ] } ] }
#
# Input: the hook JSON on stdin. It reads `tool_name`, `tool_input.command`
# and `cwd`. The config is the one scarce-run.sh uses: SCARCE_RUN_CONF, else
# dev/scarce-run.conf in the repository `cwd` is in, else the one in its main
# worktree. SCARCE_RAW_PATTERNS holds one extended regex (grep -E) per line.
#
# The command is cut into segments at ; & | ( ) ` and newlines. From each
# segment it drops leading blanks, shell words (if, then, do, while, time,
# exec, nohup, env, sudo, ...) and VAR=value assignments; what is left is matched
# against the patterns. So anchor a pattern with ^ and it matches the command
# word only, not a `grep` for it or a commit message that names it.
#
# A matching segment is refused unless
#   - it is an invocation of scarce-run.sh (which runs a command only under
#     `run`, behind the gate), or
#   - it carries SCARCE_RUN_HUMAN=1 among its leading assignments: the human's
#     explicit override.
# The cut does not understand quotes, with one exception: an invocation of
# scarce-run.sh is taken whole, quoted text included, so a question that
# contains a semicolon or names the raw command is never refused.
#
# Output: exit 2 with the reason on stderr refuses the call, and Claude reads
# the reason. Everything else exits 0 with no output, which leaves the call to
# the normal permission flow. The hook fails open: no config, no patterns, no
# python3, a config that does not load or input that is not the expected JSON
# all exit 0, because a broken hook must not block every shell command.
#
# Antigravity: `scarce-run-hook.sh --cli agy`, registered in the project's
# .agents/hooks.json (or ~/.gemini/config/hooks.json for every project):
#
#   { "scarce-run-gate": { "PreToolUse": [ { "matcher": "run_command",
#     "hooks": [ { "type": "command",
#                  "command": "sh /ABSOLUTE/PATH/dev/lib/scarce-run-hook.sh --cli agy",
#                  "timeout": 10 } ] } ] } }
#
# It reads `toolCall.name` (run_command), `toolCall.args.CommandLine` and
# `cwd`. Antigravity lets a call through when a hook exits non-zero, so a
# refusal there is exit 0 with {"decision": "deny", "reason": TEXT} on stdout,
# and anything else prints {}. Seen with Antigravity 1.6.1, `agy -p` included.
#
# It stops the raw command typed out of habit. It is not a sandbox: a script
# file that calls the raw command is not seen.

HOOK_CLI=claude
case "${1:-}" in
  -h | --help)
    awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "$0"
    exit 0
    ;;
  --cli)
    case "${2:-}" in
      claude | agy) HOOK_CLI=$2 ;;
      *)
        echo "scarce-run-hook: --cli takes claude or agy" >&2
        exit 4
        ;;
    esac
    ;;
esac
export HOOK_CLI

# Prints the working directory, then each segment that could be a raw run.
SEGMENTS_PY='
import json, os, re, sys
try:
    d = json.load(sys.stdin)
    if os.environ.get("HOOK_CLI") == "agy":
        call = d["toolCall"]
        if call.get("name", "run_command") != "run_command":
            sys.exit(0)
        cmd = call["args"]["CommandLine"]
    else:
        if d.get("tool_name", "Bash") != "Bash":
            sys.exit(0)
        cmd = d["tool_input"]["command"]
    cwd = d.get("cwd") or "."
    if not isinstance(cmd, str) or not isinstance(cwd, str):
        sys.exit(0)
except Exception:
    sys.exit(0)
SEPS = ";&|()`\n"
words = re.compile(r"^(?:(?:if|then|else|elif|do|while|until|time|exec|nohup|command|env|sudo|!|\{)\s+)+")
assigns = re.compile(r"^(?:[A-Za-z_][A-Za-z0-9_]*=(?:\"[^\"]*\"|\x27[^\x27]*\x27|[^\s\"\x27])*\s+)*")
human = re.compile(r"(?:^|\s)SCARCE_RUN_HUMAN=1\s")
gate = re.compile(r"^(?:(?:sh|bash|dash|zsh)\s+)?[\"\x27]?(?:\S*/)?scarce-run\.sh[\"\x27]?(?:\s|$)")

def whole(cmd):
    """Segments cut at separators outside quotes."""
    out, cur, quote, i = [], [], "", 0
    while i < len(cmd):
        c = cmd[i]
        if c == "\\" and quote != "\x27" and i + 1 < len(cmd):
            cur.append(cmd[i:i + 2])
            i += 2
            continue
        if quote:
            if c == quote:
                quote = ""
        elif c == "\"" or c == "\x27":
            quote = c
        elif c in SEPS:
            out.append("".join(cur))
            cur = []
            i += 1
            continue
        cur.append(c)
        i += 1
    out.append("".join(cur))
    return out

def allowed(seg):
    """(allowed, the command without leading shell words and assignments)."""
    seg = words.sub("", seg.strip())
    env = assigns.match(seg).group(0)
    rest = seg[len(env):]
    return bool(human.search(env) or gate.match(rest)), rest

print(cwd.replace("\n", " "))
for seg in whole(cmd.replace("\\\n", " ")):
    if allowed(seg)[0]:
        continue
    for piece in re.split("[" + re.escape(SEPS) + "]", seg):
        ok, rest = allowed(piece)
        if rest and not ok:
            print(rest)
'

# Prints REFUSE and the offending segment, or nothing.
_decide() {
  parsed=$(python3 -c "$SEGMENTS_PY") || return 0
  cwd=$(printf '%s\n' "$parsed" | sed -n 1p)
  segments=$(printf '%s\n' "$parsed" | sed 1d)
  [ -n "$segments" ] || return 0
  cd "$cwd" || return 0
  root=$(git rev-parse --show-toplevel 2>/dev/null) || root=$PWD
  main=$root
  common=$(git rev-parse --git-common-dir 2>/dev/null) || common=
  [ -z "$common" ] || main=$(cd "$common/.." && pwd)
  conf=${SCARCE_RUN_CONF:-}
  if [ -n "$conf" ]; then
    case "$conf" in */*) ;; *) conf=./$conf ;; esac
  elif [ -f "$root/dev/scarce-run.conf" ]; then
    conf=$root/dev/scarce-run.conf
  elif [ -f "$main/dev/scarce-run.conf" ]; then
    conf=$main/dev/scarce-run.conf
  fi
  [ -f "$conf" ] || return 0
  SCARCE_RAW_PATTERNS=
  # shellcheck disable=SC2034  # for the config file to use
  SCARCE_REPO_ROOT=$root
  # shellcheck disable=SC1090
  . "$conf" > /dev/null
  set --
  while IFS= read -r pattern; do
    case "$pattern" in '' | '#'*) continue ;; esac
    set -- "$@" -e "$pattern"
  done << EOF
$(printf '%s\n' "$SCARCE_RAW_PATTERNS" | sed 's/^[[:space:]]*//')
EOF
  [ $# -gt 0 ] || return 0
  hit=$(printf '%s\n' "$segments" | grep -E "$@" | head -n 1)
  [ -n "$hit" ] || return 0
  echo REFUSE
  printf '%s\n' "$hit"
}

# In a subshell with stderr dropped: whatever breaks in there, only a
# deliberate REFUSE refuses.
out=$(_decide 2> /dev/null)
case "$out" in
  REFUSE*)
    reason=$(
      cat << EOF
scarce-run-hook: refused, this is a run on the scarce device outside the gate:
  $(printf '%s\n' "$out" | sed -n 2p)
Start it through the gate, as a background task, and read only the verdict it prints:
  sh dev/lib/scarce-run.sh run --target <target> --kind probe|baseline|verification|recording \\
    [--question "..." --prediction "..." --change "..."] -- <command>
If the gate refuses, do what it says; do not look for another way to start the run.
Rules: .agents/rules/scarce-runs.md
EOF
    )
    if [ "$HOOK_CLI" = agy ]; then
      # A reason that cannot be encoded still refuses.
      printf '%s' "$reason" | python3 -c 'import json, sys; print(json.dumps({"decision": "deny", "reason": sys.stdin.read()}))' 2> /dev/null ||
        echo '{"decision": "deny", "reason": "scarce-run-hook: refused, start this run through dev/lib/scarce-run.sh run"}'
      exit 0
    fi
    printf '%s\n' "$reason" >&2
    exit 2
    ;;
esac
[ "$HOOK_CLI" != agy ] || echo '{}'
exit 0
