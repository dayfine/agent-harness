#!/bin/sh
# harness: reusable
# token-meter.sh — what did the tokens buy? One markdown report from Claude
# Code's local session transcripts. No service, no database.
#
#   sh dev/lib/token-meter.sh [--days N | --since DATE [--until DATE]]
#                             [--project PATH | --all-projects] [--prs]
#                             [--ledger FILE] [--budget N] [--out FILE]
#                             [--prices FILE] [--quota-log FILE]
#
# Window    --days N (default 7) up to now, or --since/--until. DATE is
#           YYYY-MM-DD (00:00 UTC) or YYYY-MM-DDTHH:MM:SSZ; a call is in the
#           window when since <= its own timestamp < until.
# Project   --project PATH (default: the repo of the current directory). A
#           call is kept when its cwd is inside one of that repo's worktrees
#           (`git worktree list`), or when its session started inside one.
#           The second rule keeps what a project session did from a worktree
#           that has since been removed, or from a scratch folder.
#           --all-projects keeps every call.
# --prs     Map branches to pull requests with `gh pr list` (run in the
#           project) and report tokens per accepted result. Without it the
#           script needs no network.
# --ledger  A scarce-run ledger: a tab-separated file whose header names at
#           least time, event, id, target, result, cwd and session. Rows with
#           event `open` (one per declared target of a launch; id is the
#           launch, cwd its worktree, session may be empty) and `trial`
#           (result pass, fail or aborted) are read; time is UTC
#           YYYY-MM-DDTHH:MM:SSZ. A call goes to the latest launch, at or
#           before it, opened in the window from its worktree or from its
#           session. Pass a ledger that holds this project's runs.
# --budget  Context budget per call (default 150000) for "Sessions over budget".
# --out     Write the report to FILE instead of stdout.
# --prices  A price table to use instead of the built-in one (DEFAULT_PRICES
#           below, with the date it was read). Tab-separated, USD per million
#           tokens: model, input, output, cache_read, cache_write_5m,
#           cache_write_1h and, optionally, prompt_over. A header row (it
#           starts with `model`) and `#` lines are skipped. input is required. An empty output or
#           cache_read leaves the calls that have such tokens unpriced; an
#           empty cache write is input x 1.25 (5-minute) or x 2 (1-hour).
#           A row with prompt_over N holds for calls whose prompt (input
#           side) is over N tokens. A transcript's model id is matched by
#           prefix, so a date suffix is fine (`<model>-20260101`), but
#           `<model>-2` is another model. A model the table lacks gets no
#           cost and is listed as unpriced, never guessed.
# --quota-log  A log of the plan's usage percentages; default
#           ${XDG_STATE_HOME:-~/.local/state}/agent-harness/quota-log.tsv
#           when that file exists. Tab-separated with a header naming epoch,
#           five_hour_pct, five_hour_resets, seven_day_pct, seven_day_resets:
#           about one row a minute while a session is open, percentages
#           0-100, times in epoch seconds, any field but epoch may be empty.
#           It adds "Plan quota": the size of a full window implied by the
#           points gained and the calls of ALL projects in the same spans.
#           .agents/rules/long-chain-ownership.md shows how a status line
#           writes it.
#
# Reads every *.jsonl under $CLAUDE_PROJECTS_DIR (default ~/.claude/projects);
# a file last written before the window is skipped unread. A call is a line
# whose message.usage holds input_tokens, cache_creation_input_tokens,
# cache_read_input_tokens and output_tokens. A streamed message is written
# several times, so lines that share (message.id, requestId) count once, with
# the largest usage. A subagent's type is the agentType in the
# agent-<id>.meta.json beside its transcript, else the line's
# attributionAgent, else plain "subagent". The transcript layout is not a
# documented interface: when a field is missing the report says less (main /
# subagent), it does not fail.
#
# Token counts are volumes, not costs: a cache read counts in full. The
# "API-equivalent at list price" beside them is the same volume at the API's
# published prices, each kind of token at its own rate (cache writes by TTL
# when the usage record splits them, else at the 5-minute rate), at standard
# rates: no fast-mode, data-residency or batch modifier, no server-tool fee.
# It is not what a subscription costs or what a bill would be.
#
# env:  CLAUDE_PROJECTS_DIR; GH (default gh) — the gh executable;
#       TOKEN_METER_NOW — a fixed "now" (same form as DATE), for tests
# exit: 0 ok · 2 usage · 4 --prs was asked and gh failed (the other sections
#       are still written)
# Needs python3 (standard library only), git for the project filter, gh for
# --prs. Read-only: it writes nothing but --out.

set -eu

command -v python3 >/dev/null 2>&1 || { echo "token-meter: python3 not found" >&2; exit 2; }

# The program sits beside this script, not beside a link to it.
self=$0
while [ -L "$self" ]; do
  link=$(readlink "$self")
  case "$link" in
    /*) self=$link ;;
    *) self=$(dirname "$self")/$link ;;
  esac
done
exec python3 "$(dirname "$self")/token_meter.py" "$@"
