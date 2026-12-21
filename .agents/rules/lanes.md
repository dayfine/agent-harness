---
trigger: model_decision
description: Read before handing work to another agent CLI or starting an unattended run on another plan.
harness: reusable
---

# Lanes — another agent CLI, one unattended run per plan

A lane is a way to run model work: the primary plan, another vendor's CLI on
its own plan (Codex, Antigravity), or a metered API. Design:
`docs/design/scarce-runs-and-meter.md`, "Lanes" and "Any entry point".

## Each plan through its own CLI, one unattended run at a time

A plan is reached only through its vendor's own CLI, on the owner's machine.
No gateway or proxy sits on a plan login, and any fan-out goes to an API key.
An unattended run of another CLI (one no person is watching: a hand-off, an
advisory review) starts only through the launcher:

    sh dev/lib/lane-run.sh run --cli NAME --task BRIEF [--timeout S] -- COMMAND

and never with a bare `&`, `nohup` or a loop in the shell. The launcher takes
the plan's single slot, runs the command in its own process group, keeps its
output, records the CLI, the lane (folder and branch), the brief, the start,
the end and the exit code in its runs log, and stops the whole group when the
command ends, on a signal and at the time limit. It tells the human when the
run ends, and once when it has printed nothing for a while. A refusal (exit 3)
means the plan already has a run: wait for it, do not go around it.

Check the plan's quota before a hand-off (`codex-quota.sh --guard` for Codex).
Judge the run by what it pushed, never by what it says it did. See what is
running with `sh dev/lib/lane-run.sh list`; a run whose launcher is gone is
stopped with `sh dev/lib/lane-run.sh reap`, which only touches groups the
launcher recorded and is safe for any session to run.
