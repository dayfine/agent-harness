#!/bin/sh
# harness: reusable
# heavy-run-hook.sh — Claude Code PreToolUse hook for the Bash tool: refuse a
# raw heavy command that is not started through dev/lib/heavy-run.sh. See
# .agents/rules/machine-resources.md.
#
# Register it in the machine's ~/.claude/settings.json (the processor is the
# machine's, not a project's), or in a project's .claude/settings.json:
#
#   "hooks": { "PreToolUse": [ { "matcher": "Bash", "hooks": [
#     { "type": "command",
#       "command": "sh /path/to/agent-harness/dev/lib/heavy-run-hook.sh",
#       "timeout": 10 } ] } ] }
#
# Input: the hook JSON on stdin; it reads `tool_name` and `tool_input.command`.
# The patterns are HEAVY_RAW_PATTERNS from the environment or the machine's
# config file (HEAVY_RUN_CONF, default ~/.config/agent-harness/machine.conf),
# one Python regex per line, replacing the default. The default is short on
# purpose, since a wrong refusal costs every session:
#   - stress, stress-ng
#   - make, gmake, ninja or cmake --build with -j and no number, or 8 and more
#     (ninja without -j is not covered)
#   - xargs -P with 0 or 8 and more
#   - pytest -n with auto, or 8 and more
#
# Here-document bodies are dropped, and the rest is cut into segments at
# ; & | ( ) ` and newlines outside quotes. From each segment it drops leading
# shell words (if, do, time, nohup, nice, env, ...) and VAR=value assignments,
# and matches what is left: anchor a pattern with ^ to match the command word.
# So `heavy-run.sh run -- make -j` passes, being a heavy-run.sh command.
# HEAVY_RUN_HUMAN=1 among the leading assignments is the human's override.
#
# Output: exit 2 with the reason on stderr, which Claude reads. Everything else
# exits 0 with no output. The hook fails open: no python3, a config or a
# pattern that does not load, or input that is not the expected JSON all let
# the command through.
#
# What it cannot see: a script or program that starts its workers itself
# (`python3 fit.py` with a pool of twelve, `sh run-all.sh`), a loop left in the
# background, a command inside quotes (`sh -c "make -j"`), and any other way to
# start a process. The session budget of machine-watch.sh is the net for those.

case "${1:-}" in
  -h | --help)
    awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "$0"
    exit 0
    ;;
esac

# Prints the first segment that matches a pattern and carries no override.
MATCH_PY='
import json, os, re, sys
MANY = r"(?:[89]|[1-9]\d+)"
JOBS = r"\s(?:.*\s)?(?:-j|--jobs|--parallel)(?:[\s=]*" + MANY + r")?(?:\s+\D.*)?$"
DEFAULT = [
    r"^stress(?:-ng)?(?:\s|$)",
    r"^(?:g?make|ninja)" + JOBS,
    r"^cmake\s+--build" + JOBS,
    r"^xargs\s(?:.*\s)?(?:-P|--max-procs)[\s=]*(?:0|" + MANY + r")(?:\s|$)",
    r"^(?:python3?\s+-m\s+)?pytest\s(?:.*\s)?(?:-n|--numprocesses)[\s=]*(?:auto|logical|" + MANY + r")(?:\s|$)",
]
try:
    d = json.load(sys.stdin)
    if d.get("tool_name", "Bash") != "Bash":
        sys.exit(0)
    cmd = d["tool_input"]["command"]
    given = [line.strip() for line in os.environ.get("HEAVY_RAW_PATTERNS", "").splitlines()]
    patterns = [re.compile(p) for p in ([p for p in given if p and not p.startswith("#")] or DEFAULT)]
    cmd = re.sub(r"(<<-?\s*[\"\x27]?(\w+)[\"\x27]?[^\n]*)\n(?:.*\n)*?\s*\2(?=\n|$)", r"\1", cmd.replace("\\\n", " "))
except Exception:
    sys.exit(0)
words = re.compile(r"^(?:(?:if|then|else|elif|do|while|until|time|exec|nohup|command|env|sudo|!|\{|nice(?:\s+-n\s*\d+|\s+-\d+)?)\s+)+")
assigns = re.compile(r"^(?:[A-Za-z_][A-Za-z0-9_]*=(?:\"[^\"]*\"|\x27[^\x27]*\x27|[^\s\"\x27])*\s+)*")
human = re.compile(r"(?:^|\s)HEAVY_RUN_HUMAN=1\s")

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
        elif c in ";&|()`\n":
            out.append("".join(cur))
            cur = []
            i += 1
            continue
        cur.append(c)
        i += 1
    out.append("".join(cur))
    return out

for seg in segments(cmd):
    rest, override = seg.strip(), False
    while True:    # `env A=1 nice make`: words and assignments in any order
        env = assigns.match(rest).group(0)
        override = override or bool(human.search(env))
        shorter = words.sub("", rest[len(env):])
        if shorter == rest:
            break
        rest = shorter
    if not override and any(p.search(rest) for p in patterns):
        print(rest[:200])
        break
'

_decide() {
  conf=${HEAVY_RUN_CONF:-${XDG_CONFIG_HOME:-$HOME/.config}/agent-harness/machine.conf}
  if [ -f "$conf" ]; then
    # shellcheck disable=SC1090  # the machine's own file
    . "$conf" > /dev/null || return 0
  fi
  export HEAVY_RAW_PATTERNS
  hit=$(python3 -c "$MATCH_PY") || return 0
  [ -z "$hit" ] || printf 'REFUSE%s\n' "$hit"
}

# In a subshell with stderr dropped: whatever breaks in there, only a
# deliberate REFUSE refuses.
out=$(_decide 2> /dev/null)
case "$out" in
  REFUSE*)
    cat >&2 << EOF
heavy-run-hook: refused, this is a heavy command outside the launcher:
  ${out#REFUSE}
Start it through the launcher, with the cores it will really use (the same number after -j, -P or -n):
  sh dev/lib/heavy-run.sh run --name WHAT --cores N [--mem GB] [--timeout SECONDS] -- COMMAND
Exit 3 there means no room: wait or ask for less.
Rules: .agents/rules/machine-resources.md
EOF
    exit 2
    ;;
esac
exit 0
