#!/bin/sh
# harness: reusable
# worktree-add-hook.sh — Claude Code PreToolUse hook for the Bash tool: refuse
# `git worktree add` while a folder of MACHINE_DISK_BUDGETS is over its budget.
# The decision is `worktree-gc.sh check-add` beside this file; its refusal says
# which worktrees there are finished and how to remove them. See
# .agents/rules/machine-resources.md, "Worktrees".
#
# Register it in the machine's ~/.claude/settings.json (worktrees are a
# machine's disk, not a project's), or in a project's .claude/settings.json:
#
#   "hooks": { "PreToolUse": [ { "matcher": "Bash", "hooks": [
#     { "type": "command",
#       "command": "sh /path/to/agent-harness/dev/lib/worktree-add-hook.sh",
#       "timeout": 120 } ] } ] }
#
# The time limit leaves room for one `du` of each budget folder and one `gh`
# call per worktree there, which only a refusal needs; an allowed add costs a
# cached size lookup.
#
# Input: the hook JSON on stdin; it reads `tool_name` and `tool_input.command`.
# The command is cut into segments at ; & | ( ) ` and newlines outside quotes.
# From each segment it drops leading shell words (if, then, do, time, exec,
# nohup, env, sudo, ...) and VAR=value assignments; a segment that is then
# `git [global options, -C DIR among them] worktree add ...` is an add. It is
# left alone when its assignments carry WORKTREE_GC_HUMAN=1: the human's
# explicit override.
#
# Output: exit 2 with the refusal on stderr, which Claude reads. Everything
# else exits 0 with no output. The hook fails open: no python3, input that is
# not the expected JSON, or a check that breaks all let the command through.
# It does not see a worktree made another way (a script, an agent tool that
# makes its own worktree).

case "${1:-}" in
  -h | --help)
    awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "$0"
    exit 0
    ;;
esac

# Prints "add" when a segment adds a worktree without the human's override.
ADD_PY='
import json, re, sys
try:
    d = json.load(sys.stdin)
    if d.get("tool_name", "Bash") != "Bash":
        sys.exit(0)
    cmd = d["tool_input"]["command"]
    if not isinstance(cmd, str):
        sys.exit(0)
except Exception:
    sys.exit(0)
SEPS = ";&|()`\n"
words = re.compile(r"^(?:(?:if|then|else|elif|do|while|until|time|exec|nohup|command|env|sudo|!|\{)\s+)+")
assigns = re.compile(r"^(?:[A-Za-z_][A-Za-z0-9_]*=(?:\"[^\"]*\"|\x27[^\x27]*\x27|[^\s\"\x27])*\s+)*")
human = re.compile(r"(?:^|\s)WORKTREE_GC_HUMAN=1\s")
arg = r"(?:\"[^\"]*\"|\x27[^\x27]*\x27|\S+)"
add = re.compile(r"^git(?:\s+(?:-C|-c|--git-dir|--work-tree|--namespace)\s+" + arg
                 + r"|\s+--?[A-Za-z][\w-]*(?:=" + arg + r")?)*\s+worktree\s+add(?:\s|$)")

def segments(cmd):
    """The command cut at separators outside quotes."""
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

for seg in segments(cmd.replace("\\\n", " ")):
    seg = words.sub("", seg.strip())
    env = assigns.match(seg).group(0)
    if add.match(seg[len(env):]) and not human.search(env):
        print("add")
        break
'

hit=$(python3 -c "$ADD_PY" 2> /dev/null) || exit 0
[ "$hit" = add ] || exit 0
here=$(cd "$(dirname "$0")" 2> /dev/null && pwd) || exit 0
rc=0
out=$(sh "$here/worktree-gc.sh" check-add 2> /dev/null) || rc=$?
[ "$rc" -eq 3 ] || exit 0
printf '%s\n' "$out" >&2
exit 2
