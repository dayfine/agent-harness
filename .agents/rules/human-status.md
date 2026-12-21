---
trigger: always_on
harness: reusable
---

# Human status — a board to look at, a push when the human is needed

The human runs several sessions, background agents and long jobs, and cannot
tell from any one of them what is waiting. Two scripts answer that. Neither
spends agent tokens.

- **Pull: `dev/lib/status-board.sh`.** One screen: what needs the human, what
  is running, where each PR stands, and how fast the plan's usage windows are
  being used. It reads files, `git` and `gh`.
- **Push: `dev/lib/notify.sh`.** One message to the phone or the desktop,
  kept in an attention file that the board lists until it is resolved.

`dev/lib/team-report.sh` is the stand-up over the last day: each session's
goal, evidence, cost and a verdict; `--send` pushes its digest as `info`
(on Discord a summary and a card per session).

A session is shown under a name the human can recognize, on the board and in
the report: the label that `session-names.tsv` (in `~/.config/agent-harness/`,
lines `SESSION-ID-PREFIX<TAB>LABEL`) gives its id, else the latest `Name: ...`
line the human typed in the session, else its title. `team-report.sh names`
lists the live sessions with their ids, to fill the file from.

Setup of the webhook, the phone and the hook: `docs/notify-setup.md`.

## What earns a push

`--kind needs-you`, only when the session is blocked: nothing it was asked to
do can go on without the human.

- a step only they can do stops all of it: a permission prompt, a login, a
  device to plug in;
- a scarce-run target is parked and no other ready task can use the resource.

A question is not a block (next section). A PR ready for review, a parked
target with other work ready, and a session idle at its prompt are not pushes:
the board and the summary show them.

`--kind done`, when a long job they are waiting for has finished.
`--kind info`, for a digest they asked for: the morning report, and the away
summary (`team-report.sh --send --if-away N` from an hourly scheduler: one
digest per N hours in which they wrote to no session). Never push routine progress: a
passing step, a retry, a commit, "still running". The board shows those when
the human looks.

## A question is not a block

A session that has a question decides and goes on.

- Make the best call the request, the code and the rules allow, and write it
  where review will see it: the PR description, or the handoff note, under
  "Decided without you" with the alternative it passed over.
- A question with no safe default (it would delete, publish, spend, or cannot
  be undone) is written under "Open questions" in the same place, with a
  recommendation, and the session moves to work that does not depend on it.
- Only when every task left depends on such a question is the session
  blocked. Then it sends one `needs-you`: what is blocked, the question, the
  recommendation, and what it will do on a yes.

The human answers the lists when they review, not one prompt at a time.

## Changes reach running sessions as notices

A session reads the rules when it starts. When a merged change alters what
running sessions must do (a gate now covers a command, a wrapper replaces a
raw call), the session or script that landed it posts one notice:
`dev/lib/session-notices.sh post [--project NAME|all] TEXT`. Its hook hands
each running session of that project the notices it has not seen, at its next
tool call, at no cost until there is one.

- A notice states the fact and names the rule file: "Queue runs on a console
  go through the gate since #N; see `.agents/rules/scarce-runs.md`."
- It never asks for an action outside the receiving session's own task, and
  is no substitute for the rule: the change to `AGENTS.md` or `.agents/rules/`
  lands first. A notice lasts seven days.
- The hook speaks Claude Code's dialect, and Antigravity's
  (`hook --cli agy`, from its documentation, not yet verified). An agent of a
  CLI with no hook mode here (Codex today) relies on three things that work
  for every CLI: the rule file it reads at its start; the
  refusal text of the tool it calls, which must name the way in; and
  `session-notices.sh show --as KEY`, which a launcher runs before it starts
  an agent and puts in front of the prompt, and which any agent runs at the
  start of a task and after a refusal it does not understand.
- Do not use a message between sessions for this: it can be held or lost, and
  it reaches one session.

## Message shape

- One line, under 200 characters.
- Lead with what the human would act on: "Approve the keychain prompt on the
  build machine", not "The build step has hit a blocking condition".
- Name the project with `--project`, not in the text.
- Give each cause a `--key` (`ci-main`, `park:<target>`). A loop that asks
  twice then pushes once.

## Resolve what clears

An item stays open until `notify.sh resolve --key KEY`. The script that sent a
need resolves it when the need is met. The human stops reading a stale list.

## Scripts notify, agents do not

A script that waits (a chain runner, a CI wait, a scarce run) sends the push
when it stops on something only the human can clear. An agent never spends a
turn only to notify, and never wakes to see whether the human has answered.
It stops; the next session reads the handoff. A session stopped on a
permission prompt or a dialog is covered by the hook mode of `notify.sh`; one
that is merely idle at its prompt is not pushed.

## Privacy

A message leaves the machine. Put no secret, token, local path, account detail
or pasted log in it: name the thing and where to look. The webhook URL is the
password of the channel. It lives outside every repo, in
`~/.config/agent-harness/discord-webhook`, and never in a prompt, a commit, a
test or a transcript.
