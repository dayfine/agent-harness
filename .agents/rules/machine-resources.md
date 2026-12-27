---
trigger: always_on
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

    sh dev/lib/heavy-run.sh run --name WHAT --cores N [--mem GB] [--timeout SECONDS] -- COMMAND

and never with a bare `&`, `nohup` or a background loop in the shell. The
launcher takes one of a fixed number of slots and N cores of the machine's
and the session's total (1 when you do not say), runs the command at low
priority in its own process group, records it, and stops the whole group
when the command ends, on a signal and at the time limit. A refusal (exit
3) means there is no room: wait or ask for less, do not go around it.

Declare what the job really uses. The launcher passes N on through the
variables thread pools read; a command with a worker count of its own (`-j`,
a pool size) needs the same N there. A hook, where the machine registers it,
refuses a few raw heavy commands (`HEAVY_RAW_PATTERNS`). It does not see a
script that starts workers itself, so a command it lets through is not
thereby light.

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

## A session has a budget

Each session has a share of the processor and of memory
(`MACHINE_SESSION_CPU`, by default a third of the cores, and
`MACHINE_SESSION_MEM_GB`, by default a quarter of memory). The watcher adds
up everything a session started, detached processes included, and marks a
session that is over. When it is scheduled with `--enforce`:

- Over the processor budget on two checks in a row: the session's busiest
  processes go to the lowest priority until the rest fits. Only root can
  undo that, so a job that must run at full speed has to be started again.
  Do not trust a timing taken from a process that was lowered.
- Over the memory budget on two checks: the human gets a push. Nothing is
  stopped.

The session is told by a notice. When one names you, reduce what you run; do
not detach a job or clear its environment to escape the count. The guard is
soft: it caps nothing, and it never touches the agent itself, programs that
drive real hardware (`MACHINE_EXEMPT_PATTERNS`), or a process it cannot
attribute.

## The watcher

`sh dev/lib/machine-watch.sh` shows processor and memory per agent session,
who is over budget, orphans, open heavy jobs and what is over a limit. A scheduler runs it with
`--alert`: an orphan the launcher started is stopped and reported; any other
finding is pushed to the human with the command that fixes it.

## Disk

Keep scratch output in the session's scratch folder and remove what a task
no longer needs. Project budgets, where a project sets them, are in its own
rules; the machine's budgets per folder are `MACHINE_DISK_BUDGETS` in the
machine's config file.

## Worktrees

A finished worktree costs disk until someone removes it, and a rule alone
did not get them removed. So three things do it:

- **The owner removes it at merge.** The session that opened the pull
  request removes its worktree (`git worktree remove PATH`) as soon as the
  pull request is merged, after keeping any leftovers on a branch. A session
  reuses a worktree it has (a new branch from `origin/main`) instead of
  adding one per pull request.
- **A nightly cleanup catches the rest.** A scheduler runs
  `sh dev/lib/worktree-gc.sh --apply` over the machine's worktree folders
  (`WORKTREE_GC_ROOTS`). It removes a worktree whose pull request is merged
  (none open on the branch) after 2 idle hours, dirty or not, keeping
  uncommitted files and later commits on a local branch `archive/wt-<folder>`
  first; a clean worktree whose HEAD is on a remote branch after 24 idle
  hours; and a scratch worktree, one with uncommitted files or unpushed
  commits and no pull request ever opened from its branch (or only closed
  ones), after 3 days with no change, keeping what it holds on
  `archive/wt-<folder>` first. Work you still want from a scratch worktree
  goes on a pushed branch, a pull request or the keep file before then. It
  never touches a worktree in the keep file
  (`WORKTREE_GC_KEEP`), a locked one, one a running process names, or a
  primary checkout. Archive branches are deleted after 30 days: recover from
  one before then. Without `--apply` it only says what it would do.
- **A hook refuses a new worktree over budget.** `worktree-add-hook.sh`, a
  PreToolUse hook on the Bash tool registered in the machine's settings,
  refuses `git worktree add` while a folder of `MACHINE_DISK_BUDGETS` that
  holds code (a git checkout, or a folder of them) is over its budget. The
  refusal lists that folder's worktrees whose pull request is merged. A
  budget on a folder of run records, caches or scratch never refuses one:
  the watcher reports it. Remove your own first, or reuse one; do not go around
  the hook. Only the human adds one anyway (`WORKTREE_GC_HUMAN=1`).

To keep a worktree past its merge, put its path in the keep file or
`git worktree lock` it, and say why.
