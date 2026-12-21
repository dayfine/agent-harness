#!/bin/sh
# harness: reusable
# pr-tree.sh — print the stacked-PR tree and the review/send queue.
#
# Works for a fork-based workflow: PRs are prepared as stacked PRs on a
# fork (each based on its parent's branch) and sent upstream one or two at a
# time, because upstream PRs must target the default branch.
#
#   sh dev/lib/pr-tree.sh [--config FILE] [--fork OWNER/REPO]
#                         [--upstream OWNER/REPO] [--author LOGIN]
#                         [--limit N] [--json]
#
# Settings come from flags, else from the config file (default
# dev/pr-tree.json, project layer), else from the current repo:
#
#   {
#     "fork": "me/project",          // where stacked PRs live
#     "upstream": "org/project",     // where PRs are sent; omit if none
#     "author": "me",                // upstream PRs by this login
#     "limit": 2,                    // max open upstream PRs at once
#     "order": [51, 37, 38, 53],     // optional send order (fork PR numbers)
#     "exclude": [39, 42]            // optional: never queue these (still in the tree)
#   }
#
# Output:
#   Tree   — every open PR, nested under the PR whose branch it is based on.
#            A fork PR and the upstream PR made from the same branch share a
#            line ("#16 ⇄ U#1628").
#   Queue  — 1. Review now: open upstream PRs, with review state.
#            2. Send next: fork PRs not yet upstream whose parents have all
#               merged (based on the default branch), in config order, as
#               many as there are free upstream slots; then what comes after.
#
# Needs gh (authenticated) and python3. Read-only: it never edits a PR.

set -eu

command -v python3 >/dev/null 2>&1 || { echo "pr-tree: python3 not found" >&2; exit 2; }

exec python3 "$(dirname "$0")/pr_tree.py" "$@"
