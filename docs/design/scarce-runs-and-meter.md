# Design: scarce runs, the meter and lanes

Status: agreed design, 2026-12-20. Build order steps 1 to 5 are on main.
"Any entry point" and "The machine's own resources" were added the same day
and are proposed, not yet built.

## Summary

The harness gains four things, all as rules and small scripts in the style
of the rest of this repo. There is still no runtime and no control plane: the
agent session stays the orchestrator.

1. **A gate on scarce runs.** When acceptance needs a resource that is slow,
   serial or costly, every run on it must be started through a script that
   records why the run exists and refuses runs that repeat a known failure.
2. **A ramp-up method.** Before spending scarce runs on a new kind of
   problem, an agent writes a one-page brief that names the scarce verifier,
   the cheaper tiers under it and the stop rules.
3. **A meter.** One weekly report of what the model tokens bought: tokens per
   accepted result and tokens per scarce run.
4. **A view for the human.** A board, a team report and a push channel, so
   that the human reads where things stand instead of asking, and a rule for
   how sessions communicate.

5. **Any entry point (proposed).** The same gate, report and push for a
   session started from another agent CLI, by binding each of them to a layer
   every CLI shares and keeping CLI-specific code in small adapters.
6. **The machine as a shared resource (proposed).** Processor, memory and
   disk are shared by every session on a machine. Heavy jobs start through
   a launcher that limits and cleans them up, a script watches for overuse
   and orphans, and a rule says who escalates and who may stop what.

Moving work to other model providers is the last and smallest part. The
measurements below say that most waste is in how the loop is run, not in
which provider runs it.

## Why

Two findings from the projects this harness came from.

**Scarce runs were spent on repeats.** In a project whose acceptance check is
a real device, one target was run 55 times with 4 passes, and almost all of
its failures were at the same step. Across about 5,600 recorded runs, 335
failures were the fourth or later in a row at the same step. The rules that
should have stopped this existed in writing ("one hypothesis and one
prediction per run", "after about ten runs, step back"). Nothing enforced
them. A simulator of the same target passed about nine runs in ten while the
device passed about one in ten, and tuning continued against both.

**Model spend was mostly long sessions waking often.** A scan of local
session transcripts showed that nearly all input volume was sessions
re-reading their own context, that most of it was in calls with very large
contexts, and that almost all of it ran on the largest models, subagents
included. `long-chain-ownership.md` reports the same shape for the first
source project. Work of that kind cannot be handed to another provider; it
has to be avoided.

## Principles

1. **The source projects are examples.** Reusable files name no project,
   device or domain. A project supplies its verifier tiers, its recordings
   and its budget units.
2. **The design must carry to another project.** The core is not frozen
   until a second project, whose scarce verifier is of a different kind, runs
   on it unchanged.
3. **The primary plan is the pool to protect.** Other plans and metered APIs
   are secondary lanes. The order of savings is: do not wake an agent, send
   less context, use a smaller model, and only then use another lane.
4. **The scarce verifier sets the pace.** The number to raise is what each
   scarce run teaches.
5. **Ramp-up is a method the harness owns.** On a new kind of problem the
   agent finds the scarce verifier, builds cheaper tiers under it, checks
   that they predict it, and sets stop rules before it spends scarce runs.

## Terms

| Term | Meaning |
|---|---|
| Scarce verifier | The acceptance check whose runs are the limiting resource: a device, a long job, a paid service, a person's review. |
| Scarce run (trial) | One run of the scarce verifier. |
| Launch | One command an agent starts. A launch may produce several trials. |
| Target | The thing being verified, such as one checkpoint or one experiment. |
| Tier | One level of verification, from the cheapest up to the scarce verifier. |
| Problem class | A kind of problem that needs its own approach. One more target of a known kind is not a new class. |
| Brief | The one-page ramp-up plan for a problem class. |
| Ledger | The append-only record of launches, trials and re-plans. |
| Gate | The script that allows or refuses a launch. |
| Lane | A way to run model work: the primary plan, another vendor's CLI on its own plan, or a metered API. |
| Meter | The script that attributes tokens to accepted results and scarce runs. |

## Scarce runs

### The gate

A gate script must pass before any scarce run that an agent starts. Runs the
human starts by hand are exempt.

| Rule | What it requires |
|---|---|
| Before a run | A probe run records one line each for the question, the predicted outcome and the one change under test. Baseline, verification and recording runs declare their kind and need no new question each time. |
| After a run | The result plus one graded number, such as the error at the last point reached. Pass or fail alone is too little: at a low pass rate it carries almost no information. |
| Streak stop | After three failures in a row at the same step, the target is refused until a re-plan note names a different approach: split the target, move the question to a cheaper tier, or ask for a hand demonstration. Another parameter change is not a re-plan. |
| One re-plan, then park | The agent may re-plan once on its own. A second streak stop parks the target, and only the human unparks it. |
| Open launches | A target or resource with an unclosed launch is refused until that launch is closed. |

The gate reads its state from the ledger. The ledger lives outside every
worktree, because all worktrees share the resource.

### Who watches a run

A script starts the run, waits for it, and exits with a verdict of a few
lines: each trial's result, failing step and graded number, the target's
state, and the path of the log. The raw output goes to the log. An agent
starts the script as a tracked background task and reads the verdict; it
never polls a run. This is `long-chain-ownership.md` applied to scarce runs:
scripts wait, agents decide.

### Acceptance

Three passes in a row accept a target. That is deliberately cheap and
deliberately provisional: three of three still allows a true failure rate
above one half. The ledger therefore keeps a running pass rate per target
from every later run, and a target that falls under 80% over its last ten
runs is reported as reopened. Evidence accumulates from normal use instead of
being bought up front.

### When a cheaper tier disagrees

When a cheaper tier passes a case that the scarce tier fails twice, that tier
is marked untrusted for the problem class. Until the failing case is
reproduced in the cheaper tier, as a regression case built from the run's
recording, only baseline and recording runs are allowed on the scarce tier
for that class. Scarce runs then repair the cheap tier instead of being spent
on changes the cheap tier cannot judge.

### Parking and the task graph

What happens after a target is parked depends on where it sits among the
other tasks.

- If another ready task can use the resource, the agent runs that.
- If the parked target blocks everything that could use the resource (a
  linear chain, a project with one track), scarce runs on it stop. The agent
  keeps working the target on cheaper tiers and notifies the human at once
  with a short packet: what was tried, the graded numbers, and a specific
  ask (a hand demonstration, a split point, or a decision to skip).

For this to be computed and not guessed, each tracked task records what it
needs and which scarce resource it uses, and a script lists the ready tasks
per resource.

### The ramp-up brief

A new problem class needs a brief before its first non-baseline scarce run.
A script checks that all seven parts are present. The human reviews briefs
now and then; briefs do not wait for review.

1. The acceptance verifier, its cost per run and the scarce resource.
2. The cheaper tiers under it, what each can and cannot test, and one check
   that each predicts the tier above.
3. What state can be read cheaply, and a recorder so that every scarce run
   leaves reusable data.
4. A recorded hand demonstration as ground truth.
5. The graded number a run reports.
6. The shortest restore point to the hard spot.
7. Stop rules and a budget.

## Tokens

### Order of savings

1. Fewer wakes and smaller contexts: scripts own all waiting, a fresh agent
   per stage with a handoff file, a context budget per role.
2. A smaller model for bounded subagents.
3. Secondary plans for bounded stages.
4. A metered API, for specified bulk work only.

Each step is judged by the meter before the next is taken.

### Context budgets

Each role has a context budget written in the rules. As starting values, a
stage agent hands off and retires at 150k tokens of context, and a dispatcher
compacts before any long wait. The cap is soft: the weekly report names every
session over budget. Who watches a run is hard: see above.

### Smaller models

A role may move to a smaller model only if an automatic verifier or a schema
checks its output. Each move is trialled in shadow for a week: the smaller
model runs beside the current one and the verdicts are compared. A role that
is itself a merge gate moves last, after its shadow agreement is measured.
Design, re-plans and diagnosis of scarce-run failures stay on the largest
model.

### The meter

Two headline numbers, from local session transcripts:

- **Tokens per accepted result.** An accepted result is a merged pull request
  or an accepted target. Rejected and abandoned attempts count in the
  numerator.
- **Tokens per scarce run.** Transcripts are joined to the ledger by worktree
  and time, which ties the token question to the scarce-resource question:
  a wasted run also burns the tokens of the agent that started and read it.

Calls are attributed by worktree and branch to a pull request, and by
subagent definition to a stage type. The report also lists volume by model,
by main session against subagents, by context size per call, and the sessions
over budget.

## Lanes

- **Roles.** The primary plan keeps work that needs judgment, design and
  diagnosis. Secondary plans take bounded stages that have an automatic
  verifier and can be handed over as files; `codex-dispatch` is the existing
  example. A metered API is for specified bulk work, once the meter shows a
  stage worth moving.
- **Automation.** Each plan is reached only through its vendor's own CLI, on
  the owner's machine, with at most one unattended run per plan at a time and
  behind quota guards. No gateway or proxy sits on a plan login. Any fan-out
  goes to an API key.

## Any entry point

Proposed. Parts 1 to 4 were built against one agent CLI. Three of them lean
on that CLI's own hooks and files: the hook that refuses a raw scarce run,
the reading of sessions for the board, the report and the meter, and the
push when a session waits. A session started from another CLI (Codex and
Antigravity are the two in use) can follow the written rules and call the
gate, but nothing stops it from skipping the gate, and it does not appear on
the board.

The fix is not a second copy of each part per CLI. Each need is bound to a
layer that every entry point shares, and what must read a CLI's internals
sits behind one small adapter that is allowed to be incomplete.

### Tier 1: holds for any CLI

Nothing here reads a CLI's files.

**Rules.** `AGENTS.md` and `.agents/rules/` are the one source. A CLI that
reads another file gets a pointer file with no rules of its own.

**The gate is enforced at the resource.** A hook can only stop the agents
of the CLI that runs it. The check moves to where the resource is used:

- `scarce-run.sh run` already exports the launch id to the command it
  starts. A new `scarce-run.sh verify --resource R` exits 0 only when that
  id names an open launch on `R` in the ledger, and prints the refusal and
  the fix otherwise. The human's override variable works as it does today.
- A project binds its resource to `verify` in the strongest way it can:

| Binding | How | Holds against | Fits |
|---|---|---|---|
| The gate holds the key | The credential or handle exists only inside a launch: the gate's config names a file or command that yields it, and the gate puts it in the launched command's environment | Any path to the resource | A paid API, a cloud job queue, a render farm |
| The runner asks | The project's own runner calls `verify` before it touches the resource | A full path to the runner | Local hardware |
| A generated shim | The project lists guarded command names; the harness writes shims that call `verify` and are put first on `PATH` | A plain call by name | A tool the project cannot edit |
| The CLI's hook | As today | That CLI's agents only | An early, readable refusal on top of one of the above |

The call in a project's runner is one line and holds no policy: limits,
streaks and briefs stay in the gate. `verify` trusts the environment and
the ledger, so it stops mistakes and skipped rules, not an agent that forges
a launch id; only the first binding does that.

**The report is keyed by lane, not by session.** A lane is a project plus a
worktree or branch. Commits, pull requests, milestone counts and scarce
launches (the ledger records the folder a launch came from) belong to a lane
whoever produced them, so work done from any CLI shows with no adapter.
Sessions are attached to a lane by their working folder when an adapter can
see them; a lane with output and no visible session says so. The ledger's
`session` column becomes `agent`, written as `<cli>:<id>`.
Built: the team report's lane table (`dev/lib/lanes.py`) reads commits,
pull requests and ledger launches per worktree of each project in
`BOARD_PROJECTS`; milestones stay per project, and the `agent` column is not
yet written.

**Unattended runs go through a launcher.** The lanes rule allows one
unattended run per plan. `lane-run.sh --cli NAME --task FILE` is the only
supported way to start one: it takes the plan's single slot, records the
CLI, the lane, the task file, start, end and exit code in a runs log,
watches the output, and calls `notify.sh` on exit or when nothing has been
printed for a set time. If the CLI prints a usage summary, the launcher
keeps it. The board and the report read the runs log, so these runs are
fully visible without reading the CLI's own files. `codex-dispatch` moves
onto it.

### Tier 2: adapters, best effort

One adapter per CLI turns its local records into a common record. The
board, the report and the meter read only that record.

| Field | Meaning |
|---|---|
| `cli`, `id`, `parent` | Which CLI, its session id, the session that started it |
| `cwd`, `branch` | Where it works; this attaches it to a lane |
| `started`, `last_activity` | Times |
| `state` | busy, idle, waiting on the human, or unknown |
| `tokens` | Input, output, cache read and cache write per call or per turn, when the CLI records them |
| `context`, `context_window` | Tokens re-read per call, and the model's limit |
| `goal` | The session's stated goal line, when one can be read |
| `quota` | The plan's usage readings with their reset times |

An adapter is a module `dev/lib/agent_sessions_<cli>.py` with two functions,
`sessions(now, window)` and `quota(now)`. Every field is optional, and an
adapter returns nothing rather than fail. A machine lists its CLIs in the
board's config. Each adapter is tested on made-up records only.

What the two CLIs keep, as found on one machine (undocumented, so each is
checked again when the adapter is written):

| CLI | Sessions | Tokens | Quota | Hooks |
|---|---|---|---|---|
| Codex | One log file per session with the working folder, git state and parent | Counted per turn | Readings in the same records | A hooks feature exists; not yet tried |
| Antigravity | An index of conversations with workspace and time; one database per conversation with steps and their status | Inside binary fields; not readable without the format | Not found | Not found |

So the Codex adapter can fill most of the record, and the Antigravity
adapter starts with activity only.

**A missing field is shown as missing.** The report prints `?` and not
zero. A verdict that needs tokens (idle burn, no output for the spend, over
budget) is not given to a session whose CLI records none; such a session is
judged on what its lane delivered. Totals name the CLIs they cover. Token
counts of different vendors are not added together: each plan has its own
line, and list price is the only common unit.

**Quota.** One line per plan, each from its own adapter, with the same
states and the same alert rule.

**Waiting on the human.** Where a CLI has a hook or a notify setting, the
project registers `notify.sh` in it. Where it has none, the adapter infers
waiting from a session that is idle after its own last message, and the
board's scheduled check pushes it. Unattended runs are covered by the
launcher.

**Context budgets.** The 150k budget was set for one model family. With
several, a budget is stated per CLI, as a number or a share of the window.

### What this part does not include

- A translation of one CLI's transcript into another's, or one shared front
  end for all of them.
- Reading any CLI's credentials. An adapter reads counts, times, folders and
  the goal line, and nothing it reads leaves the machine except what the
  push rule already allows.
- A promise that adapters keep up. The formats are internal and change with
  versions; tier 1 is what must hold.

## The machine's own resources

Proposed. Several sessions share one machine's processor, memory and disk.
A session that takes more than its share makes every other program
unreliable, and a timed run on real hardware most of all. The case that
prompted this part: a load test left twelve busy loops running with no
parent for an hour and a half, because their cleanup command failed. The
session that started them had moved on; another session noticed, traced
them and told the human, who relayed it.

The machine is one more shared scarce resource and gets the same treatment
as the others: the one who starts a load owns it, enforcement does not rest
on that owner behaving, and no session polices another by stopping its
processes.

### Who does what

| Duty | Who | How |
|---|---|---|
| Stay within a share | The session that starts the process | A heavy job is started only through `heavy-run.sh` |
| Detect overuse and orphans | A script, at no token cost | `machine-watch.sh`, shown as a section of the board and run by the scheduler |
| Escalate | The watcher, or a session that finds itself slowed | A push that names the owner, the evidence and the one-line fix. A session never stops another session's process |
| Mitigate | The owner, while it is alive | It stops its own job |
| Unblock when the owner is gone | The watcher for jobs the launcher started; the human for anything else | The launcher's log holds the process group, so the watcher can stop exactly that job |
| Set shares and priority | The human, once | The machine's config: heavy-job slots, a memory floor, a disk budget per project |

### The launcher

`heavy-run.sh run [--name N] [--timeout S] -- COMMAND` is the only
supported way for an agent to start a job that is heavy: a load or stress
test, a long build, a batch over many files, anything meant to use several
cores or to outlive the command that started it.

- It takes one of a fixed number of slots, and waits or is refused when
  none is free.
- It counts the job as the cores it declares (`--cores`, 1 by default),
  against a total for the machine and one for the session, so one session
  cannot take every slot. Declared memory (`--mem`) is checked against what
  is available before the start.
- It starts the command at low priority in its own process group, with a
  time limit when one is given.
- It records the job (id, process group, name, folder, agent, command) in a
  jobs log, and the end with the exit code.
- On exit, on a signal and on the time limit it stops the whole group, so
  nothing outlives the launcher by accident.
- While a scarce run is open in a ledger the machine's config names, a heavy
  job waits or runs at the lowest priority: hardware runs outrank
  background load.

`heavy-run-hook.sh` refuses a few raw commands that are heavy beyond doubt
(`make -j` with no number, a stress tool), so that habit does not go around
the launcher. It reads the command line only: a script that starts its own
workers passes, and those caused the case behind the session budget. That
budget is what catches them, after the fact.

`heavy-run.sh list` shows the open jobs, and `heavy-run.sh reap` stops the
groups of jobs whose launcher is gone.

### The watcher

`machine-watch.sh` reads the process table, the disk and the jobs log. It
holds no state of its own beyond a small cache.

- **By owner.** Each process is attributed to an agent session by walking
  up its parents to a session the adapters know, and failing that by the
  session id in its environment ("The session budget"). The board shows
  processor and memory per session.
- **Orphans.** A process whose parent is gone, that an agent's shell
  started (by its command line or by the jobs log), and that has used real
  processor time for longer than a set time.
- **Machine.** Load against the number of cores, free memory against the
  floor, free disk, and each project's disk use against its budget.

`machine-watch.sh --alert` is for the scheduler. It pushes once per
finding, names the owner when one is known, and includes the command that
fixes it. For an orphan that the launcher started it runs
`heavy-run.sh reap` itself and says so; for any other it only pushes.

### The session budget

Slots limit the jobs that go through the launcher. They say nothing about
the rest: on 2026-12-23 two agents started worker pools without it and the
load average reached 69 on 12 cores, while the watcher put most of that
under "(no session)" because the workers were detached. So each session has
a processor and a memory budget, and `machine-watch.sh --enforce` holds it to
them on a schedule.

- **Attribution.** A detached process keeps its environment, which names the
  session (`CLAUDE_CODE_SESSION_ID`). An environment also holds secrets, so
  one function reads it and only the id leaves that function. It is read
  only for processes no session is a parent of.
- **Processor.** After two checks over budget, the busiest processes go to
  the lowest priority until what is left fits. Work already at that priority
  is not counted, since it yields to everything else.
- **Memory.** After two checks over budget, the human gets a push and the
  session a notice. Lowering a priority frees no memory, and stopping a
  process stays with its owner.

This is a soft guard, because macOS offers no hard one. It has no
counterpart to Linux's cgroups for a group of processes. Checked on macOS 27
without root: `taskpolicy -m 200` let a program allocate 600 MB, and
`setrlimit` refused a limit on memory. `taskpolicy -b` moves a process to the
background band, which is stronger than the lowest priority and, unlike it,
can be undone by the user (`-B`); it is not used, since a wrongly chosen
process would suffer more. On Linux, cgroups would be the better tool.

What it misses:

- macOS hides the environment of its own programs (`sh`, `zsh`, `sleep`), so
  a detached shell loop stays under "(no session)". The orphan check covers
  that case.
- A service a session starts for everyone, a `tmux` server for example,
  hands its session id to all that runs in it.
- `ps` reports processor use averaged over about a minute on macOS, but over
  the life of the process on Linux, where a long-lived process that turns
  busy is noticed late.
- Many short processes: each may end before the second check.
- Resident memory counts shared pages once per process and leaves out
  compressed ones.

### What this part does not include

- Hard limits by the operating system (containers, cgroups, per-user
  quotas). The launcher lowers priority and bounds count and time; it does
  not cap memory.
- Stopping a process that the launcher did not start. Attribution can be
  wrong, and a wrong guess stops someone's work.
- Scheduling between sessions. Slots bound the number of heavy jobs; which
  session gets the next one is first come, first served.

## The human's view and team communication

Several sessions and their subagents work at once, and from outside the human
cannot tell what each is for, whether it is getting there, or what waits on
them. Three scripts answer that without spending agent tokens, because they
read only local files, `git` and the forge:

- **The board** (`status-board.sh`): one terminal screen. What needs the
  human, what is running, each project's branch and handoff age, open pull
  requests, scarce targets.
- **The team report** (`team-report.sh`): for each live session, its goal,
  its state, evidence of progress (pull requests, commits, accepted runs),
  its cost (calls, tokens, context) and a verdict by rule: on track, waiting
  on the human, spinning, stale, idle but still waking, over budget. Sent
  twice a day and printed on demand.
- **The push** (`notify.sh`): a webhook to the human's phone for the few
  events that need them now, with dedupe so that a loop cannot spam.

The agent CLI's own session files are the source. They are not a documented
interface, so every field is optional: a missing one costs a column, not the
report. The sessions being reported on need no change and spend nothing.

`team-communication.md` treats the sessions as a remote team. It gives each
kind of information one channel, and says what every session owes so that
the report can be read mechanically: a goal line, a last message that stands
alone and ends with what the human must do, a claim before using anything
shared, and no recurring wake without a stated cost and an end.

The first run of a prototype report showed why. A session whose work had
been paused for days still had a scheduled check firing every few minutes.
Each firing re-read the full context and answered "nothing new", at about
half the daily token volume of the busiest working session.

## A model in a running loop

Deliverables run without a model. The agent writes and repairs the code; the
code does the repeats. During development, looks at expensive artifacts
(frames, long logs, renders) go through one helper with a size cap and a
count per run. Whether a domain uses a learned local detector is a decision
for that domain's brief.

## Core and project

Following the three-layer model in `CLAUDE.md`:

| Layer | Holds |
|---|---|
| Reusable (this repo) | The gate and ledger script with `verify`, the shim generator, the launcher for unattended runs, the session adapters, the heavy-job launcher and the machine watcher, the hook that refuses a raw scarce-run command, the meter, the board, the team report and the push script, the brief template and its check, the ready-task script, and the rules that describe them. |
| Project | A small config (the ledger path, thresholds, the patterns of the raw command), a result reader that turns the project's own run records into trial lines, its briefs, the registration of the hook, and its binding of each scarce resource to `verify`. |
| Machine | The list of projects the board covers, the agent CLIs in use, the heavy-job slots and budgets, and the push webhook. Both live in the user's config folder, outside every repo. |

The hook follows a pattern that has already worked for one guard: a wrapper
is the only supported way to start the action, and the raw command is
refused. An explicit environment override exists for the human.

## What this design does not include

- A router, a planner service or a capability registry. A checked-in rule
  and a script cover the same decisions at this scale.
- A gateway in front of the model CLIs, or any pooling of plan logins.
- A learned routing policy. There is no outcome data to learn from yet; the
  meter is what would produce it.
- A model called from a shipped program at run time.

## Build order

1. The run ledger, the gate, the hook and script-watched runs, wired into the
   first consuming project.
2. In parallel, the meter.
3. In parallel, the board and the push; then the team report, which reuses
   the board's reading of sessions.
4. The brief template and its check.
5. The `needs` field in the tracker and the ready-task script.
6. Context budgets per role and the first smaller-model shadow trials.
7. A brief in the second project as the generality test; then the core is
   frozen.
8. Secondary lanes, judged by the meter.

For "Any entry point", in this order:

9. `verify`, the shim generator, and the binding in the first consuming
   project.
10. The report keyed by lane.
11. The Codex adapter and its quota line.
12. The launcher for unattended runs, with `codex-dispatch` moved onto it.
13. The Antigravity adapter, activity only, after a look at its format.

For "The machine's own resources":

14. `heavy-run.sh` and the rule that heavy jobs go through it.
15. `machine-watch.sh`, its section on the board and its alert.
16. The session budget in `machine-watch.sh`.
17. Slots that count cores and declared memory, and a hook that refuses a
    raw heavy command.

## Open

- Every threshold is a starting value: three failures, 80% over ten runs,
  150k of context, one week of shadow.
- The streak rule does not catch a target that fails two runs in three with
  a pass in between. A rate rule for targets not yet accepted may be needed.
- A launch that produces many trials can exceed the streak limit before the
  gate sees it. The project's own command needs a cap per launch, or the
  watching script needs a safe way to stop it.
- Whether a re-plan really names a different approach cannot be checked by a
  script. The note is recorded so that a reviewer can.
- How a plan's usage windows weight cached reads and model tiers is not
  documented, so the meter reports token volume and not cost.
- The team report's verdicts are rules over counts. They show effort and
  output, not whether the work is good. If the rules prove too thin, a small
  model may write a short reading from the report's facts, never from the
  transcripts.
- The share numbers (slots, memory floor, how long an orphan may run) are
  guesses until the watcher has run for a while.
- What counts as heavy is a judgment the rule can only describe. The hook
  covers a short list of commands; whether a backgrounded loop belongs on it
  is open.
- `verify` cannot tell a forged launch id from a real one. Whether any
  project needs the key-holding binding for that reason is not known yet.
- The ledger is local to one machine. A resource used from two machines
  would need a shared ledger; not designed.
- Whether Antigravity's token counts can be read at all, and whether Codex's
  hooks can refuse a command before it runs, are both unchecked.
- A scarce resource that is the human's own attention has no command to
  guard. Parking and the push cover it; this part does not.
- A session's goal is known exactly only when the session states one. Until
  sessions follow `team-communication.md`, the report falls back to the
  session's title and its latest recap.
