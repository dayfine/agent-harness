#!/bin/sh
# Tests for dev/lib/token-meter.sh. Offline: invented transcripts, an
# invented ledger, price table and quota log in a temp dir, a throwaway git
# repo for the worktree filter, and a fake gh on PATH for --prs. The state
# folder is a temp dir too, so a quota log of this machine is never read.
# Needs python3 and git.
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
export XDG_STATE_HOME="$T/state"
meter() {
  FAKE="$T" PATH="$T/bin:$PATH" CLAUDE_PROJECTS_DIR="$P" \
    sh "$SCRIPT" --since 2026-01-10 --until 2026-01-17 --project "$R" "$@" 2>"$T/err"
}
bare() { FAKE="$T" PATH="$T/bin:$PATH" CLAUDE_PROJECTS_DIR="$P" sh "$SCRIPT" "$@" 2>"$T/err"; }

echo "token-meter:"
out=$(meter)
has "says volumes, not costs" "$out" "Token counts are volumes, not costs."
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

# no --prs, no --ledger, no quota log: those sections are absent and gh is never run
hasnt "no accepted-result section without --prs" "$out" "## 6."
hasnt "no scarce-run section without --ledger" "$out" "## 7."
hasnt "no plan quota section without a quota log" "$out" "## 8."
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

# ---- API-equivalent at list price ----
# The fixtures' models are in no built-in table: no cost, and they are named.
out=$(meter)
has "says list prices are no bill" "$out" "These are list prices for the same volume, not what a subscription costs or what a bill would be."
has "built-in table and its date" "$out" "(built-in table, read 20"
has "unpriced model row" "$out" "| model-big | 7 | 868.0k | 94.3 % | 859.0k | 9.0k | 122.7k | unpriced |"
has "unpriced total" "$out" "| tokens | 920.0k |  | unpriced |"
has "unpriced models are named" "$out" "leaves out 9 calls (920.0k tokens) that the price table gives no price for, in: \`model-big\`, \`model-small\`."
has "no TTL split: 5-minute rate, and said" "$out" "9.0k at the 5-minute rate, 0 at the 1-hour rate. 9.0k of them came with no TTL split"

# A price table of our own (USD per million tokens). model-small leaves its
# cache writes empty (input x 1.25 and x 2); model-nocache has no cache-read
# price; model-tier costs more for a prompt over 1000 tokens.
PRICES="$T/prices.tsv"
{
  printf 'model\tinput\toutput\tcache_read\tcache_write_5m\tcache_write_1h\tprompt_over\n'
  printf '# a comment\n'
  printf 'model-big\t10\t50\t1\t12.5\t20\n'
  printf 'model-small\t1\t5\t0.1\n'
  printf 'model-nocache\t1\t5\t\n'
  printf 'model-tier\t1\t1\t1\t1\t1\n'
  printf 'model-tier\t2\t2\t2\t2\t2\t1000\n'
} > "$PRICES"

# usage FILE TIME ID MODEL FRESH WRITE READ OUT [WRITE-5M WRITE-1H]: one call
# of another project; with the last two, its usage splits the write by TTL.
C="$T/costs"; mkdir -p "$C/p"
usage() {
  ttl=""
  [ -z "${9:-}" ] || ttl=$(printf ',"cache_creation":{"ephemeral_5m_input_tokens":%s,"ephemeral_1h_input_tokens":%s}' "$9" "${10}")
  printf '{"type":"assistant","timestamp":"%s","requestId":"req_%s","sessionId":"c0575e55","cwd":"%s","message":{"id":"msg_%s","model":"%s","usage":{"input_tokens":%s,"cache_creation_input_tokens":%s,"cache_read_input_tokens":%s,"output_tokens":%s%s}}}\n' \
    "$2" "$3" "$ELSE" "$3" "$4" "$5" "$6" "$7" "$8" "$ttl" >> "$1"
}
costs() { CLAUDE_PROJECTS_DIR="$C" sh "$SCRIPT" --since 2026-01-10 --until 2026-01-17 --all-projects "$@" 2>"$T/err"; }
# By hand, in USD: c1 fresh 0.1M x 10 = 1.00, writes 0.04M x 12.5 + 0.16M x 20
# = 3.70, reads 1M x 1 = 1.00, output 0.01M x 50 = 0.50: 6.20. c2 has no
# split: 0.1M x 12.5 = 1.25, output 0.03M x 50 = 1.50: 2.75. c3 fresh 1M x 1
# = 1.00, 1-hour write 0.4M x 2 = 0.80, output 0.2M x 5 = 1.00: 2.80.
usage "$C/p/a.jsonl" 2026-01-11T10:00:00.000Z c1 model-big-20260101 100000 200000 1000000 10000 40000 160000
usage "$C/p/a.jsonl" 2026-01-11T10:10:00.000Z c2 model-big 0 100000 0 30000
usage "$C/p/a.jsonl" 2026-01-11T10:20:00.000Z c3 model-small 1000000 400000 0 200000 0 400000
usage "$C/p/a.jsonl" 2026-01-11T10:30:00.000Z c4 model-big-2 1000 0 0 1000
usage "$C/p/a.jsonl" 2026-01-11T10:40:00.000Z c5 model-other 7000 0 0 1000
out=$(costs --prices "$PRICES")
has "--prices names its table" "$out" "(price table \`prices.tsv\`)"
has "a dated model id is priced by prefix" "$out" "| model-big-20260101 | 1 | 1.31M | 43.0 % | 1.30M | 10.0k | 1.30M | \$6.20 |"
has "no TTL split: all at the 5-minute rate" "$out" "| model-big | 1 | 130.0k | 4.3 % | 100.0k | 30.0k | 100.0k | \$2.75 |"
has "empty write prices follow input" "$out" "| model-small | 1 | 1.60M | 52.5 % | 1.40M | 200.0k | 1.40M | \$2.80 |"
has "a later version is another model" "$out" "| model-big-2 | 1 | 2.0k | 0.1 % | 1.0k | 1.0k | 1.0k | unpriced |"
has "a model the table lacks is unpriced" "$out" "| model-other | 1 | 8.0k | 0.3 % | 7.0k | 1.0k | 7.0k | unpriced |"
has "fresh input at list price" "$out" "| fresh input | 1.11M | 39.5 % | \$2.00 |"
has "cache writes at list price, by TTL" "$out" "| cache writes | 700.0k | 24.9 % | \$5.75 |"
has "cache reads at list price" "$out" "| cache reads | 1.00M | 35.6 % | \$1.00 |"
has "input side at list price" "$out" "| input side | 2.81M |  | \$8.75 |"
has "output at list price" "$out" "| output | 242.0k |  | \$3.00 |"
has "total at list price" "$out" "| tokens | 3.05M |  | \$11.75 |"
has "TTL split used, the rest said" "$out" "140.0k at the 5-minute rate, 560.0k at the 1-hour rate. 100.0k of them came with no TTL split"
has "unpriced calls are counted and named" "$out" "leaves out 2 calls (10.0k tokens) that the price table gives no price for, in: \`model-other\`, \`model-big-2\`."
has "without --prices these models are unpriced" "$(costs)" "| tokens | 3.05M |  | unpriced |"

# A missing cache-read price leaves only the calls that read the cache
# unpriced; a second row of a model holds over its prompt length.
C2="$T/costs2"; mkdir -p "$C2/p"
usage "$C2/p/a.jsonl" 2026-01-11T10:00:00.000Z d1 model-nocache 1000000 0 0 0 0 0
usage "$C2/p/a.jsonl" 2026-01-11T10:10:00.000Z d2 model-nocache 0 0 5000 1000 0 0
usage "$C2/p/a.jsonl" 2026-01-11T10:20:00.000Z d3 model-tier 1000 0 0 1000000 0 0
usage "$C2/p/a.jsonl" 2026-01-11T10:30:00.000Z d4 model-tier 1001 0 0 1000000 0 0
out=$(CLAUDE_PROJECTS_DIR="$C2" sh "$SCRIPT" --since 2026-01-10 --until 2026-01-17 --all-projects --prices "$PRICES" 2>"$T/err")
has "empty cache-read price: that call is unpriced, not guessed" "$out" "| model-nocache | 2 | 1.01M | 33.4 % | 1.00M | 1.0k | 502.5k | \$1.00 + 1 call unpriced |"
has "prompt_over row holds only over its length" "$out" "| model-tier | 2 | 2.00M | 66.6 % | 2.0k | 2.00M | 1.0k | \$3.00 |"
hasnt "every write split: nothing said about a missing split" "$out" "no TTL split"

# The built-in table: fresh 1M x 8 + output 0.1M x 40 = 12.00; reads 10M x
# 0.20 + output 0.1M x 20 = 4.00; 1-hour write 1M x 4 + output 0.1M x 10 =
# 5.00; the small model at 0.05M x 0.10 + 0.01M x 0.50 = 0.01, and over a
# 100k prompt at 0.2M x 0.50 + 0.1M x 2.50 = 0.35.
C3="$T/costs3"; mkdir -p "$C3/p"
usage "$C3/p/a.jsonl" 2026-01-11T10:00:00.000Z e1 claude-fable-5-2 1000000 0 0 100000
usage "$C3/p/a.jsonl" 2026-01-11T10:10:00.000Z e2 claude-opus-5-5-20260101 0 0 10000000 100000
usage "$C3/p/a.jsonl" 2026-01-11T10:20:00.000Z e3 claude-sonnet-5-5 0 1000000 0 100000 0 1000000
usage "$C3/p/a.jsonl" 2026-01-11T10:30:00.000Z e4 claude-haiku-5-5 50000 0 0 10000
usage "$C3/p/a.jsonl" 2026-01-11T10:40:00.000Z e5 claude-haiku-5-5 200000 0 0 100000
out=$(CLAUDE_PROJECTS_DIR="$C3" sh "$SCRIPT" --since 2026-01-10 --until 2026-01-17 --all-projects 2>"$T/err")
has "built-in: top model" "$out" "| claude-fable-5-2 | 1 | 1.10M | 8.7 % | 1.00M | 100.0k | 1.00M | \$12.00 |"
has "built-in: dated id, cache reads" "$out" "| claude-opus-5-5-20260101 | 1 | 10.10M | 79.8 % | 10.00M | 100.0k | 10.00M | \$4.00 |"
has "built-in: 1-hour cache write" "$out" "| claude-sonnet-5-5 | 1 | 1.10M | 8.7 % | 1.00M | 100.0k | 1.00M | \$5.00 |"
has "built-in: long-prompt prices over 100k" "$out" "| claude-haiku-5-5 | 2 | 360.0k | 2.8 % | 250.0k | 110.0k | 125.0k | \$0.360 |"
has "built-in: total" "$out" "| tokens | 12.66M |  | \$21.36 |"
hasnt "built-in: nothing unpriced" "$out" "unpriced"
printf 'model-big\tcheap\t1\n' > "$T/bad-prices.tsv"
printf 'model\tinput\nmodel-big\t\t1\n' > "$T/no-input.tsv"
for f in "$T/bad-prices.tsv" "$T/no-input.tsv" "$T/no-such-prices.tsv"; do
  set +e; costs --prices "$f" > /dev/null; rc=$?; set -e
  if [ "$rc" = 2 ]; then ok "bad price table: exit 2 (${f##*/})"; else bad "bad price table ${f##*/}" "rc $rc"; fi
done

# ---- plan quota ----
# quota TIME FIVE-PCT FIVE-RESETS SEVEN-PCT SEVEN-RESETS: one log row; times
# as YYYY-MM-DDTHH:MM (UTC), written as epoch seconds; "" leaves a field empty.
Q="$T/quota.tsv"
printf 'epoch\tfive_hour_pct\tfive_hour_resets\tseven_day_pct\tseven_day_resets\n' > "$Q"
quota() {
  python3 - "$@" >> "$Q" <<'ROW'
import datetime, sys
def epoch(s):
    return str(int(datetime.datetime.fromisoformat(s + ":00+00:00").timestamp())) if s else ""
t, five, five_resets, seven, seven_resets = sys.argv[1:6]
print("\t".join([epoch(t), five, epoch(five_resets), seven, epoch(seven_resets)]))
ROW
}
A=2026-01-13T00:00; B=2026-01-20T00:00; F=2026-01-12T15:00
# 7-day window A. Counted: 07:55-08:05 (+1, m10: another project's call,
# 5.0k tokens, 0.054 USD with the table above), 08:05-08:15 (+0), 09:55-10:05
# (+2, m5: 201.0k, 0.25), 11:58-12:10 (+2, m6 and m7: 52.0k, 0.015; the row
# between them has no 7-day fields). Left out: the 30-minute gap that holds
# m11 (+3) and two more gaps (+0).
quota 2026-01-12T07:55 "" "" 40 "$A"
quota 2026-01-12T08:05 "" "" 41 "$A"
quota 2026-01-12T08:15 "" "" 41 "$A"
quota 2026-01-12T08:45 "" "" 44 "$A"
quota 2026-01-12T09:55 "" "" 44 "$A"
quota 2026-01-12T10:05 "" "" 46 "$A"
quota 2026-01-12T11:58 10 "$F" 46 "$A"
quota 2026-01-12T12:02 11 "$F" "" ""
quota 2026-01-12T12:10 13 "$F" 48 "$A"
# The 7-day window reset: window B. Counted: 08:55-09:05 (+2, m8: 402.0k,
# 0.50), 09:05-09:10 (+0) and 09:55-10:05 (+0, m9: 11.0k, 0.06). The rows
# from 09:10 on read below the 3 already seen: stale readings of a session
# that has not called since, so the window stays at 3. A 45-minute gap is
# left out. The last row is after the report window.
# Price-weighted: USD over the model's input price, so A 0.054/10 + 0.25/10
# + 0.007/1 + 0.008/1 per million = 45.4k and B 0.56/10 = 56.0k. A full
# window is the per-point figure x 100: A 258.0k / 5 x 100 = 5.16M.
quota 2026-01-13T08:55 "" "" 1 "$B"
quota 2026-01-13T09:05 "" "" 3 "$B"
quota 2026-01-13T09:10 "" "" 2 "$B"
quota 2026-01-13T09:55 "" "" 2 "$B"
quota 2026-01-13T10:05 "" "" 2.5 "$B"
quota 2026-01-20T10:05 "" "" 9 "$B"
out=$(meter --prices "$PRICES" --quota-log "$Q")
has "quota section, rows in the window" "$out" "The quota log has 14 rows in the window."
has "quota section says all projects" "$out" "counts the calls of all projects in each span, whatever \`--project\` says"
has "the project's own totals keep the project filter" "$out" "| calls | 9 |"
has "window A: all-projects volume despite --project, gaps left out" "$out" \
  "| 2026-01-13T00:00:00Z | 42 min | 5.0 | 258.0k | 45.4k | \$0.319 | 51.6k | \$0.064 | 5.16M | 908.0k | \$6.38 |  |"
has "window B: a lower reading is a stale one from an idle session; under 5 points" "$out" \
  "| 2026-01-20T00:00:00Z | 25 min | 2.0 | 413.0k | 56.0k | \$0.560 | 206.5k | \$0.280 | 20.65M | 2.80M | \$28.00 | under 5 points: rough |"
has "both windows together" "$out" \
  "| all 2 windows | 1.1 h | 7.0 | 671.0k | 101.4k | \$0.879 | 95.9k | \$0.126 | 9.59M | 1.45M | \$12.56 |  |"
has "implied size of the 7-day window" "$out" "**A full 7-day window is about 9.59M tokens (1.45M price-weighted), \$12.56 at list price**, implied by the 7.0 points gained in counted spans."
has "7-day coverage and the gaps" "$out" "Counted spans cover 1.1 h, 0.3 % of the length of 2 windows; the percentage rose another 3.0 points in the gaps left out."
has "5-hour window, a row with empty 7-day fields still counts" "$out" \
  "| 2026-01-12T15:00:00Z | 12 min | 3.0 | 52.0k | 15.0k | \$0.015 | 17.3k | \$0.005 | 1.73M | 500.0k | \$0.500 | under 5 points: rough |"
has "5-hour warning under 5 points" "$out" "**A full 5-hour window is about 1.73M tokens (500.0k price-weighted), \$0.500 at list price**, implied by the 3.0 points gained in counted spans. WARNING: fewer than 5 points were observed"
hasnt "7-day: no warning at 5 points or more" "$out" "implied by the 7.5 points gained in counted spans. WARNING"
has "quota limits: other devices" "$out" "use from other devices or from the chat apps counts toward the percentage but not toward this machine's volume"
has "quota limits: unknown weighting" "$out" "How the vendor weights cached reads and model tiers is not published"
all=$(bare --since 2026-01-10 --until 2026-01-17 --all-projects --prices "$PRICES" --quota-log "$Q")
if [ "$(printf '%s\n' "$out" | sed -n '/^## 8\./,$p')" = "$(printf '%s\n' "$all" | sed -n '/^## 8\./,$p')" ]; then
  ok "quota section is the same with --project and --all-projects"
else bad "quota section" "differs between --project and --all-projects"; fi
out=$(meter --quota-log "$Q")
has "unpriced calls in the spans are said" "$out" "6 calls in the counted spans (671.0k tokens) are unpriced"
mkdir -p "$T/state2/agent-harness"; cp "$Q" "$T/state2/agent-harness/quota-log.tsv"
has "the default quota log is read when it exists" "$(XDG_STATE_HOME="$T/state2" meter)" "## 8. Plan quota"
has "a log with no row in the window" "$(meter --since 2026-01-14 --until 2026-01-15 --quota-log "$Q")" "The quota log has no row in the window."
printf 'epoch\tseven_day_pct\n' > "$T/short-quota.tsv"
for f in "$T/short-quota.tsv" "$T/no-such-quota.tsv"; do
  set +e; meter --quota-log "$f" > /dev/null; rc=$?; set -e
  if [ "$rc" = 2 ]; then ok "bad quota log: exit 2 (${f##*/})"; else bad "bad quota log ${f##*/}" "rc $rc"; fi
done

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
