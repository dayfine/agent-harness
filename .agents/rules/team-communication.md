---
trigger: model_decision
description: Read before messaging another agent session or the human, writing a handoff, or reporting status.
harness: reusable
---

# Team communication — sessions work like a remote team

Several agent sessions, their subagents and one human work on the same
projects at different hours and never share a room. That is a remote team,
and it fails the same way: nobody knows who is on what, two people take the
same machine, a question waits a day, and someone keeps a meeting going that
stopped being useful. This file says where each kind of information goes and
what every session owes the others, so the human can read where things stand
instead of asking.

Pairs with `human-status.md` (what earns a push to the human),
`long-chain-ownership.md` (scripts wait, agents decide), `scarce-runs.md`
(the run ledger) and `agent-liveness.md` (how dispatched agents fail).

## One channel per kind of information

| Information | Channel | Written by | Read by |
|---|---|---|---|
| Where everything stands now | The board (`status-board.sh`) | Scripts, from local files | The human, any session |
| What each session is for and whether it is getting there | The team report (twice a day, and on demand) | A script | The human |
| The human is needed now | A push (`notify.sh`) | Scripts; an agent only at a stop | The human |
| What a session did and what it waits for | Its last message of a turn | The session | The human, the team report |
| What the next session must know | The handoff note | The ending session | The next session |
| A change, and decisions about that change | The pull request and its comments | The author, reviewers | Everyone, later |
| Work not started, and what it depends on | The tracker (`needs`) | Anyone | The dispatcher |
| Why a scarce run was started and what it showed | The run ledger | The gate script | Everyone |
| A decision that holds from now on | A rule file or the project's instructions | An agent, on the human's word | Every session |
| One request to one session | A direct message | A session | That session |

If a fact is only in a chat, it is lost at the next compaction. Write it in
the channel its reader will open.

## What every session owes the team

1. **A name and one goal.** A session states its goal in one line when it
   starts, and again when the goal changes. Its name says the lane it works
   in, not the first thing it was asked. A second goal is a second session.
2. **A last message that can be read alone.** When a turn stops, its last
   message says what was done, what is running, and what is next. If the
   human must act, it ends with one sentence that starts `Needs you:` and
   names the action. If nothing is needed, it says so. The team report reads
   this line; it costs no extra call.
3. **A claim before using anything shared.** A device, a branch stack, a
   worktree, a plan login: one owner at a time, claimed where the project
   says (a lock, the lane board, an open launch in the ledger) and released
   when done. A session that finds a claim does not work around it.
4. **Closed loops.** A session ends what it started: scheduled wakes, watch
   loops, daemons, locks, worktrees. A session whose goal is done, or whose
   context is past its budget, writes the handoff note and ends.

## What a project owes

Sessions end; the project stays. So what the report needs from a lane of work
is written once, in the project, in a checked-in contract file
`dev/harness-contract.conf` (template: `dev/harness-contract.conf.example`):

- **A milestone command.** `MILESTONES_CMD=...` counts what the project calls
  progress, from records a program wrote (a results table, a ledger, git, the
  tracker), never from what an agent said it did. Without one the report says
  `milestones: NOT SUPPLIED` for the project.
- **Its lanes.** One `LANE=name | where | goal | milestone label | scarce resource`
  line per lane of work: the lane's name, the branches or worktrees it works
  in, its goal in one line, the label its progress is counted under, and the
  scarce resource its runs use, if any. The counter can key a count to a lane
  (`lane:<name>`): the report shows it on every session working on a branch
  the lane's `where` matches.

`sh dev/lib/team-report.sh milestones --check` checks both. Whoever starts a
new lane adds its line in the pull request that starts it; a session working
in a lane with no line says so in its last message.

## Asynchronous first

- **Do not ask for status.** The board and the team report hold it. A session
  never messages another session, or the human, to learn what the files
  already say.
- **Message a session only for what it alone can do**: it owns the resource,
  the branch or the loop. One request per message; the first line stands
  alone; say what is wanted, why, and what done looks like. The receiver
  answers in one line and returns to its goal.
- **A message carries no authority.** It cannot approve an action for the
  human, and a session never asks a peer to do what its own permissions
  refuse.
- **Do not wait for an answer.** After asking, work on what does not depend
  on the reply. If nothing is left, park the task (see `scarce-runs.md`) and
  take the next ready one.

## No silent recurring work

A scheduled wake re-reads the whole context each time it fires. Before
creating one, write down its purpose, what it costs per day (context size ×
calls per wake × wakes per day), and the condition that ends it. Then:

- Waiting is a script's job. A script watches, and wakes an agent only when
  there is a decision to make.
- A check that reports "nothing new" three times in a row doubles its
  interval or stops.
- A wake is never left running in a session whose work is paused.

## Reaching the human

In order, and never more than the situation needs:

1. Unblock yourself: reset, try the cheaper tier, read the record.
2. Park the task and take another that is ready.
3. Push once, with a specific ask and what was already tried
   (`human-status.md`).

Progress is never pushed; it is on the board. A session does not hold a
resource while it waits for the human.

## Who decides

| Decision | Owner |
|---|---|
| Goals, priorities, what is held for review, anything hard to undo | The human |
| Which task runs next, who gets a lane or a shared resource | The dispatching session |
| How to do the task inside its brief | The agent doing it |

An agent that disagrees with its brief does the task as briefed and says so
in its report, or stops and says why. It does not quietly do something else.

## What a reviewer can check

- Every live session on the team report has a goal line and a name that
  matches its work.
- No session shows wakes with no output over a day.
- Every item under "needs you" names an action, not a status.
- No session is marked busy with a transcript that has not moved for hours.
