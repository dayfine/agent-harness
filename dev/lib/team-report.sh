#!/bin/sh
# harness: reusable
# team-report.sh -- the stand-up: for each agent session, its goal, what it has to show, what
# it cost, and a verdict.
#
# status-board.sh shows where things stand now; this is the manager's report over a window
# (.agents/rules/team-communication.md). It reads the agent CLI's own files, git and gh only:
# no session is asked anything and no agent tokens are spent.
#
# Usage:
#   team-report.sh [--hours N] [--format text|markdown|digest] [--send [--if-away N]] [--show-json] [--all]
#                  [--no-gh] [--config FILE]
#   team-report.sh names [--hours N] [--config FILE]
#   team-report.sh milestones --check [PROJECT] [--config FILE]
#     --hours N   the window, back from now (default 24)
#     --format    text (default; 100 columns): the header, one table with a row per session
#                 (SESSION, VERDICT, TOKENS, CALLS, CTX, PRS OPENED, PRS MERGED, COMMITS,
#                 MILESTONES; a "!" after CTX is a context over BOARD_CONTEXT_BUDGET; a label
#                 too long for its column goes on to a second line; the verdict is coloured on
#                 a terminal unless NO_COLOR is set), then the lane table (below) when
#                 BOARD_PROJECTS lists a project, then a block per session.
#                 markdown: the same tables as markdown tables (labels never cut; a context
#                 over the budget in bold), then the blocks (for a file).
#                 digest: one line (date, sessions, tokens, the lanes' totals, each quota
#                 window's state). It is the plain text of the message that --send posts.
#                 The header of text and markdown has the board's QUOTA line for each plan
#                 window with a reading (status-board.sh says how to read it): how much is
#                 used, the pace, and when it runs out; then the verdicts, the cost, the
#                 largest waste (with its share of the window's tokens), "context: N of M
#                 sessions over <budget>k", the milestone lines (below), and the lanes line:
#                 what the lanes with work delivered together and how many have no known
#                 session.
#     --send      also post the digest:
#                   notify.sh send --kind info --project team --key team-report-<date>-<am|pm> \
#                     --discord-json FILE -
#                 with the digest line on stdin, and print what notify.sh answered. FILE is
#                 the Discord message (below); every other sink gets the line.
#     --if-away N with --send, the summary for a human who is away: nothing is sent when they
#                 wrote to any session of the report in the last N hours (N at most --hours), and
#                 otherwise the digest goes out under the key team-report-away with
#                 --quiet-min N*60-5, so at most once per N hours. Run it every hour from a
#                 scheduler with --hours N --if-away N.
#     --show-json with --format digest: print the Discord message as JSON and nothing else
#                 (the digest line goes to stderr). Nothing is sent without --send.
#     names       one line per session, tab-separated, for filling the names file:
#                   id-prefix  label  source (file|typed|title)  project  goal's first 60 characters
#     milestones --check [PROJECT]
#                 run each project's milestone counter (below) by the rules of a counter and
#                 print PASS or FAIL per rule, then each label's count per day over the last 7
#                 days for a human's eye. Exit 0 when every rule passes, 1 when one fails.
#     --all       also sessions that have ended but wrote within the window
#     --no-gh     no GitHub calls: a linked PR is listed without its state
#     --config    the board's config file (default
#                 ${XDG_CONFIG_HOME:-~/.config}/agent-harness/board.conf, or STATUS_BOARD_CONF)
#
# Sessions: every entry of the live registry whose process is alive. With no registry, a
# session whose transcript was written in the last BOARD_SESSION_WINDOW_MIN minutes.
# An entry that kept an old session id while its process went on in another session (a
# clear, a resume, a hand-over) is shown as that session, "was <old id>" in its state: found
# by the transcripts' continued-in and derived-from records, else by the newest transcript of
# its folder and cwd that no entry claims (dev/lib/agent_sessions.py, resolve_registry). A
# transcript two entries could have gone on in goes to neither, with a note. Its counts
# include the lines, in the window, of the sessions it went through; a line a later
# transcript copied counts once. The names file still names it by the old id.
#
# Other agent CLIs (BOARD_CLIS, as on the board: status-board.sh): a session of another CLI is
# read by its adapter (dev/lib/agent_sessions_<cli>.py) and listed when it was written in the
# last BOARD_SESSION_WINDOW_MIN minutes (with --all, also when it was written in the window:
# ended). It is labelled "<cli> · <project> · <name>" and its state line starts with the CLI.
# What the CLI does not record is "?", never 0: Codex records no PR links (PRS "?"), no calls
# that write, and for some sessions no tokens (TOKENS and CALLS "?"). Its cost is the growth of
# the CLI's own token count over the window. Its verdict follows the rules below, but one that
# needs a count the CLI lacks is not given: no output only with its tokens and the human's
# turns, spinning only by its ledger targets, idle-burn never (no scheduled wakes); with no
# token data and a write in the window it has done something (on track or no evidence, as its
# commits and milestones say; its PRs are not read). The header's cost, the digest and the
# Discord summary then give one total per CLI, each with how many of its sessions had no
# token data: token counts of different vendors are never added together. The context line
# names each CLI's budget (BOARD_CONTEXT_BUDGET_<CLI>). The QUOTA lines are one per plan.
#
# Lanes (dev/lib/lanes.py): what each worktree delivered in the window, whoever worked in it,
# from git, GitHub and the run ledger, so that work done from any agent CLI, or from none, shows
# with no adapter. A lane is one worktree of a project that BOARD_PROJECTS lists ("git worktree
# list --porcelain" in it; with the list empty there are no lanes, not even this repo's). A lane
# is shown when it has work in the window:
#   commits   on its branch (a detached worktree: its HEAD), dated in the window, that the
#             remote's default branch does not hold (origin/HEAD, else origin/main or
#             origin/master); merges left out
#   PRs       opened and merged in the window whose head is its branch, in the repository of the
#             project's origin remote (one gh call per project, cached as the PRs are; a fork's
#             PR from a branch of the same name is not counted); "?" with --no-gh or no GitHub
#             remote, with a note
#   runs      scarce-run trials in the window (passed/all) of the ledger's launches whose cwd is
#             inside the worktree (the deepest one when worktrees nest); "-" with no ledger
#   sessions  the listed sessions of any CLI that worked in it, as "<cli>:<label>" without the
#             project; "-" when no known session did (a CLI with no adapter, a session that
#             ended: --all lists those)
# Text: a row per lane (LANE: the folder name, with the project in front unless the name starts
# with it; BRANCH; COMMITS; PRS OPENED; PRS MERGED; RUNS; SESSIONS), the main worktree first;
# sessions that do not fit their column are counted there and named on the lines below. A
# session's own row and block are as before. The totals (the header, digest and Discord
# summary) come from the lanes alone and count each thing once: a commit two lanes' branches
# hold, a PR, a launch. A session in no lane (a scratch folder) is listed as before.
#
# A session's label (dev/lib/agent_sessions.py, "session names"): the label that
# REPORT_NAMES_FILE gives its id (lines "SESSION-ID-PREFIX<TAB>LABEL"), else the latest
# "Name: ..." line the human typed in it, else its title; with its project in front, and the
# first 4 characters of its id when two sessions would read the same.
#
# The Discord message: embeds, because Discord renders no table in a message. Within Discord's
# limits (10 embeds, 6,000 characters over all of them):
#   the summary     title "Team report · <weekday date> · last <N>h"; the QUOTA lines with the
#                   percentage and the state in bold, then the verdict counts; fields Sessions,
#                   Calls, Tokens, Waste (the tokens of wakes that changed nothing and their
#                   share, or none); the context line, the milestone lines and the lanes line.
#                   Red when a quota window is critical or a session is stale, spinning or
#                   idle-burn; amber when a window is fast or a session waits on the human,
#                   has no output or has no evidence; else green.
#   a session each  waiting on you, spinning, stale, idle-burn, no output, then on track,
#                   no evidence. Title: the label, a link to the session's Remote Control
#                   page when it has one. Colour, from the verdict alone: red (stale,
#                   spinning, idle-burn), amber (waiting on you, no output, no evidence), green.
#                   Description: the goal, else the recap, in 160 characters. Fields Verdict,
#                   Tokens (volume and calls), Context (now, "!" when over the budget, and the
#                   peak when it differs), PRs ("3 opened · 2 merged"), Commits, Milestones,
#                   and Needs you when there is one.
#   the last one    the idle and quiet sessions by label and verdict, in grey; and the
#                   sessions that did not fit, the least urgent, by label and verdict, with
#                   their count in its title.
#   lanes           after them, when a lane has work: "Lanes · N with work", a line per lane
#                   (label, branch, commits, PRs opened and merged, runs, its sessions or "no
#                   known session"), in grey, at most 1,200 characters ("and N more in the
#                   full report"). Its room is kept first: the sessions get what is left.
#
# One block per session:
#   state     kind, status and its age, up-time, the projects and branches it worked in
#   goal      the latest "/goal ..." the human typed (or the goal check-in the CLI repeats);
#             else the "Goal:" line of the human's first message in the window; else the
#             latest "Goal:" line the session wrote itself; else "(not stated)" and the title
#             A "Milestone: <label>" line (read as the Goal: line is) names the session's own
#             milestone: it is shown first, and the verdict note says when it did not move.
#   recap     the latest recap the CLI wrote for an absent user (from the transcript's last
#             256 KB), else the first 200 characters of the last message that ended a turn
#   needs you the sentence after "Needs you:" in that last message
#   link      the session's Remote Control page, when its registry entry names one
#             (bridgeSessionId): where the human answers it from a phone
#   delivered in the window: the PRs it linked that were opened and that were merged in it
#             (states by one gh call per repository, cached for BOARD_GH_CACHE_SEC seconds;
#             "+N?" for PRs not checked); commits on the branches it worked on that the
#             remote's default branch does not hold; its milestones (below), its own first
#   activity  passed and failed scarce-run trials of its launches (dev/lib/scarce-run.sh's
#             ledger, by session id, else by worktree); calls that write (below); turns;
#             messages from the human; subagents written in the last
#             BOARD_SESSION_WINDOW_MIN minutes and pending background agents
#   cost      in the window, the session and its subagents: model calls and token volume
#             (input side + output; the streamed copies of one call count once, with the
#             largest usage; a cache read counts in full, so this is volume, not money);
#             context now and at its peak; compactions; scheduled wakes
#
# Who a prompt is from: a user line is the human's only when it is not marked isMeta and is no
# tool result, compaction summary, task notification, message from another session or text the
# CLI injects. A scheduled wake is a prompt the CLI's scheduler sent (turnOrigin "scheduled",
# a goal check-in, or on older versions an isMeta prompt that starts a turn). A wake "changed
# nothing" when its turn made no call that writes and started no agent; it was "a look and a
# short reply" when it also made at most one tool call and wrote under REPORT_SHORT_REPLY
# characters.
# A call that writes: a tool in REPORT_WRITE_TOOLS, or a shell command that matches
# REPORT_CHANGE_COMMANDS (git commit/push/merge/rebase..., gh pr|issue create/merge/comment...).
#
# Verdict: the first rule that matches, with its reason.
#   stale           status busy, and nothing written for over REPORT_STALE_MIN minutes
#   idle-burn       at least REPORT_IDLE_WAKES scheduled wakes, and at least REPORT_IDLE_SHARE
#                   percent of the window's calls are in wakes that changed nothing
#   no output       over REPORT_NO_OUTPUT_TOKENS tokens in the window, and no PR, commit or
#                   milestone in it and no message from the human
#   spinning        a target of its scarce-run launches is stopped or parked; or at least
#                   REPORT_SPIN_CALLS calls and nothing to show (no PR opened or merged, no
#                   commit, no passed trial, no call that writes)
#   waiting on you  idle, or its turn has ended, and its last message has a "Needs you:"
#                   sentence, or a recap newer than the human's last message names an action
#                   for the human ("your call", "you choose", "waiting on you" ...)
#   idle            alive, its status idle or waiting (for a person), and no call in the
#                   window: never stale, which is for a busy session
#   on track        evidence in the window: a commit, a PR opened or merged, or a milestone
#                   count above 0 on its row. Calls that write, passed runs and PRs whose
#                   state was not checked are shown in the reason but are no evidence.
#   no evidence     calls in the window (for another CLI with no token data: a write in it),
#                   and none of that evidence; the reason says what it did instead and when
#                   the milestones or PRs could not be read
#   quiet           nothing in the window (busy and not yet stale, ended, or no transcript)
# The context budget (BOARD_CONTEXT_BUDGET) is no verdict: CTX has a "!" and the header counts
# the sessions over it. The verdict counts (the header, the digest and the Discord summary) give
# each verdict its own number.
# Order: waiting on you; stale, idle-burn, no output, spinning; on track, then no evidence, by
# volume; idle; quiet.
#
# Milestones: what a project counts as progress (dex entries caught, story checkpoints
# passed ...), from a command the project supplies. Every project in BOARD_PROJECTS with a
# session in the window must supply one: without it the header and its sessions say
# "milestones: NOT SUPPLIED" (the report is still written).
#   REPORT_MILESTONES   lines "PROJECT-FOLDER-NAME<TAB>COMMAND" (the folder name of the
#                       project's main worktree). The command runs once per report with sh -c
#                       in that folder, with REPORT_SINCE_EPOCH and REPORT_UNTIL_EPOCH (the
#                       window, [since, until)) and REPORT_PROJECT_DIR in its environment,
#                       for at most REPORT_MILESTONES_TIMEOUT seconds (20). It prints lines
#                         KEY<TAB>LABEL<TAB>COUNT[<TAB>DETAIL]
#                       KEY: a session id or a prefix of one (6 characters or more), a
#                       worktree path, a branch name, lane:<name> for a lane of the
#                       project's contract (below), or * for the whole project; a session
#                       shows the lines its key matches, and * lines go in the header as
#                       "Project milestones". A lane: line is shown on every session whose
#                       branch in the window, or worktree (its path or folder name), matches
#                       the lane's where pattern (a shell glob, as frlg/*): a session on a
#                       branch two lanes match shows both. Each lane's lines also go in the
#                       header as "Lane milestones", and a lane: key that names no lane of
#                       the contract is a note. COUNT is a whole number; DETAIL, when given, the
#                       ids of the items counted, comma-separated, as many as COUNT. A command
#                       that fails or is slow gives "milestones: unavailable (<reason>)" once
#                       in the header, never a failed report.
#   A project with no REPORT_MILESTONES line supplies its command itself, in its checked-in
#   contract file dev/harness-contract.conf (template: dev/harness-contract.conf.example): a
#   line MILESTONES_CMD=COMMAND, and one LANE=name | where | goal | label | resource line per
#   lane of work. The file is read as text; only the command is run, as above. When the main
#   worktree's checkout has no such file (a branch from before it), it is read from the
#   remote's default branch as git holds it (origin/HEAD, else origin/main or origin/master;
#   no fetch): its LANE lines count, but its command is not run from a checkout that lacks its
#   files, and the header says "milestones: contract is on <branch> but not in this
#   checkout" (a REPORT_MILESTONES line still wins). "milestones --check" also checks the
#   file: every line parses, lane names differ, every lane: key the counter printed in the
#   last 7 days names a lane, and it warns about a lane whose label the counter did not print
#   then.
#   The rule a counter follows: its counts come from records a program wrote (a results
#   table, a ledger, git, the tracker), never from what an agent said it did, and each label
#   names a thing a person could verify. "milestones --check" tests what it can of that: the
#   command exits 0 in time; every line parses; two runs over one window agree; the window's
#   counts are the sum of its two halves' (key by key, label by label); DETAIL has as many
#   items as COUNT; a window of no time counts nothing.
#   Example, a ledger the project's programs append "EPOCH<TAB>KEY<TAB>LABEL<TAB>ITEM" to:
#     awk -F '\t' -v s="$REPORT_SINCE_EPOCH" -v u="$REPORT_UNTIL_EPOCH" '$1 >= s && $1 < u {
#       k = $2 "\t" $3; n[k]++; d[k] = d[k] (d[k] == "" ? "" : ",") $4 }
#       END { for (k in n) print k "\t" n[k] "\t" d[k] }' "$REPORT_PROJECT_DIR/ledger.tsv"
# (The Discord message has its own order, above.)
#
# Config: the board's file and variables (dev/status-board.conf.example), of which this
# script reads BOARD_TRANSCRIPTS_DIR, BOARD_SESSIONS_DIR, BOARD_SESSION_WINDOW_MIN,
# BOARD_CONTEXT_BUDGET, BOARD_GH_CACHE_SEC, the BOARD_QUOTA_ variables, BOARD_CLIS,
# BOARD_CODEX_DIR and BOARD_CONTEXT_BUDGET_CODEX, and its own.
# A variable set in the environment wins over the file.
#   REPORT_STALE_MIN        60
#   REPORT_IDLE_WAKES       6
#   REPORT_IDLE_SHARE       80
#   REPORT_SPIN_CALLS       150
#   REPORT_SHORT_REPLY      300
#   REPORT_TAIL_MB          megabytes read from the end of one transcript (64). A transcript is
#                           walked back only as far as the window; when the window reaches
#                           further than this, the block says what its counts cover.
#   REPORT_WRITE_TOOLS      "Write Edit MultiEdit NotebookEdit"
#   REPORT_CHANGE_COMMANDS  a regular expression (of python3) over a shell command
#   REPORT_NO_OUTPUT_TOKENS 20000000
#   REPORT_MILESTONES, REPORT_MILESTONES_TIMEOUT  above
#
# Other environment: GH (the gh executable, default gh), TEAM_REPORT_NOTIFY (the notify.sh to
# post with, default the one beside this script), TEAM_REPORT_NOW (epoch seconds, for tests).
#
# The registry and transcript formats are not a documented interface and may change: a field
# that is missing costs a line of the report, never the report.
# The program is dev/lib/team_report.py; dev/lib/agent-sessions.sh reads the config,
# dev/lib/agent_sessions.py is the session reader shared with the board, and dev/lib/lanes.py
# finds the lanes and what they delivered. Needs python3.
# git and gh are optional: what needs a missing one is left out, with a note.
# Exit codes: 0 whenever the report was written, also with notes; 4 usage error; 1 no python3
# or no agent-sessions.sh.

set -u

LIB=$(dirname "$0")/agent-sessions.sh
[ -f "$LIB" ] || { echo "team-report: $LIB not found (this script sources it)" >&2; exit 1; }
# shellcheck source=dev/lib/agent-sessions.sh
. "$LIB"
agent_sessions_conf team-report "REPORT_STALE_MIN REPORT_IDLE_WAKES REPORT_IDLE_SHARE
REPORT_SPIN_CALLS REPORT_SHORT_REPLY REPORT_TAIL_MB REPORT_WRITE_TOOLS REPORT_CHANGE_COMMANDS
REPORT_NO_OUTPUT_TOKENS REPORT_MILESTONES REPORT_MILESTONES_TIMEOUT" "$@"
TEAM_REPORT_NOTIFY=${TEAM_REPORT_NOTIFY:-$(dirname "$0")/notify.sh}
export TEAM_REPORT_NOTIFY

command -v python3 >/dev/null 2>&1 || { echo "team-report: python3 not found" >&2; exit 1; }

exec python3 -I "$(dirname "$0")/team_report.py" "$@"
