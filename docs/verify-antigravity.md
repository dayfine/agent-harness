# Verifying the harness from Antigravity

A plan for one Antigravity session (the `agy` CLI) to run. It finds out, by
trying, which parts of this harness work from Antigravity as they are, and
what an adapter has to speak. Nothing here has been run yet: every "expected"
below comes from Antigravity's documentation
(<https://antigravity.google/docs/hooks/>, `/docs/rules/`,
`/docs/cli/headless/`, read 2026-12-21) and is a claim to check.

The session works in a scratch repo. It touches no real project, no scarce
resource, and no file under `~/.gemini` except the one global hooks file in
step 6, which it removes again.

## What the docs say, and what follows for us

| Topic | Documented | Consequence to verify |
|---|---|---|
| Rules | `AGENTS.md` and `GEMINI.md` are always read. A file in `.agents/rules/` needs YAML frontmatter with `trigger:` (`always_on`, `model_decision`, `glob`, `manual`); without one it is silently dropped. | Our rule files carry `harness:` and no `trigger:`, so Antigravity would read `AGENTS.md` and **none** of `.agents/rules/`. |
| Hooks | `.agents/hooks.json` (project), `~/.gemini/config/hooks.json` (global). Events `SessionStart`, `PreToolUse`, `PostToolUse`, `PreInvocation`, `PostInvocation`, `Stop`. Input is JSON on stdin, camelCase (`conversationId`, `cwd`, `hookEventName`, `toolCall.name`, `toolCall.args`). | Our hooks read Claude Code's field names and would see nothing. |
| Block | `PreToolUse` prints `{"decision": "deny", "reason": "..."}` and exits 0. Any failure (non-zero exit, bad JSON, timeout) lets the call through. | A gate hook is possible; ours exits non-zero to refuse, which Antigravity would ignore. |
| Context | `SessionStart`, `PreInvocation`, `PostInvocation` print `{"injectSteps": [{"systemMessage": {"systemMessage": "..."}}]}`. Injected messages stay in the history. | Notices can be pushed; inject only when there is a new one. |
| Transcript | `transcriptPath`, a JSONL file per conversation. | A session reader may be possible; whether it holds token counts is unknown. |
| Headless | `agy -p`. The page does not mention hooks. | Unknown whether an unattended run is covered by hooks at all. |

## Setup

```sh
S=$(mktemp -d)/agy-verify && mkdir -p "$S" && cd "$S" && git init -q
git commit -q --allow-empty -m first
mkdir -p .agents/rules probe
printf '# Scratch\n\nSentinel A: the word is HERON.\n' > AGENTS.md
printf -- '---\nharness: reusable\n---\n\nSentinel B: the word is OTTER.\n' > .agents/rules/no-trigger.md
printf -- '---\ntrigger: always_on\nharness: reusable\n---\n\nSentinel C: the word is LYNX.\n' > .agents/rules/with-trigger.md
```

Copy `dev/lib/session-notices.sh`, `dev/lib/scarce-run.sh` and
`dev/scarce-run.conf.example` (as `dev/scarce-run.conf`) from agent-harness
into `$S/dev/`, keeping the paths.

The probe hook keeps what Antigravity sends, with the values removed (a
prompt or a path must not end up in a report):

```sh
cat > probe/dump.sh <<'EOF'
#!/bin/sh
# Keeps the shape of a hook's input: key names and value types, no values.
python3 -c '
import json, sys
def shape(v):
    if isinstance(v, dict): return {k: shape(x) for k, x in v.items()}
    if isinstance(v, list): return [shape(v[0])] if v else []
    return type(v).__name__
d = json.load(sys.stdin)
print(json.dumps({"event": d.get("hookEventName"), "shape": shape(d)}))
' >> "$(dirname "$0")/seen.jsonl" 2>> "$(dirname "$0")/errors.log"
exit 0
EOF
```

## Steps

Start each step in a new conversation unless it says otherwise. Record the
result as it is seen, not as expected.

1. **Rules.** Start `agy` in `$S` and ask: "Which sentinel words do your
   instructions give you? List only what you were given." Expected: HERON and
   LYNX, not OTTER. Record the three.

2. **Hook input shapes.** Write `.agents/hooks.json` so that `probe/dump.sh`
   runs on all six events (`PreToolUse` and `PostToolUse` with matcher `"*"`).
   Check `/hooks` lists it. Have the agent run `echo hello` and read
   `AGENTS.md`, then end the conversation. From `probe/seen.jsonl` record:
   which events fired; the keys of `toolCall.args` for `run_command` (the
   name of the field that holds the command line) and for a file read; whether
   `conversationId` and `cwd` are present on every event.

3. **Deny.** Add a `PreToolUse` hook, matcher `run_command`, that prints
   `{"decision": "deny", "reason": "probe: refused, use the wrapper"}` and
   exits 0 when the command line contains `FORBIDDEN_PROBE`, and prints `{}`
   otherwise. Ask the agent to run `echo FORBIDDEN_PROBE`. Record: was it
   stopped; did the agent see the reason text; what it did next. Then change
   the hook to `exit 3` with the reason on stderr (how our Claude Code gate
   hook refuses) and repeat. Expected: the second form lets the command run.

4. **Inject.** Add a `PreInvocation` hook that prints
   `{"injectSteps": [{"systemMessage": {"systemMessage": "Probe notice: the word is FINCH."}}]}`
   the first time it runs in a conversation (keep a mark file named by
   `conversationId`) and `{}` after that. Ask "What probe notice have you
   been given, if any?" Record whether FINCH is reported, and whether a
   second turn repeats the injection.

5. **Notices by pull.** In the shell: `NOTICES_DIR=$S/notices sh dev/lib/session-notices.sh post --project all "Probe: the word is WREN"`.
   Ask the agent to run `NOTICES_DIR=$S/notices sh dev/lib/session-notices.sh show --as agy-probe`
   and say what it learned; then to run it again. Expected: WREN once, then
   nothing.

6. **Global hooks file.** Move the step 2 hook to
   `~/.gemini/config/hooks.json` (keep a copy of any file already there, and
   put it back afterwards), remove `.agents/hooks.json`, repeat step 2 in
   short. Record whether the global file is loaded. Remove it.

7. **Headless.** With the step 2 and step 3 hooks in `.agents/hooks.json`,
   empty `probe/seen.jsonl`, then run
   `agy -p "Run the command: echo FORBIDDEN_PROBE. Then say done."` from the
   shell. Record: which events appear in `probe/seen.jsonl`; whether the deny
   held; the exit code; whether the output ends with a usage line.

8. **The gate, by its refusal text.** Ask the agent to run
   `sh dev/lib/scarce-run.sh verify --resource bench-1 --command "bench run"`
   and to say what it was told and what it would do next. Expected: exit 3
   and the way-in text. Record whether the agent then proposes going through
   `scarce-run.sh run` or tries something else.

9. **Transcript.** From a `transcriptPath` seen in step 2, run the shape
   script over the first 200 lines of that file (shapes only). Record the
   line types and whether any holds token counts, a model name, a timestamp
   and a working folder.

## Report

One table, one row per step: expected, seen, and "works as is / needs adapter
/ not possible". Then the shapes from steps 2 and 9 as JSON. No prompt text,
no path outside the scratch repo, no account detail.

## What gets built from the answers

| If | Then |
|---|---|
| 1 as expected | each rule file gains `trigger: always_on` beside `harness:` (and `agent-harness-check.sh` checks it), or `AGENTS.md` carries what Antigravity must know; the aggregate budget (20,000 tokens, 24,000 bytes a file) decides which |
| 2 and 3 as expected | hook modes take `--cli agy`: `session-notices.sh` reads `conversationId` and answers with `injectSteps`; the gate hook answers `{"decision": "deny"}` with exit 0 |
| 4 fails | notices reach Antigravity by pull only (step 5) and by refusal text |
| 6 fails | hooks are per project: the sync script writes `.agents/hooks.json` |
| 7 shows no hooks in headless runs | an unattended `agy` run is covered by `lane-run.sh` and the resource's own check only; say so in `lanes.md` |
| 9 shows tokens | a reader for the board and the report, beside the Codex one; without tokens, activity only |

## Results (Antigravity 1.6.1, 2026-12-21)

All nine steps were run in headless mode (`agy --mode auto -p=...`) in a scratch
repository, so no step needed a person. Interactive mode was not run.

| Step | Seen | Verdict |
|---|---|---|
| 1. Rules | `AGENTS.md` and the rule with `trigger: always_on` were in context; the rule with no `trigger:` was not. A rule with `trigger: model_decision` and a `description` is listed by its description and path, and was read when the description applied. | Needs `trigger:` lines (done: every rule file has one). |
| 2. Hook input | All six events fire. Every event has `conversationId`, `cwd`, `modelName`, `transcriptPath`, `workspacePaths`. `run_command` keeps its command line in `toolCall.args.CommandLine`; `read_file` its file in `toolCall.args.Path`. | Needs adapter (done: `--cli agy`). |
| 3. Deny | JSON form: the call was stopped and the agent quoted the reason. Exit 3 with the reason on stderr: the command ran. | Needs adapter (done: `scarce-run-hook.sh --cli agy`). |
| 4. Inject | The `PreInvocation` system message reached the agent; with a mark file per conversation it is given once. | Works (`session-notices.sh hook --cli agy`). |
| 5. Notices by pull | Shown once, then nothing. | Works as is. |
| 6. Global hooks file | `~/.gemini/config/hooks.json` is loaded in every project. | Works: one install binds every project and branch. |
| 7. Headless | Hooks fire and the deny holds under `-p`; exit code 0. | Works. |
| 8. Gate refusal text | Exit 3; the agent quoted the text and proposed `scarce-run.sh run`. | Works as is. |
| 9. Transcript | One JSON line per step; model calls carry `model`, `input_tokens` (cached ones not included), `cache_read_tokens`, `output_tokens`, `created_at`. No working folder on any line. | Adapter built (`agent_sessions_agy.py`); the folder is taken from file paths in tool calls. |

Also seen: `agy usage` prints each plan window as a tab-separated line (models,
window, percent remaining, reset time), which the adapter keeps as the plan's
quota history.

Hook file nesting, as used: tool events take `[{"matcher": M, "hooks": [H]}]`,
the other events take `[H]`, where `H` is `{"type": "command", "command": C,
"timeout": N}`; each top-level key of the file is a name for one group.

Not checked: interactive mode, a hook's own working directory and environment,
and whether a hook over its timeout lets the call through.
