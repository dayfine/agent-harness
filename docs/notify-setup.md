# Notify setup: a Discord channel that reaches your phone

`dev/lib/notify.sh` pushes a short message when a script or a waiting session
needs you. This page sets up its Discord sink in about five minutes. The
desktop sink (macOS notifications, `notify-send` on Linux) needs no setup.
When to send and what to write: `.agents/rules/human-status.md`.

Commands below are run from the repo root.

## Steps

1. **Create the webhook in Discord.** Open the server, then Server Settings >
   Integrations > Webhooks > New Webhook (the first one on a server is offered
   as Create Webhook). Pick the channel it posts to, then press Copy Webhook
   URL. Use a private server, or a private channel only you can see: messages
   name your projects. Start with one channel for everything. A channel per
   project can come later, with one webhook file each and
   `NOTIFY_DISCORD_WEBHOOK_FILE` pointing at the right one.

2. **Save the URL outside every repo.** Go straight from the clipboard to the
   file, so the URL never passes through a chat, an agent prompt or your shell
   history. macOS:

   ```sh
   mkdir -p ~/.config/agent-harness && (umask 077; pbpaste > ~/.config/agent-harness/discord-webhook)
   ```

   Linux, after the same `mkdir -p`: replace `pbpaste` with `wl-paste`
   (Wayland) or `xclip -o -selection clipboard` (X11). With no clipboard tool,
   in bash or zsh, paste at a prompt that does not echo:

   ```sh
   (umask 077; read -rs url && printf '%s\n' "$url" > ~/.config/agent-harness/discord-webhook)
   ```

   Then `chmod 600 ~/.config/agent-harness/discord-webhook` (a file that was
   already there keeps its old mode) and copy something else, so the URL
   leaves the clipboard. A missing final newline, a Windows line ending and
   blanks around the URL are all fine.

   The other way is the environment variable `NOTIFY_DISCORD_WEBHOOK_URL`.
   When both are set, the variable wins and the file is not read. Prefer the
   file: a variable is copied into every process you start and is one `env`
   away from a log.

3. **Check it.**

   ```sh
   sh dev/lib/notify.sh test
   ```

   A pass prints `discord: ok` (Discord answered HTTP 204), and the channel
   shows `[info] notify.sh test: this sink works`. The second line is
   `desktop: ok`, or `desktop: not available` on a machine with no
   notification command. The command never prints the URL.

4. **Get it on your phone.** Install the Discord app and sign in. Open the
   channel's notification settings and choose All Messages.

   To be pinged only when you are needed, leave the channel on mentions only
   and set `NOTIFY_DISCORD_MENTION='<@USER_ID>'` where `notify.sh` runs (your
   shell profile, for example). The mention is put in front of `needs-you`
   messages only, and only that user can be pinged by a message. To find your
   user ID: User Settings > Advanced > Developer Mode on, then right-click
   your name and choose Copy User ID.

5. **Optional: let Claude Code sessions notify.** A session that waits for a
   permission or an answer in a dialog fires a `Notification` hook (an idle
   prompt fires one too, but pushing those is noise: leave `idle_prompt` and
   `agent_needs_input` out of the matcher).
   `notify.sh hook` turns it into a `needs-you` message and, on the session's
   next activity, resolves it. Add to the `hooks` object of
   `.claude/settings.json` in a project, or of `~/.claude/settings.json` for
   every project (there, write the script's full path in place of
   `$CLAUDE_PROJECT_DIR/dev/lib`):

   ```json
   "Notification": [{ "matcher": "permission_prompt|elicitation_dialog",
     "hooks": [{ "type": "command", "async": true,
                 "command": "sh \"$CLAUDE_PROJECT_DIR/dev/lib/notify.sh\" hook" }] }],
   "UserPromptSubmit": [{ "hooks": [{ "type": "command", "async": true,
                 "command": "sh \"$CLAUDE_PROJECT_DIR/dev/lib/notify.sh\" hook" }] }],
   "Stop": [{ "hooks": [{ "type": "command", "async": true,
                 "command": "sh \"$CLAUDE_PROJECT_DIR/dev/lib/notify.sh\" hook" }] }]
   ```

   The first entry sends. The other two only clear the session's open item
   when you answer or the turn ends; without them a session notifies once and
   then stays quiet. To remove it, delete the three entries; `/hooks` in a
   session lists what is registered.

6. **Optional: a daily digest.** `status-board.sh --digest` prints what needs
   you plus one count line per section, in at most 1,500 characters. Have your
   scheduler (cron, launchd, a systemd timer) run this once a day, with the
   full paths of the two scripts:

   ```sh
   sh dev/lib/status-board.sh --digest | sh dev/lib/notify.sh send --kind info --project board --key board-digest -
   ```

   The scheduler runs it as you, so it needs the webhook file and, for the PR
   counts, `gh` on its `PATH` and logged in.

   For the plan's usage windows, have it also run `sh dev/lib/status-board.sh --quota-alert`
   every 10 minutes: one `needs-you` push when a window is critical, or runaway (its last
   `BOARD_QUOTA_RUNAWAY_HOURS`, default 3, ran at `BOARD_QUOTA_RUNAWAY_X`, default 4, times
   the even pace and it will run out before its reset; at most one a day), and nothing otherwise (it needs the quota log,
   `BOARD_QUOTA_LOG`). A window that is merely fast (set to run out a little early) is not
   pushed unless you set `BOARD_QUOTA_ALERT_FAST=1`.

7. **Optional: a team report twice a day.** `team-report.sh` gives each live
   session a block: its goal, what it has to show for the last 24 hours, what
   it cost, and a verdict (waiting on you, stale, idle-burn, no output,
   spinning, on track, no evidence, idle, quiet; on track needs a commit, a PR
   or a milestone in the window). `--send` posts its digest as one `info` message
   whose key names the half-day: on Discord a summary and a card per session
   (embeds, as Discord renders no table in a message), elsewhere one line.
   To give a session a name you will recognize there, type `Name: ...` in it,
   or list it in `~/.config/agent-harness/session-names.tsv`
   (`team-report.sh names` prints the ids). A cron line for 08:00 and 20:00,
   with the script's full path:

   ```sh
   0 8,20 * * * sh /full/path/to/dev/lib/team-report.sh --format digest --send
   ```

   It reads the board's config, and the same note about `gh` applies. Run it
   with no option for the full report on the terminal.

## What gets sent

- Three kinds, shown as a prefix with the project: `[needs you] alpha: ...`,
  `[done] alpha: ...`, `[info] alpha: ...`. Only `needs-you` opens an item on
  the board (`dev/lib/status-board.sh`), where it stays until
  `notify.sh resolve --key KEY`.
- One line, under 200 characters, leading with what you would act on. The
  team report is the one longer message: `send --discord-json FILE` posts a
  message with embeds to Discord, checked against Discord's limits first.
  Discord content is cut at 1,900 characters.
- A key that already has an open item is not pushed again, and no key is
  pushed twice within 30 minutes (`--quiet-min`). Those messages are recorded
  as `suppressed` in the attention file, which never leaves the machine.
- Never in a message: a secret or token, a local path, an account detail, a
  pasted log. The webhook URL itself is never printed, logged or recorded.

## If the URL leaks

Anyone who holds the URL can post to that channel; they cannot read it. If it
has been in a chat, a transcript, a commit, a screenshot or a shell history:
delete the webhook in Discord (Server Settings > Integrations > Webhooks, the
webhook, Delete Webhook), create a new one, and overwrite the file as in
step 2. The old URL stops working at once.

## Troubleshooting

- `notify: no sink configured; recorded only`: no webhook was found and no
  desktop sink applies. Check that the file of step 2 exists and is not
  empty, and that `NOTIFY_DISCORD_WEBHOOK_FILE` is unset or points at it.
- `discord: failed (http 401)` or `(http 404)`: the webhook was deleted or the
  URL was cut short when it was copied. Create a new webhook and redo step 2.
- `discord: failed (http 429)`: Discord's rate limit. Wait a minute, and give
  the loop that sends so often a `--key`.
