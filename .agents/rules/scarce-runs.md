---
trigger: model_decision
description: Read before starting, planning or diagnosing any run on a scarce device (console, bench, paid or serial hardware), and when the gate refuses a run.
harness: reusable
---

# Scarce runs — a gate decides, a script watches, the agent reads a verdict

Some acceptance checks run only on a resource there is one of: a serial,
real-time device, a test bench, a licensed seat. Its runs limit the whole
project, so each one has to answer a question. This file says how such a run
is started, when it is refused, and what to do then.

Written rules were not enough. In the source project they said "one
hypothesis per run" and "stop after about ten runs", and one target still ran
55 times, with about 50 failures at the same step. So the limits live in a
script, `dev/lib/scarce-run.sh`, and a hook refuses the raw command outside it.

| word | meaning |
|---|---|
| scarce verifier | the acceptance check whose runs are the limiting resource |
| trial | one run of it: `pass`, `fail` at a step, or `aborted` |
| launch | one command an agent starts; it may produce several trials |
| target | the thing being verified, for example one checkpoint |
| resource | the device a launch occupies |
| ledger | the append-only record of every launch, trial, re-plan and parking |
| gate | the check that allows or refuses a launch, from the ledger alone |

## Starting a run

```sh
sh dev/lib/scarce-run.sh run --target <target> --kind probe \
  --question "<what this run answers>" --prediction "<the result you expect>" \
  --change "<the one thing changed since the last run>" -- <command>
```

`--kind` says why the run exists: `probe` tests one hypothesis, `baseline`
measures the current state before a change, `verification` counts toward
acceptance, `recording` captures a run for the cheaper tiers.

- **One launch, one question.** If you cannot write the prediction, the run is
  not ready. Think, or ask a cheaper tier first.
- **Keep launches small while a target fails.** A launch of N trials can record
  N failures before the gate sees one.
- **Give failures a number.** A probe or baseline carries a graded number
  (`--measure`, or `amend` afterwards) that says how far the run got: steps
  completed, distance to the goal, size of the error. A bare "fail" does not
  say whether the change helped.

## The gate

A refusal exits 3 and prints the rule and the fix. Do what it says.

| | a launch is refused when | cleared by |
|---|---|---|
| G1 | a probe has no question, prediction or change | stating them |
| G2 | **streak stop**: the target's last `SCARCE_STREAK_LIMIT` (3) trials failed at the same step, over all kinds, aborted trials skipped | a re-plan |
| G3 | **parked**: the target is stopped again and has used its re-plans (`SCARCE_REPLAN_LIMIT`, 1) | the human |
| G4 | the target's latest probe or baseline launch has a trial with no graded number | `amend` |
| G5 | a launch on the same target or the same resource is not closed | waiting, or `close` when it is dead |
| G6 | only with `SCARCE_BRIEF_DIR` set: a probe or verification on a target that no checked ramp-up brief covers; baseline and recording runs are allowed | a checked brief (`ramp-up-brief.md`) |
| G7 | **untrusted tier**: a cheaper tier's result on the target stands at `pass` and the scarce verifier then failed the target `SCARCE_TIER_FAILS` (2) times in a row; a probe or verification is refused, baseline and recording runs are allowed | the tier reproducing the failure (`tier --result fail`), or the human |

A pass resets the streak, not the re-plan count. That count resets only on
acceptance (`SCARCE_ACCEPT_PASSES`, 3 passes in a row) or when the human
unparks, so a flaky target cannot loop through stop, re-plan and a lucky pass.
`status` also reports an accepted target as reopened when its pass rate over
the last `SCARCE_RATE_WINDOW` trials is under `SCARCE_RATE_FLOOR` percent.
That is a report, never a refusal.

Every threshold is a starting value. Tune it in `dev/scarce-run.conf` from
what the ledger shows, not in the middle of a streak.

## When a cheaper tier disagrees

Record what a cheaper tier (a simulator, a replay, a unit test) says about a case:

```sh
sh dev/lib/scarce-run.sh tier --target <target> --tier <name> --result pass|fail --case "<the case>"
```

`tier` is never refused. When a tier stands at `pass` and the scarce verifier
then fails the target twice in a row (aborted trials are skipped, a scarce
pass resets the count), G7 marks the tier **untrusted** for that target and
for every target the same checked brief covers: it cannot judge the next
change. In the source project a simulator passed a case nine times in ten
while the device passed it once in ten, and changes were tuned against both.

- **Spend the scarce runs on the tier.** Baseline and recording runs stay
  allowed: build a regression case from a recording until the tier fails as
  the scarce verifier does, then record `--result fail`. That clears it.
- **One more pass of the tier does not clear it,** nor does `unpark`. Only the
  human trusts a tier by hand: `SCARCE_RUN_HUMAN=1 sh dev/lib/scarce-run.sh
  tier --target T --tier NAME --trust --note "..."`.

## Stopped: write a re-plan

`scarce-run.sh replan --target T --approach <approach> --note "..."` clears
the stop. The note names a **different approach**:

- `split`: cut the target at a state that can be checked, and verify the parts.
- `cheaper-tier`: move the question to a cheaper tier (a simulator, a replay
  of recorded runs, a unit test) and come back with its answer.
- `hand-demo`: ask the human for a hand demonstration and work from its record.
- `other`: say what.

**Another parameter change is not a re-plan.** A new timing, threshold or
retry count is the same approach with a different number. If the note could
be the `--change` of one more probe, it is not a re-plan.

## Parked: take another task

- **Do not bypass.** No raw command, no new name for the same target, no other
  ledger or config, no `SCARCE_RUN_HUMAN=1`. Only the human unparks.
- **Pick another ready task that can use the resource.** A task is ready when
  everything it needs is done. Tasks that need the parked target wait with it.
  The device should not idle because one target is parked.
- **If nothing else can use the resource,** keep working the target on the
  cheaper tiers, and notify the human with a short packet: what was tried
  (the approaches, not a list of runs), the graded numbers, and the ask (a hand
  demonstration, a decision to split or drop the target, an unpark).

## Scripts watch runs, agents read verdicts

`run` waits on the command and keeps its output in a log file. Start it as a
background task and do not poll it. When it exits, read the verdict: the
trials, each target's state, the command to run next. Open the log only to
explain a failing step, and read only that part. A model that watches a run
pays its whole context on every look (`long-chain-ownership.md`). `run` exits
0 when every trial passed and 10 when one failed, so it is also a chain step.

A run the human starts by hand is exempt: the hook does not see it and the
gate is not asked. `SCARCE_RUN_HUMAN=1` in front of a command is the human's
override. An agent types it only when the human asked for that run.

To set it up, copy `dev/scarce-run.conf.example` to `dev/scarce-run.conf`, list
the raw commands in `SCARCE_RAW_PATTERNS`, and register `dev/lib/scarce-run-hook.sh`
as a PreToolUse hook on the Bash tool (its header has the snippet; for
Antigravity, the same script with `--cli agy` in `.agents/hooks.json`). Then bind
the resource itself to the gate (next section). A project
script that cannot wrap its command in `run` calls `open`, `trial` and `close`,
and exports the id that `open` prints as `SCARCE_RUN_ID` to the commands it starts.
To turn G6 on, set `SCARCE_BRIEF_DIR` to the briefs folder (`dev/briefs`), and list in `SCARCE_BRIEF_EXEMPT` the kinds of target that need no brief.

## Any agent CLI: the check is at the resource

The hook stops only the agents of the CLI that runs it. A session started from
another agent CLI reads these rules but nothing stops it from skipping the
gate. So the resource checks too: `run` gives the command it starts
`SCARCE_RUN_ID`, and `scarce-run.sh verify --resource R` exits 0 only when that
id names an open launch on `R` (or with `SCARCE_RUN_HUMAN=1`). Otherwise it
prints the refusal and the fix, and exits 3. Bind the resource to it in the
strongest way that fits, and keep the hook on top for an early refusal:

| binding | how | holds against |
|---|---|---|
| the gate holds the key | `SCARCE_KEYS`: the credential or handle the resource needs comes from a command only `run` calls, into the launched command's environment only | any path to the resource |
| the runner asks | the project's own runner starts with `sh dev/lib/scarce-run.sh verify --resource R` and stops when it fails | a call of the runner |
| a shim | list the commands in `SCARCE_GUARD_COMMANDS`, run `sh dev/lib/scarce-run.sh shims --dir <dir>`, and put `<dir>` first on `PATH` for every session | a call by name |

The call in a runner is one line and holds no policy: limits, streaks and
briefs stay in the gate. `verify` trusts the environment, so it stops mistakes
and skipped rules, not an agent that forges a launch id; only the key does that.
A key never goes into the ledger, the log or the verdict. Do not print it.

A launch's command runs in a process group of its own. The time limit or a
signal stops the whole group, so nothing the command started outlives it.

## What a reviewer can check

- **S1.** No agent definition, brief, skill or script starts the raw command outside `scarce-run.sh`.
- **S2.** Every probe in the ledger has a question, a prediction, a change and a graded number.
- **S3.** Each re-plan note names a different approach, not a parameter value.
- **S4.** No `unpark`, no `tier --trust` and no `SCARCE_RUN_HUMAN=1` came from an agent without the human's request.
- **S5.** The ledger is outside every worktree, and nothing rewrites or deletes its lines.
- **S6.** No agent polls a running launch or reads a whole log.
- **S7.** The resource is bound to `verify` (a key, the runner's call or a shim), not only to one CLI's hook, and no agent sets `SCARCE_RUN_ID` by hand.
