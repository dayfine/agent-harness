# agent-harness

Extracted from a production algorithmic trading system.

This repo provides the generic orchestration layer — a set of agent
definitions, rules, GitHub Actions workflows, and directory contracts —
that drive parallel feature development across multiple feat-agents,
with structural and behavioral QC gates, daily orchestrator runs, and
health/budget tracking.

It is not a runtime. It is a set of markdown files, YAML workflows, and
small POSIX shell helpers that Claude Code reads and executes against
your project.

## What's in here

```
.agents/
  agents/
    lead-orchestrator.md       — the daily driver; dispatches feat / QC / health agents
    harness-maintainer.md      — owns dev/ harness changes (status files, workflows, scripts)
    health-scanner.md          — light + deep code-health scans
    code-health.md             — applies fixes for findings the scanner produced
    qc-structural.md           — generic structural-review protocol (build, lints, architecture)
    qc-behavioral.md           — generic behavioral-review protocol (semantics, domain rules)
    feat-agent-template.md     — skeleton each project copies into its own feat-<name>.md
  rules/
    worktree-isolation.md      — invariants for isolation:worktree dispatches
    agent-liveness.md          — five ways dispatched agents stall, and the rule for each
    standing-rules.md          — the block every dispatched agent definition carries
    long-chain-ownership.md    — scripts wait, agents decide: runner, handoff, CI waits, budgets
    memory-consolidation.md    — "dreaming": curate the memory store on a churn-adaptive cadence; cross-repo tiers
    scarce-runs.md             — runs on a scarce device: gate, streak stop, re-plan, parking, untrusted cheaper tier, a check at the resource for any CLI; agents read verdicts
    ramp-up-brief.md           — the one-page brief a new problem class needs before its first probe on a scarce device
    lanes.md                   — each model plan only through its own CLI, one unattended run per plan, through lane-run.sh
  standing-rules.conf          — which agents must carry which standing-rules roles
.claude/skills/
  pr-tree/SKILL.md             — "print the PR tree and queue"; runs dev/lib/pr-tree.sh
  codex-dispatch/SKILL.md      — hand tasks to Codex, advisory Codex PR reviews, quota pacing
  memory-dream/SKILL.md        — run one memory consolidation pass (merge, verify, archive, promote, trim)
bin/
  agent-harness-check.sh       — every harness file carries a harness: layer tag
  agent-standing-rules-check.sh — every listed agent definition carries its standing rules
.github/workflows/
  orchestrator.yml             — daily orchestrator dispatch via claude-code-action
  health-deep-weekly.yml       — weekly deep health-scanner dispatch
dev/
  agent-feature-workflow.md    — shared workflow doc every feat-agent reads at session start
  lib/chain-runner.sh          — resumable step runner; exits on done / decision / failed, writes handoff.md
  lib/wait-pr-checks.sh        — bounded wait for a PR's checks; 0 green, 10 failed, 1 timeout
  lib/run-in-env.sh            — shell wrapper that execs commands inside the devcontainer
  lib/pr-tree.sh               — stacked-PR tree + review/send queue (config: dev/pr-tree.json; program: pr_tree.py)
  lib/codex-review.sh          — advisory Codex review of one PR, validated then posted (config: dev/codex-review.env)
  lib/codex-quota.sh           — Codex 5-hour / weekly usage, with --guard exits for pacing
  lib/agent_sessions_codex.py  — Codex CLI adapter: its sessions and plan quota on the board and team report (BOARD_CLIS)
  lib/agent_sessions_agy.py    — Antigravity CLI adapter: the same from its transcripts and `agy usage`
  lib/lanes.py                 — team report's lanes: commits, PRs and scarce runs per worktree, whoever (any CLI) worked there
  lib/codex-push.sh            — the only push Codex runs: current codex/* branch to origin
  lib/memory-dream-due.sh      — is a memory pass due? floor / ceiling / churn / index-fill (config: dev/memory-dream.conf)
  lib/scarce-run.sh            — ledger + gate + watched run for a scarce verifier; 0 passed, 10 failed, 3 refused; verify, key and shims bind the resource for any agent CLI (config: dev/scarce-run.conf)
  lib/scarce-run-hook.sh       — PreToolUse hook: refuses the raw scarce-run command outside scarce-run.sh
  lib/heavy-run.sh             — heavy-job launcher: slots, cores and declared memory per machine and per session, low priority, own process group, stops the group at the end; list, reap
  lib/heavy-run-hook.sh        — PreToolUse hook: refuses a raw heavy command (HEAVY_RAW_PATTERNS) outside heavy-run.sh
  lib/machine-watch.sh         — processor and memory per agent session, orphans, disk and load limits; --alert pushes, --enforce lowers the priority of a session over its budget (programs: machine_watch.py, session_budget.py)
  lib/lane-run.sh              — launcher for unattended runs of another agent CLI: one slot per plan, runs log, notify at the end or when quiet; list, reap
  lib/worktree-gc.sh           — removes finished worktrees (PR merged, clean and pushed, or scratch unchanged 3 days; leftovers archived), expires archive branches; dry run unless --apply; check-add for the hook
  lib/worktree-add-hook.sh     — PreToolUse hook: refuses `git worktree add` while a MACHINE_DISK_BUDGETS folder is over budget
  scarce-run.conf.example      — example config for the two scripts above
  harness-contract.conf.example — a project's own contract: its milestone command and its lanes (team-report.sh reads dev/harness-contract.conf)
  lib/brief-check.sh           — checks ramp-up briefs, says which checked brief covers a target, starts a new one (folder: SCARCE_BRIEF_DIR)
  ramp-up-brief-template.md    — the brief's seven parts; brief-check.sh new copies it to dev/briefs/<class>.md
  lib/ready-tasks.sh           — which tracked tasks can run now on each scarce resource; next --resource R picks one
  lib/session-notices.sh       — tell running sessions what changed since they started: post a notice; a hook hands it to each session once
  lib/notify.sh                — push to the human (Discord, desktop): needs-you / done / info, deduped, open items kept; also a Claude Code hook
  lib/status-board.sh          — one screen for the human: what needs you, what runs, where each PR stands (program: status_board.py)
  lib/team-report.sh           — the stand-up per agent session: goal, output, cost, verdict (program: team_report.py)
  lib/agent-sessions.sh        — the board's config for the two scripts above; their session reader is agent_sessions.py
  lib/token-meter.sh           — what the tokens bought: one markdown report from local session transcripts (program: token_meter.py)
  lib/session-brief.sh         — SessionStart / PreCompact hooks: newest handoff doc, main CI; warns when no handoff is dated today
  plans/README.md              — conventions for `dev/plans/<feature>-<YYYY-MM-DD>.md` files
  status/_index.md             — skeleton index of tracked work
```

## Handing this to an agent

Paste the brief below to an agent working in the repo that should adopt the
harness. It is written to that agent.

> **Adopt agent-harness's agent-liveness and long-chain patterns in this repo.**
>
> Clone https://github.com/dayfine/agent-harness next to this repo
> (`git clone https://github.com/dayfine/agent-harness ../agent-harness`), then read, in order:
> `.agents/rules/agent-liveness.md` (five ways dispatched agents stall, the rule for each),
> `.agents/rules/long-chain-ownership.md` (scripts wait, agents decide), and
> `.agents/rules/standing-rules.md` (the block every dispatched agent definition carries).
>
> **The pattern.** Subagents never wait on anything outside their own turn, because nothing
> wakes a subagent once its turn ends. A stage agent commits, pushes, opens the PR, reports the
> PR number and tip SHA, and stops. Scripts own all waiting and sequencing:
> `dev/lib/chain-runner.sh` runs a resumable chain of steps (exit 0 done, 10 a step needs a
> decision, 1 a step failed; writes `handoff.md` each time) and `dev/lib/wait-pr-checks.sh`
> waits on CI with a cap on polls (0 passed, 10 a check failed, 1 at the cap). The dispatcher
> runs these as harness-tracked background tasks, reads only `handoff.md` when one exits, and
> starts a fresh agent with a short brief for each stage that needs a decision. Every wake
> re-reads the whole context, so one agent watching an hours-long chain mostly pays to re-read
> itself.
>
> **Install.** No harness yet: `sh ../agent-harness/bin/agent-harness init .`
> Existing harness: list first, copying nothing:
> `yes n | AGENT_HARNESS_UPSTREAM=../agent-harness sh ../agent-harness/bin/agent-harness sync`,
> then re-run without `yes n |` and answer per file. Sync offers updates to `harness: reusable`
> files and offers `harness: template` files only when missing. It keeps local frontmatter but
> replaces a reusable file's body: read each diff first if this repo edited those files.
>
> **Then:**
> 1. For each agent this repo dispatches, paste the standing-rules block for its role from
>    `standing-rules.md` into its definition. Fill in the `<TODO>` build, test and checkout
>    commands; keep the checked phrases word for word.
> 2. List those agents and roles in `.agents/standing-rules.conf` (`<agent> all build`, or
>    `<agent> all review` for a reviewer).
> 3. `sh bin/agent-standing-rules-check.sh` and `sh bin/agent-harness-check.sh` must pass; keep
>    both in CI (`.github/workflows/harness-check.yml` runs them).
> 4. Cut from dispatch briefs anything the standing rules now cover. A brief carries only the
>    task: issue or PR, tip SHA, scope, prior review, rework iteration (about 0.5 KB).
> 5. Move one real multi-step chain to `chain-runner.sh`, with `wait-pr-checks.sh` as its CI
>    step. Record tokens per completed step before and after.
>
> **While doing this:** don't wait for your PR's CI; report the PR and stop. Every wait loop
> you write has an iteration cap. Keep secrets and licensed data out of step output
> (`handoff.md` quotes the end of the stopping step's log; `CHAIN_TAIL_LINES=0` turns that
> off). One PR for the install and standing rules, a separate PR for the first chain
> migration. If something here doesn't fit this repo, open an issue on dayfine/agent-harness
> rather than changing your copy in place.

## Three-layer model

Every `.agents/agents/*.md` and `.agents/rules/*.md` carries a
`harness:` frontmatter field. There are three values:

| Layer        | Meaning                                                          | Lives in            |
|--------------|------------------------------------------------------------------|---------------------|
| `reusable`   | Ship as-is. Generic across any project.                          | this repo           |
| `template`   | Skeleton each consuming project copies and fills in.             | this repo (with `<TODO>` placeholders) |
| `project`    | Project-specific. Domain rules, tool lists, lint names, etc.     | the consuming repo  |

The QC agents are split along the **methodology / authority seam**:

- The `.md` under `.agents/agents/qc-{structural,behavioral}.md` describes
  the generic review protocol (when it runs, how it formats findings,
  how it pass/fails). It is `harness: reusable`.
- The companion `.agents/rules/qc-{structural,behavioral}-authority.md`
  in the consuming project lists the project's specific lint names,
  architecture constraints, domain references, test framework, etc.
  Those files are `harness: project` and live only in your repo.

## How to consume this harness

There is no published CLI yet (planned: `bin/agent-harness init` — see
"Planned tooling" below). For now, manual steps:

1. Clone this repo's contents into your new project's root.
2. Delete the harness-only `LICENSE` and `README.md` if you want your
   own; keep the `.agents/`, `.github/workflows/`, and `dev/` trees.
3. Replace `<TODO>` placeholders in:
   - `.agents/agents/feat-agent-template.md` — copy to
     `.agents/agents/feat-<your-feature>.md` per active track and fill in.
   - `.agents/agents/lead-orchestrator.md` Configuration block — set
     repo URL, container image, track names, feat-agent names, branch
     conventions.
   - `.github/workflows/orchestrator.yml` — secret names, image refs,
     branch patterns, cron slots.
   - `dev/status/_index.md` — add one row per active track.
4. Write your project-specific authority files for QC:
   - `.agents/rules/qc-structural-authority.md` — your lints, build
     gates, architecture constraints. `harness: project`.
   - `.agents/rules/qc-behavioral-authority.md` — your domain
     references, test conventions. `harness: project`.
5. Write any `feat-<name>.md` agents your project needs (one per track).
   These are `harness: project`.
6. Adjust `dev/agent-feature-workflow.md` for your toolchain. The
   shipped version is tool-agnostic with placeholders; edit to match
   your stack. (See `dev/agent-feature-workflow-example.md` for inspiration).

## Intake sources — single-dev vs public-user projects

The shipped harness assumes a **single-developer model**: the human
maintains `dev/status/<track>.md` files as the canonical source of
"what's being worked on." The orchestrator reads those files at the
start of every session, picks the highest-priority open item per
track, and dispatches `feat-*` agents accordingly.

Projects with **public users** have a second input stream — GitHub
Issues (or the equivalent: project board, milestones, external
ticket system). Issues are not in `dev/status/`; they arrive
asynchronously, at unpredictable cadence, and not every Issue is a
real track. Consuming the harness in such a project needs an
explicit **triage layer** between the Issue stream and the
orchestrator's status-driven loop.

Two ways to wire this in:

**Option A — Issues are the canonical source.** Every track in
`dev/status/` corresponds to one Issue (or epic). The orchestrator's
Step-2 read becomes "list open Issues with label `track`," and
`dev/status/` is regenerated from that or skipped entirely. The
single-dev model collapses to a special case.

**Option B — Issues feed `dev/status/` via triage.** A separate
`intake-triage` agent (template provided as `feat-agent-template.md`'s
sibling — copy it and customise) polls Issues, classifies each (bug
fix → `cleanup/<short>` branch via code-health; feature → new
`dev/status/<track>.md` file; question → close with response;
duplicate → close), and writes status entries the orchestrator then
picks up. The orchestrator's logic doesn't change.

For 1–10 issues/month, Option B with a once-a-day triage subagent is
simpler. For higher volume, Option A keeps the Issues board as the
single source of truth.

The harness ships **neither** by default. Add what your project needs:

```
.agents/agents/intake-triage.md     # harness: project — your triage rules
dev/intake/                         # optional dir for cached/processed Issue state
```

If you write a generic-enough intake-triage template that works for
many projects, contribute it back as a `harness: template` agent.

## Updating from upstream

Use `agent-harness sync` to pull in upstream improvements to
`harness: reusable` files. Run from your consuming project's root:

```bash
agent-harness sync
```

The tool clones the upstream repo at the pinned `AGENT_HARNESS_TAG`
(defaults to `main`), diffs each reusable file, and presents a
per-file `[y/N/skip]` prompt. Local frontmatter is always preserved;
only the body content is updated. It covers `.agents/`, `.agents/agents/`,
`.agents/rules/`, `.github/workflows/`, `dev/lib/` and `bin/` (the harness's own
`bin/test-*` excepted). `harness: template` files are offered only when
missing locally, never overwritten, since you fill them in.

```bash
# Pin to a specific release
AGENT_HARNESS_TAG=v0.1.0 agent-harness sync

# Use a local clone (no network required)
AGENT_HARNESS_UPSTREAM=../agent-harness agent-harness sync
```

## Hooks

`dev/lib/session-brief.sh` is a pair of Claude Code hooks (POSIX sh, always exits 0).
`brief` runs at SessionStart and prints the newest handoff doc (picked by the date in its
name, warned when older than 3 days), main CI, and an optional gate-status table.
`precompact` runs at PreCompact and warns, never blocks, when no handoff is dated today.
Add to `.claude/settings.json` (already in the template there):

```json
{
  "hooks": {
    "SessionStart": [{ "matcher": "startup|clear", "hooks": [
      { "type": "command", "command": "sh \"$CLAUDE_PROJECT_DIR/dev/lib/session-brief.sh\" brief", "timeout": 30 } ] }],
    "PreCompact": [{ "hooks": [
      { "type": "command", "command": "sh \"$CLAUDE_PROJECT_DIR/dev/lib/session-brief.sh\" precompact", "timeout": 10 } ] }]
  }
}
```

Configure with environment variables: `HANDOFF_GLOB` (default
`dev/notes/next-session-priorities-*.md`, relative to the repo root), `HANDOFF_TZ` (default
`UTC`; defines "today"), and `GATE_STATUS_CMD` (optional, e.g. `sh dev/scripts/pr_gate_status.sh`;
skipped when unset or not found). Test: `sh bin/test-session-brief.sh`.

## Tests

Each script in `dev/lib/` and `bin/` has its test in `bin/test-<name>.sh`, and
`.github/workflows/harness-check.yml` runs them all. When a script's logic lives
in a Python file (`dev/lib/token_meter.py` behind `token-meter.sh`), that logic is
tested function by function with `unittest` in `dev/lib/<name>_test.py`, beside the module (standard
library only; run it with `python3 -B` so it leaves no `__pycache__`), and the
`.sh` test is only an end-to-end smoke test of the entry point and the output as
a whole.

## CLI tooling

All three subcommands are implemented and available in `v0.1.0`:

| Command | Description |
|---|---|
| `agent-harness init <target-dir>` | Bootstrap a new project from this template |
| `agent-harness sync` | Interactively pull `harness: reusable` updates and missing templates from upstream |
| `agent-harness check` | Verify every agent/rule/workflow/script carries a `harness:` tag |

## Source

Extracted from a production algorithmic trading system.
on 2026-04-26. The `harness:` frontmatter on each source file was the
strip filter — `reusable` and `template` files came along; `project`
files stayed behind.

## License

MIT. See `LICENSE`.
