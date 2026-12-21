---
harness: reusable
---

# Machine resources — processor, memory and disk are shared

Every session on a machine shares its processor, memory and disk. A session
that takes more than its share makes every other program unreliable, and a
timed run on real hardware most of all. Design:
`docs/design/scarce-runs-and-meter.md`, "The machine's own resources".

## Heavy jobs go through the launcher

A heavy job is anything meant to use several cores or to outlive the command
that started it: a load or stress test, a long build, a batch over many
files, a loop left in the background. Start it with

    sh dev/lib/heavy-run.sh run --name WHAT [--timeout SECONDS] -- COMMAND

and never with a bare `&`, `nohup` or a background loop in the shell. The
launcher takes one of a fixed number of slots, runs the command at low
priority in its own process group, records it, and stops the whole group
when the command ends, on a signal and at the time limit. A refusal (exit
3) means every slot is taken: wait, do not go around it.

Give a time limit whenever the job has a natural end. After the job, check
that nothing is left: `sh dev/lib/heavy-run.sh list`.

## Who does what

- **You own what you start.** Stop your own jobs when they are no longer
  needed, and before you end.
- **You do not stop another session's process.** Not when it slows you, not
  when it looks stuck. Report it: `notify.sh send --kind needs-you` with the
  process, how long it has run, what it costs you and where it seems to come
  from (folder, command line). The owner or the human stops it.
- **A job whose launcher is gone** is stopped with
  `sh dev/lib/heavy-run.sh reap`; that is safe for any session to run,
  because it only touches groups the launcher recorded.
- **Slowed by the machine?** Say so in your result instead of retrying: a
  timing failure under load is not evidence about the thing under test.

## The watcher

`sh dev/lib/machine-watch.sh` shows processor and memory per agent session,
orphans, open heavy jobs and what is over a limit. A scheduler runs it with
`--alert`: an orphan the launcher started is stopped and reported; any other
finding is pushed to the human with the command that fixes it.

## Disk

Keep scratch output in the session's scratch folder and remove what a task
no longer needs. Remove a worktree when its branch is merged and clean.
Project budgets, where a project sets them, are in its own rules.
