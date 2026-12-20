#!/bin/sh
# Tests for dev/lib/token-meter.sh. Offline: invented transcripts and an
# invented ledger in a temp dir, a throwaway git repo for the worktree
# filter, and a fake gh on PATH for --prs. Needs python3 and git.
# Run with: sh bin/test-token-meter.sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$SCRIPT_DIR/../dev/lib/token-meter.sh"
PASS=0
FAIL=0
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1 -- $2"; FAIL=$((FAIL + 1)); }
has() { if printf '%s\n' "$2" | grep -qF -- "$3"; then ok "$1"; else bad "$1" "expected '$3' in: $2"; fi; }
hasnt() { if printf '%s\n' "$2" | grep -qF -- "$3"; then bad "$1" "unexpected '$3' in: $2"; else ok "$1"; fi; }

# ---- a project with one linked worktree, and a folder outside it ----
R="$T/repo"; W="$T/wt-feat"; GONE="$T/wt-gone"; ELSE="$T/elsewhere"
mkdir -p "$ELSE"
git init -q "$R"
git -C "$R" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false \
  commit -q --allow-empty -m init
git -C "$R" worktree add -q "$W" -b feat/a

# ---- transcripts ----
P="$T/projects"
S1=5e551001-aaaa; S2=5e552002-bbbb
mkdir -p "$P/proj-a/$S1/subagents" "$P/proj-b"
MAIN="$P/proj-a/$S1.jsonl"; SUB="$P/proj-a/$S1/subagents"; OTHER="$P/proj-b/$S2.jsonl"

# call FILE TIME ID SESSION CWD BRANCH MODEL FRESH WRITE READ OUT [EXTRA-MEMBERS]
call() {
  printf '{"type":"assistant",%s"timestamp":"%s","requestId":"req_%s","sessionId":"%s","cwd":"%s","gitBranch":"%s","message":{"id":"msg_%s","model":"%s","usage":{"input_tokens":%s,"cache_creation_input_tokens":%s,"cache_read_input_tokens":%s,"output_tokens":%s}}}\n' \
    "${12:-}" "$2" "$3" "$4" "$5" "$6" "$3" "$7" "$8" "$9" "${10}" "${11}" >> "$1"
}

# The main session, started in the repo. m1 is written twice (streamed), m3
# and m4 fall outside the window, m5 was made from a worktree that is gone.
printf '{"type":"user","sessionId":"%s","cwd":"%s","timestamp":"2026-01-11T09:59:00.000Z","message":{"role":"user","content":"what is our \\"usage\\" today?"}}\n' "$S1" "$R" > "$MAIN"
call "$MAIN" 2026-01-11T10:00:00.000Z m1 "$S1" "$R" main model-big 1000 9000 30000 500
call "$MAIN" 2026-01-11T10:00:00.000Z m1 "$S1" "$R" main model-big 1000 9000 30000 2000
call "$MAIN" 2026-01-11T11:00:00.000Z m2 "$S1" "$R" main model-big 0 0 100000 1000
call "$MAIN" 2026-01-09T10:00:00.000Z m3 "$S1" "$R" main model-big 0 0 400000 1000
call "$MAIN" 2026-01-17T00:00:00.000Z m4 "$S1" "$R" main model-big 0 0 400000 1000
call "$MAIN" 2026-01-12T10:00:00.000Z m5 "$S1" "$GONE" feat/gone model-big 0 0 200000 1000
call "$MAIN" 2026-01-12T10:01:00.000Z m0 "$S1" "$R" main "<synthetic>" 0 0 0 0
printf '{"timestamp":"2026-01-12T10:02:00.000Z","message":{"usage":{"input_tokens":77777\n' >> "$MAIN"

# Three subagents of that session, in the linked worktree: one typed by its
# meta file (which wins over the line's attributionAgent), one by the line,
# one not at all.
side() { printf '"isSidechain":true,"agentId":"%s",%s' "$1" "${2:-}"; }
call "$SUB/agent-aaa1.jsonl" 2026-01-12T12:00:00.000Z m6 "$S1" "$W" feat/a model-small 0 0 20000 1000 "$(side aaa1 '"attributionAgent":"general",')"
call "$SUB/agent-aaa1.jsonl" 2026-01-12T12:05:00.000Z m7 "$S1" "$W" feat/a model-small 0 0 30000 1000 "$(side aaa1 '"attributionAgent":"general",')"
printf '{"agentType":"reviewer","description":"x"}\n' > "$SUB/agent-aaa1.meta.json"
call "$SUB/agent-bbb2.jsonl" 2026-01-13T09:00:00.000Z m8 "$S1" "$W" feat/a model-big 0 0 400000 2000 "$(side bbb2 '"attributionAgent":"builder",')"
call "$SUB/agent-ccc3.jsonl" 2026-01-13T10:00:00.000Z m9 "$S1" "$W" feat/b model-big 0 0 10000 1000 "$(side ccc3)"
call "$SUB/agent-ccc3.jsonl" 2026-01-13T11:00:00.000Z m12 "$S1" "$W" feat/b model-big 0 0 49000 1000 "$(side ccc3)"

# A session of another project: one call there, one inside our worktree.
call "$OTHER" 2026-01-12T08:00:00.000Z m10 "$S2" "$ELSE" other model-big 0 0 4000 1000
call "$OTHER" 2026-01-12T08:30:00.000Z m11 "$S2" "$W/sub" feat/a model-big 0 0 60000 1000

# ---- a fake gh ----
mkdir -p "$T/bin"
cat > "$T/bin/gh" <<'GH'
#!/bin/sh
echo "$*" >> "$FAKE/gh-calls"
[ -z "${GH_FAIL:-}" ] || { echo "gh: no network" >&2; exit 1; }
cat <<'JSON'
[{"number":7,"headRefName":"feat/a","state":"MERGED","mergedAt":"2026-01-14T00:00:00Z"},
 {"number":8,"headRefName":"feat/gone","state":"CLOSED","mergedAt":null},
 {"number":9,"headRefName":"feat/old","state":"MERGED","mergedAt":"2025-12-01T00:00:00Z"},
 {"number":10,"headRefName":"feat/b","state":"OPEN","mergedAt":null},
 {"number":11,"headRefName":"feat/x","state":"MERGED","mergedAt":"2026-01-15T12:00:00Z"}]
JSON
GH
chmod +x "$T/bin/gh"

# meter ARGS...: the week of the fixtures, the repo as the project
meter() {
  FAKE="$T" PATH="$T/bin:$PATH" CLAUDE_PROJECTS_DIR="$P" \
    sh "$SCRIPT" --since 2026-01-10 --until 2026-01-17 --project "$R" "$@" 2>"$T/err"
}
bare() { FAKE="$T" PATH="$T/bin:$PATH" CLAUDE_PROJECTS_DIR="$P" sh "$SCRIPT" "$@" 2>"$T/err"; }

echo "token-meter:"
out=$(meter)
has "says volumes, not costs" "$out" "These are token volumes, not costs."
has "says cache reads count in full" "$out" "A cache read is counted at its full volume"

# totals; m1 counted once with its last output, zero-usage and broken lines skipped
has "calls deduplicated by message and request id" "$out" "| calls | 9 |"
has "fresh input" "$out" "| fresh input | 1.0k | 0.1 % |"
has "cache writes" "$out" "| cache writes | 9.0k | 1.0 % |"
has "cache reads" "$out" "| cache reads | 899.0k | 98.9 % |"
has "a repeated line keeps the largest output" "$out" "| output | 11.0k |"
has "tokens" "$out" "| tokens | 920.0k |"
has "mean context per call" "$out" "| mean context per call | 101.0k |"

# window: by each call's own timestamp, since <= t < until
hasnt "calls outside the window are left out" "$out" "400.0k | 401.0k"
has "narrow window keeps one day" "$(meter --since 2026-01-13 --until 2026-01-14)" "| calls | 3 |"
has "since without until runs to now" \
  "$(TOKEN_METER_NOW=2026-01-17T00:00:01Z bare --since 2026-01-13 --project "$R")" "| calls | 4 |"
days=$(TOKEN_METER_NOW=2026-01-17T00:00:00Z bare --days 7 --project "$R")
if [ "$days" = "$out" ]; then ok "--days N is the last N days"; else bad "--days" "differs from --since/--until"; fi

# project filter
has "project line counts kept and seen" "$out" "Kept 9 of the 10 calls in the window; 1 of those only because"
has "all projects" "$(bare --since 2026-01-10 --until 2026-01-17 --all-projects)" "| calls | 10 |"
has "default project is the current repo" "$(cd "$W" && bare --since 2026-01-10 --until 2026-01-17)" "| calls | 9 |"

# by model
has "model rows" "$out" "| model-big | 7 | 868.0k | 94.3 % |"
has "second model" "$out" "| model-small | 2 | 52.0k | 5.7 % |"
hasnt "zero-usage message is no call" "$out" "synthetic"

# main session and subagents
has "main session" "$out" "| main session | model-big (100.0 %) | 4 | 405.0k | 44.0 % |"
has "subagents together" "$out" "| subagents, all | model-big (89.9 %) | 5 | 515.0k | 56.0 % |"
has "type from the meta file" "$out" "| subagent: reviewer | model-small (100.0 %) | 2 | 52.0k |"
hasnt "meta file wins over the line" "$out" "subagent: general"
has "type from the line" "$out" "| subagent: builder | model-big (100.0 %) | 1 | 402.0k |"
has "no type: plain subagent" "$out" "| subagent, type unknown | model-big (100.0 %) | 2 | 61.0k |"

# context buckets
has "bucket under 50k" "$out" "| under 50k | 5 | 155.0k |"
has "bucket 50k to 150k" "$out" "| 50k to 150k | 2 | 162.0k |"
has "bucket 150k to 300k" "$out" "| 150k to 300k | 1 | 201.0k |"
has "bucket over 300k" "$out" "| over 300k | 1 | 402.0k |"

# sessions over budget
has "over-budget count" "$out" "Budget: 150.0k of context per call. 2 of 5 sessions peaked above it; they hold 81.1 % of the tokens."
has "subagent session row" "$out" "| 5e551001:bbb2 | builder | feat/a | wt-feat | 1 | 400.0k | 402.0k | over |"
has "main session row" "$out" "| 5e551001 | main | main | repo | 3 | 200.0k | 344.0k | over |"
has "session under budget is unmarked" "$out" "| 5e552002 | main | feat/a | wt-feat | 1 | 60.0k | 61.0k |  |"
has "--budget moves the line" "$(meter --budget 250000)" "1 of 5 sessions peaked above it"

# no --prs, no --ledger: those sections are absent and gh is never run
hasnt "no accepted-result section without --prs" "$out" "## 6."
hasnt "no scarce-run section without --ledger" "$out" "## 7."
if [ -e "$T/gh-calls" ]; then bad "offline without --prs" "gh was called"; else ok "offline without --prs"; fi

# --prs
out=$(meter --prs)
has "gh asked for every state" "$(cat "$T/gh-calls")" "pr list --state all --json number,headRefName,state,mergedAt --limit 1000"
has "tokens per merged pull request" "$out" "**460.0k tokens per merged pull request**: 920.0k tokens in the window over 2 pull requests merged in it (1 with calls"
has "merged in the window" "$out" "| merged in the window: accepted | 1 | 4 | 515.0k | 56.0 % |"
has "still open" "$out" "| pull request still open | 1 | 2 | 61.0k | 6.6 % |"
has "closed unmerged" "$out" "| closed unmerged: not accepted | 1 | 1 | 201.0k | 21.8 % |"
has "no pull request" "$out" "| no pull request: not accepted | 1 | 2 | 143.0k | 15.5 % |"
has "merged pull request row" "$out" "| #7 | feat/a | 4 | 515.0k |"
has "closed branch listed as not accepted" "$out" "| feat/gone | #8 | 1 | 201.0k |"
has "branch without a pull request" "$out" "| main | none | 2 | 143.0k |"
out=$(meter --prs --since 2026-01-13 --until 2026-01-14)
has "a merge at the window's end is outside it" "$out" "| merged outside the window | 1 | 1 | 402.0k |"
has "no merge in the window" "$out" "No pull request was merged in the window"
set +e; out=$(GH_FAIL=1 meter --prs); rc=$?; set -e
if [ "$rc" = 4 ]; then ok "gh failure: exit 4"; else bad "gh failure" "rc $rc"; fi
has "gh failure keeps the other sections" "$out" "| calls | 9 |"
has "gh failure is said in the report" "$out" "\`gh pr list\` failed"

# --ledger: L0 opened before the window, L1/L2/L4 from the linked worktree,
# L3 from the main session (matched by session for the call in the gone worktree)
L="$T/ledger.tsv"
printf 'time\tevent\tid\tresource\ttarget\tkind\tresult\tat\tmeasure\tcwd\tsession\tquestion\tprediction\tchange\tnote\n' > "$L"
# row TIME EVENT ID TARGET RESULT CWD SESSION
row() { printf '%s\t%s\t%s\tbench-1\t%s\trun\t%s\t\t\t%s\t%s\t\t\t\t\n' "$1" "$2" "$3" "$4" "$5" "$6" "$7" >> "$L"; }
row 2026-01-08T09:00:00Z open  L0 t-alpha ""      "$W" ""
row 2026-01-12T09:00:00Z trial L0 t-alpha pass    ""   ""
row 2026-01-11T10:30:00Z open  L3 t-alpha ""      "$R" "$S1"
row 2026-01-11T10:40:00Z trial L3 t-alpha aborted ""   ""
row 2026-01-11T10:50:00Z trial L3 t-alpha pass    ""   ""
row 2026-01-12T11:00:00Z open  L1 t-alpha ""      "$W" ""
row 2026-01-12T11:10:00Z trial L1 t-alpha pass    ""   ""
row 2026-01-12T11:20:00Z trial L1 t-alpha fail    ""   ""
row 2026-01-13T09:30:00Z open  L2 t-beta  ""      "$W" ""
row 2026-01-13T09:40:00Z trial L2 t-beta  pass    ""   ""
row 2026-01-13T10:30:00Z open  L4 t-beta  ""      "$W" ""
row 2026-01-13T10:30:00Z open  L4 t-gamma ""      "$W" ""
row 2026-01-13T10:40:00Z trial L4 t-gamma pass    ""   ""
out=$(meter --ledger "$L")
has "tokens per trial" "$out" "**136.2k tokens per trial**"
has "launches and trials in the window" "$out" "817.0k tokens (88.8 % of the window) over 4 launches and 6 trials"
has "calls before any launch" "$out" "0 launches had no call, and 103.0k tokens fall under no launch"
has "target with two launches" "$out" "| t-alpha | 2 | 4 | 2 | 1 | 1 | 756.0k | 378.0k | 189.0k |"
has "a two-target launch is split" "$out" "| t-beta | 2 | 1 | 1 | 0 | 0 | 36.0k | 18.0k | 36.0k |"
has "the other half of the split" "$out" "| t-gamma | 1 | 1 | 1 | 0 | 0 | 25.0k | 25.0k | 25.0k |"
has "join by worktree, latest launch at or before the call" "$out" "| L1 | 2026-01-12T11:00:00Z | t-alpha | 2 | 3 | 454.0k | 227.0k |"
has "join by session" "$out" "| L3 | 2026-01-11T10:30:00Z | t-alpha | 2 | 2 | 302.0k | 151.0k |"
has "launch with two targets" "$out" "| L4 | 2026-01-13T10:30:00Z | t-beta, t-gamma | 1 | 1 | 50.0k | 50.0k |"
hasnt "a launch opened before the window is left out" "$out" "| L0 |"
printf 'time\tevent\tid\n' > "$T/short.tsv"
set +e; meter --ledger "$T/short.tsv" > /dev/null; rc=$?; set -e
if [ "$rc" = 2 ]; then ok "ledger without the needed columns: exit 2"; else bad "short ledger" "rc $rc"; fi

# --out, and usage errors
meter --out "$T/report.md" > "$T/stdout"
if [ ! -s "$T/stdout" ] && [ "$(cat "$T/report.md")" = "$(meter)" ]; then ok "--out writes the report"; else bad "--out" "differs"; fi
has "empty window still reports" "$(meter --since 2025-06-01 --until 2025-06-02)" "No calls in the window."
for args in "--until 2026-01-17" "--since 2026-01-17 --until 2026-01-10" "--all-projects --prs" "--project $ELSE" "--bogus"; do
  set +e
  # shellcheck disable=SC2086
  CLAUDE_PROJECTS_DIR="$P" sh "$SCRIPT" $args > /dev/null 2>&1; rc=$?
  set -e
  if [ "$rc" = 2 ]; then ok "usage error: $args"; else bad "usage error: $args" "rc $rc"; fi
done

echo "token-meter: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
