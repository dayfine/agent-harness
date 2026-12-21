---
trigger: model_decision
description: Read when a target is parked or blocked and you must choose what to work on next.
harness: reusable
---

# Task graph — after a park, a lookup says what runs next

A scarce resource (a device, a long job) should not idle because one target
is parked, and should not be spent on a task whose needs are not met. So
"what is ready next" is not judged from prose: tasks declare it, and
`dev/lib/ready-tasks.sh` looks it up. Pairs with `scarce-runs.md` (the gate
that parks a target) and `human-status.md` (what earns a push to the human).

## What a task declares

The tracker stays the project's own: its issues, or a file (`dev/tasks.tsv`).
The script only reads it. Each task says three things, as lines of the issue
body or columns of the file:

- `Needs: #12, #15` — the tasks that must be done first.
- `Resource: device-a` — the scarce resource it uses, when it uses one.
- `Targets: a.01, a.02` — the targets in the scarce-run ledger that are its.

Write them when the task is filed, not after a park. A task is **parked** when
one of its targets is parked, **blocked** when a need is not done, and
**ready** otherwise. A need the tracker does not know blocks.

## After a park

1. The dispatcher asks `sh dev/lib/ready-tasks.sh next --resource <R>`.
2. Exit 0: it printed a ready task that uses the resource. Run that one.
3. Exit 1: nothing can use the resource, and the line it printed says why.
   - Scarce runs on the resource stop. Work goes on at the cheaper tiers:
     the parked target, and the ready tasks `list` shows under `(any)`.
   - If the line names ready tasks elsewhere, do those: the resource has work
     again when they are done.
   - Otherwise the human gets one push with the ask (`human-status.md`):
     what was tried, the graded numbers, and what is asked for.

In a linear chain every later task needs the parked one, so a park always
reaches the human. With several tracks it reaches them only when no track has
a ready task. Do not mark a task done, or cut a `Needs` line, to free the
tasks behind it: only the human unparks or decides to skip.

## What a reviewer can check

- **T1.** Every open task that uses a scarce resource names it and its targets.
- **T2.** `ready-tasks.sh check` passes.
- **T3.** After a park, the next scarce run is the task `next` printed.
- **T4.** No push about a parked target while `next` exits 0 for its resource.
