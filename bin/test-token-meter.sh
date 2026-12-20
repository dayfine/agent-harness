#!/bin/sh
# End-to-end smoke test of dev/lib/token-meter.sh: the wrapper finds its
# Python from anywhere, one full run writes every section, and the options
# that touch files, the environment and exit codes work. The logic itself is
# tested function by function in dev/lib/token_meter_test.py.
# Offline: invented transcripts, ledger and quota log in a temp dir, a
# throwaway git repo for the project filter, a fake gh on PATH. The state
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
code() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "exit $2, expected $3"; fi; }

# ---- a project with one linked worktree, and a folder outside it ----
R="$T/repo"; W="$T/wt-feat"; ELSE="$T/elsewhere"
mkdir -p "$ELSE"
git init -q "$R"
git -C "$R" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false \
  commit -q --allow-empty -m init
git -C "$R" worktree add -q "$W" -b feat/a

# ---- transcripts: a main session in the repo, its subagent in the worktree,
# a session of another project ----
P="$T/projects"
S1=5e551001-aaaa; S2=5e552002-bbbb
mkdir -p "$P/proj-a/$S1/subagents" "$P/proj-b"
# call FILE TIME ID SESSION CWD BRANCH MODEL FRESH WRITE READ OUT [EXTRA-MEMBERS]
call() {
  printf '{"type":"assistant",%s"timestamp":"%s","requestId":"req_%s","sessionId":"%s","cwd":"%s","gitBranch":"%s","message":{"id":"msg_%s","model":"%s","usage":{"input_tokens":%s,"cache_creation_input_tokens":%s,"cache_read_input_tokens":%s,"output_tokens":%s}}}\n' \
    "${12:-}" "$2" "$3" "$4" "$5" "$6" "$3" "$7" "$8" "$9" "${10}" "${11}" >> "$1"
}
MAIN="$P/proj-a/$S1.jsonl"; SUB="$P/proj-a/$S1/subagents/agent-aaa1.jsonl"
call "$MAIN" 2026-01-11T10:00:00.000Z m1 "$S1" "$R" main claude-opus-5-5 1000 9000 30000 500
call "$MAIN" 2026-01-11T10:00:00.000Z m1 "$S1" "$R" main claude-opus-5-5 1000 9000 30000 2000
call "$MAIN" 2026-01-12T10:05:00.000Z m2 "$S1" "$R" main claude-opus-5-5 0 0 200000 1000
call "$SUB" 2026-01-12T12:00:00.000Z m3 "$S1" "$W" feat/a claude-haiku-5-5 0 0 20000 1000 '"isSidechain":true,"agentId":"aaa1",'
printf '{"agentType":"reviewer"}\n' > "$P/proj-a/$S1/subagents/agent-aaa1.meta.json"
call "$P/proj-b/$S2.jsonl" 2026-01-12T10:01:00.000Z m4 "$S2" "$ELSE" other claude-opus-5-5 0 0 4000 1000

# ---- a fake gh, a ledger, a quota log ----
mkdir -p "$T/bin"
cat > "$T/bin/gh" <<'GH'
#!/bin/sh
echo "$*" >> "$FAKE/gh-calls"
[ -z "${GH_FAIL:-}" ] || { echo "gh: no network" >&2; exit 1; }
echo '[{"number":7,"headRefName":"feat/a","state":"MERGED","mergedAt":"2026-01-14T00:00:00Z"}]'
GH
chmod +x "$T/bin/gh"
L="$T/ledger.tsv"
printf 'time\tevent\tid\ttarget\tresult\tcwd\tsession\n' > "$L"
printf '2026-01-12T11:00:00Z\topen\tL1\tt-alpha\t\t%s\t\n2026-01-12T11:10:00Z\ttrial\tL1\tt-alpha\tpass\t\t\n' "$W" >> "$L"
Q="$T/quota.tsv"
printf 'epoch\tfive_hour_pct\tfive_hour_resets\tseven_day_pct\tseven_day_resets\n' > "$Q"
# 2026-01-12 09:55 and 10:10 UTC; the 7-day window resets 2026-01-13 00:00
printf '1768211700\t\t\t40\t1768262400\n1768212600\t\t\t42\t1768262400\n' >> "$Q"

export XDG_STATE_HOME="$T/state"
WEEK="--since 2026-01-10 --until 2026-01-17"
# meter ARGS...: the week of the fixtures, the repo as the project, run from another folder
meter() {
  # shellcheck disable=SC2086
  (cd "$ELSE" && FAKE="$T" PATH="$T/bin:$PATH" CLAUDE_PROJECTS_DIR="$P" \
    sh "$SCRIPT" $WEEK --project "$R" "$@" 2>"$T/err")
}

echo "token-meter (smoke):"

# the wrapper finds its Python from another folder and through a symlink
out=$(meter)
has "runs from another working directory" "$out" "# Token meter"
mkdir -p "$T/links"; ln -s "$SCRIPT" "$T/links/token-meter"; ln -s token-meter "$T/links/tm"
# shellcheck disable=SC2086
has "runs through a chain of symlinks" "$(cd "$ELSE" && CLAUDE_PROJECTS_DIR="$P" sh "$T/links/tm" $WEEK --project "$R" 2>/dev/null)" "| calls | 3 |"
set +e; (PATH="$T/no-such-dir"; /bin/sh "$SCRIPT" --all-projects >/dev/null 2>&1); rc=$?; set -e
code "no python3: exit 2" "$rc" 2
has "the scan is reported on stderr" "$(cat "$T/err")" "token-meter: read 3 transcript files"

# without --prs, --ledger or a quota log: those sections are absent and gh is never run
hasnt "no accepted-result section without --prs" "$out" "## 6."
hasnt "no scarce-run section without --ledger" "$out" "## 7."
hasnt "no plan quota section without a quota log" "$out" "## 8."
if [ -e "$T/gh-calls" ]; then bad "offline without --prs" "gh was called"; else ok "offline without --prs"; fi

# one full run: every section, a few anchor numbers
out=$(meter --prs --ledger "$L" --quota-log "$Q")
missing=""
for h in "## 1. Totals" "## 2. By model" "## 3. Main session and subagents" "## 4. By context size of the call" \
  "## 5. Sessions over budget" "## 6. Tokens per accepted result" "## 7. Tokens per scarce run" \
  "## 8. Plan quota" "### 7-day window" "### 5-hour window"; do
  printf '%s\n' "$out" | grep -qxF -- "$h" || missing="$missing [$h]"
done
if [ -z "$missing" ]; then ok "every section header"; else bad "section headers" "missing$missing"; fi
has "project line: kept of seen" "$out" "Kept 3 of the 4 calls in the window"
has "totals: a streamed call counted once" "$out" "| tokens | 264.0k |  | \$0.156 |"
has "subagent typed by its meta file" "$out" "| subagent: reviewer | claude-haiku-5-5 (100.0 %) | 1 | 21.0k |"
has "pull request from the fake gh" "$out" "| #7 | feat/a | 1 | 21.0k |"
has "ledger launch" "$out" "| L1 | 2026-01-12T11:00:00Z | t-alpha | 1 | 1 | 21.0k | 21.0k |"
has "quota counts every project's calls" "$out" "| 2026-01-13T00:00:00Z | 15 min | 2.0 | 206.0k |"

# the current repo is the default project; the default quota log is read when it exists
mkdir -p "$T/state2/agent-harness"; cp "$Q" "$T/state2/agent-harness/quota-log.tsv"
# shellcheck disable=SC2086
out=$(cd "$W" && XDG_STATE_HOME="$T/state2" CLAUDE_PROJECTS_DIR="$P" sh "$SCRIPT" $WEEK 2>/dev/null)
has "default project is the current repo" "$out" "| calls | 3 |"
has "default quota log" "$out" "## 8. Plan quota"

# --out, and exit codes
meter --out "$T/report.md" > "$T/stdout"
if [ ! -s "$T/stdout" ] && [ "$(cat "$T/report.md")" = "$(meter)" ]; then ok "--out writes the report"; else bad "--out" "differs"; fi
set +e; out=$(GH_FAIL=1 meter --prs); rc=$?; set -e
code "gh failure: exit 4" "$rc" 4
has "gh failure keeps the other sections" "$out" "\`gh pr list\` failed"
for args in "--bogus" "--until 2026-01-17"; do
  set +e
  # shellcheck disable=SC2086
  CLAUDE_PROJECTS_DIR="$P" sh "$SCRIPT" $args > /dev/null 2>&1; rc=$?
  set -e
  code "usage error: $args" "$rc" 2
done

echo "token-meter: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
