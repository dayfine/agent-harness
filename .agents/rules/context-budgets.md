---
trigger: always_on
harness: reusable
---

# Context budgets — a call costs what it carries

Every model call re-reads the session's whole history. A session that has
grown to 300k tokens pays 300k for each step, whether the step is a design
decision or a one-line status check. In the source project's first metered
week, most sessions peaked above 150k and those sessions held nearly all of
the token volume. The work was not unusually hard; the sessions were long.

This file sets a budget per role and says what happens at the budget.
Pairs with `long-chain-ownership.md` (scripts wait, agents decide),
`team-communication.md` (no silent recurring work) and `agent-liveness.md`
(keep briefs short).

## Budgets

Starting values. A project may set its own in its instructions.

| Role | Budget | At the budget |
|---|---:|---|
| Stage agent: one bounded task from a brief | 150k | Finish the current step, write the report, end. |
| Dispatching session | 150k | Compact or hand off before the next stage and before any wait. |
| Reviewer | The brief and the diff | A fresh agent for each review. |
| Watcher | None | Watching is a script's job, not an agent's. |

## Rules

1. **One task, one agent.** A stage starts in a fresh agent with a brief and
   ends with a report. The dispatcher reads the report, never the transcript.
2. **Files carry the bulk.** Logs, diffs, tables and reports are written to
   files. What comes back into a context is the part needed for the next
   decision: a tail, a count, a verdict.
3. **Do not wait inside a large context.** Before a wait, a session past half
   its budget compacts or hands off. A script waits and wakes an agent when
   there is a decision to make.
4. **Do not wake a large context.** A scheduled wake costs the context size
   times the calls per wake, every time it fires. See
   `team-communication.md` for what must be written down first.
5. **Read parts, not wholes.** A range of a file, a field of a record, a
   small image. A read that cannot be bounded goes to a fresh agent that
   returns the answer.
6. **Past the budget, start nothing new.** The session writes the handoff
   note and ends. The next session starts from the note, not from the
   history.

## How it is seen

- The board marks a live session that is over its budget.
- The weekly meter lists the sessions over budget and their share of the
  volume.
- The team report gives such a session the verdict "over budget".

The budget is not enforced by a block. A hard stop can land in the middle
of a run on a scarce resource; a visible number and a named session do not.

## What a reviewer can check

- The share of token volume in calls above the budget falls week over week.
- No session over budget has scheduled wakes.
- Each dispatched stage has its own agent and a report file.
- A session that waited more than a few minutes did so in a script.
