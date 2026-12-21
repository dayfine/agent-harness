---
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

`--kind needs-you`, when work cannot go on without the human:

- a step is blocked on them: a permission, a login, a decision only they make;
- a scarce-run target is parked;
- a PR is ready for their review.

`--kind done`, when a long job they are waiting for has finished.
`--kind info`, for a digest they asked for. Never push routine progress: a
passing step, a retry, a commit, "still running". The board shows those when
the human looks.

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
It stops; the next session reads the handoff. Sessions that wait at a prompt
are covered by the hook mode of `notify.sh`.

## Privacy

A message leaves the machine. Put no secret, token, local path, account detail
or pasted log in it: name the thing and where to look. The webhook URL is the
password of the channel. It lives outside every repo, in
`~/.config/agent-harness/discord-webhook`, and never in a prompt, a commit, a
test or a transcript.
