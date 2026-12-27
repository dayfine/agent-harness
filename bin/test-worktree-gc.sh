#!/bin/sh
# Tests for dev/lib/worktree-gc.sh and dev/lib/worktree-add-hook.sh. Every
# repository, worktree, config and cache lives in a temp dir, with HOME and the
# XDG folders pointed there too; the real ones are never read or written. The
# "origin" is a bare repository reached through a github.com URL (git's
# insteadOf), and gh is a fake that answers from a file. The one process a test
# starts is stopped when the file exits.
# Run with: sh bin/test-worktree-gc.sh    (TEST_SH=dash to run the scripts under dash)
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
GC="$SCRIPT_DIR/../dev/lib/worktree-gc.sh"
HOOK="$SCRIPT_DIR/../dev/lib/worktree-add-hook.sh"
SH=${TEST_SH:-sh}
PASS=0
FAIL=0
T="$(mktemp -d)"
BUSY=
cleanup() {
  [ -z "$BUSY" ] || kill "$BUSY" 2>/dev/null || true
  rm -rf "$T"
}
trap cleanup EXIT

mkdir -p "$T/home" "$T/bin"
export HOME="$T/home" XDG_CONFIG_HOME="$T/xdg-config" XDG_STATE_HOME="$T/xdg-state" GIT_CONFIG_NOSYSTEM=1
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE 2>/dev/null || true

ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1 [$2]"; fi; }

URL=https://github.com/acme/widget.git
NOWS=$(($(date +%s) - 60))   # a minute back: every file the tests make is newer
LATER=$((NOWS + 100 * 3600))

# The fake gh: `pr list --repo R --head B ...` prints what the real jq filter would, from
# $FAKE_GH_PRS (one "repo branch OPEN|MERGED|CLOSED sha" per line, newest first).
FAKE_GH="$T/bin/gh"
cat > "$FAKE_GH" << 'EOF'
#!/bin/sh
[ -z "${FAKE_GH_FAIL:-}" ] || { echo "fake gh: no network" >&2; exit 1; }
echo "$*" >> "$FAKE_GH_PRS.calls"
repo=; head=
while [ $# -gt 0 ]; do
  case "$1" in --repo) repo=$2; shift ;; --head) head=$2; shift ;; esac
  shift
done
awk -v r="$repo" -v b="$head" '
  $1 == r && $2 == b { if ($3 == "OPEN") o = 1; else if ($3 == "MERGED" && m == "") m = $4 }
  END { if (o) print "open"; else if (m != "") print "merged " m; else print "none" }' "$FAKE_GH_PRS"
EOF
chmod +x "$FAKE_GH"

# A fresh scenario: a bare origin, a primary clone at $D/repo on main, worktrees in $D/wt.
new() {
  D="$T/$1"
  mkdir -p "$D/wt"
  git init -q --bare "$D/origin.git"
  git init -q "$D/repo"
  g symbolic-ref HEAD refs/heads/main
  g config user.name Test
  g config user.email test@example.com
  g config commit.gpgsign false
  g config "url.$D/origin.git.insteadOf" "$URL"
  g remote add origin "$URL"
  echo base > "$D/repo/README"
  g add README
  g commit -q -m base
  g push -q origin main 2>/dev/null
  : > "$D/prs"
  : > "$D/keep"
  : > "$D/machine.conf"
  ENVV="HEAVY_RUN_CONF=$D/machine.conf WORKTREE_GC_KEEP=$D/keep WORKTREE_GC_GH=$FAKE_GH FAKE_GH_PRS=$D/prs WORKTREE_GC_DU_CACHE=$D/du.tsv WORKTREE_GC_NOW=$LATER WORKTREE_GC_ROOTS= MACHINE_DISK_BUDGETS= WORKTREE_GC_HUMAN="
}
g() { git -C "$D/repo" "$@"; }
w() { dir=$1; shift; git -C "$D/wt/$dir" "$@"; }
add_wt() { # folder branch: a worktree on a new branch from main with one commit
  g worktree add -q -b "$2" "$D/wt/$1" main 2>/dev/null
  echo "$1" > "$D/wt/$1/$1.txt"
  w "$1" add "$1.txt"
  w "$1" commit -q -m "$1"
}
push_wt() { w "$1" push -q origin "$(w "$1" symbolic-ref --short HEAD)" 2>/dev/null; }
pr() { printf 'acme/widget %s %s %s\n' "$1" "$2" "${3:-0000}" >> "$D/prs"; } # branch state [sha]
head_of() { w "$1" rev-parse HEAD; }
gc() { # worktree-gc.sh arguments; sets RC, both streams in $D/out. Env for one call: RUN_ENV="X=1 Y=2"
  RC=0
  # shellcheck disable=SC2086  # lists of assignments
  env $ENVV ${RUN_ENV:-} "$SH" "$GC" "$@" > "$D/out" 2>&1 || RC=$?
  RUN_ENV=
}
out_has() { grep -qF -- "$1" "$D/out"; }
line_has() { grep -F -- "$1" "$D/out" | grep -qF -- "$2"; } # a line naming $1 also says $2
listed() { g worktree list --porcelain | grep -qxF "worktree $(cd "$1" 2>/dev/null && pwd -P || echo "$1")"; }
gone() { [ ! -e "$D/wt/$1" ] && ! g worktree list --porcelain | grep -q "/wt/$1\$"; }
branch_at() { g rev-parse -q --verify "refs/heads/$1" 2>/dev/null; }
state() { g worktree list --porcelain; g for-each-ref; ls -a "$D/wt"; for d in "$D"/wt/*; do git -C "$d" status --porcelain 2>/dev/null || true; done; }

echo "worktree-gc: usage"
new usage
gc
check "no roots: exit 4" '[ "$RC" -eq 4 ] && out_has "no roots"'
gc --root
check "--root without a folder: exit 4" '[ "$RC" -eq 4 ]'
gc --bogus
check "an unknown option: exit 4" '[ "$RC" -eq 4 ]'
gc --help
check "--help prints the manual" '[ "$RC" -eq 0 ] && out_has "check-add" && out_has "WORKTREE_GC_ROOTS" && ! out_has "harness:"'
echo "WORKTREE_GC_ROOTS='$D/wt'" > "$D/machine.conf"
gc
check "roots come from the machine config file" '[ "$RC" -eq 0 ] && out_has "dry run: would remove 0, kept 0"'

echo "worktree-gc: the rules, dry run then --apply"
new main
add_wt merged-clean b-mc; push_wt merged-clean; pr b-mc MERGED "$(head_of merged-clean)"
add_wt merged-dirty b-md; push_wt merged-dirty; pr b-md MERGED "$(head_of merged-dirty)"
MD_HEAD=$(head_of merged-dirty)
echo scratch > "$D/wt/merged-dirty/notes.txt"
echo changed >> "$D/wt/merged-dirty/README"
add_wt merged-extra b-me; push_wt merged-extra; pr b-me MERGED "$(head_of merged-extra)"
echo more > "$D/wt/merged-extra/more.txt"
w merged-extra add more.txt
w merged-extra commit -q -m "after the merge"
EXTRA=$(head_of merged-extra)
g branch archive/wt-merged-extra main   # the name is taken: the archive goes to ...-2
add_wt reopened b-ro; push_wt reopened; pr b-ro OPEN; pr b-ro MERGED "$(head_of reopened)"
echo wip > "$D/wt/reopened/wip.txt"
add_wt kept b-k; push_wt kept; pr b-k MERGED "$(head_of kept)"
printf '# pinned by hand\n%s  # a comment\n\n' "$(cd "$D/wt/kept" && pwd -P)" > "$D/keep"
add_wt locked b-l; push_wt locked; pr b-l MERGED "$(head_of locked)"
g worktree lock "$D/wt/locked"
add_wt busy b-b; push_wt busy; pr b-b MERGED "$(head_of busy)"
python3 -c 'import time; time.sleep(600)' "$D/wt/busy" &
BUSY=$!
add_wt bus b-bus; push_wt bus   # the busy process names .../busy, which starts with this path
add_wt clean-pushed b-cp; push_wt clean-pushed
add_wt dirty-nopr b-dn; push_wt dirty-nopr
echo wip > "$D/wt/dirty-nopr/wip.txt"
add_wt unpushed b-up
g worktree add -q --detach "$D/wt/detached" main 2>/dev/null
mkdir "$D/wt/plain"
ln -s "$D/wt/merged-clean" "$D/wt/link"
before=$(state)
gc --root "$D/wt" --root "$D"
check "dry run: exit 0" '[ "$RC" -eq 0 ]'
check "dry run: merged and clean would go" 'line_has "would remove: $D/wt/merged-clean " "(pull request merged, idle 99h)"'
check "dry run: merged and dirty would go, its files archived" 'line_has "would remove: $D/wt/merged-dirty " "would keep uncommitted files on archive/wt-merged-dirty"'
check "dry run: merged with later commits would go, archived" 'line_has "would remove: $D/wt/merged-extra " "commits not in the merged pull request"'
check "an open pull request on the same branch keeps it" 'line_has "keep: $D/wt/reopened " "open pull request; uncommitted changes"'
check "the keep file keeps it (physical path, # comments)" 'line_has "keep: $D/wt/kept " "in the keep file"'
check "a locked worktree is kept" 'line_has "keep: $D/wt/locked " "(locked)"'
check "one a running process names is kept" 'line_has "keep: $D/wt/busy " "in use"'
check "a process naming a longer path does not make it in use" 'line_has "would remove: $D/wt/bus " "clean and pushed, idle 99h"'
check "clean, pushed and idle: CLEAN would remove it" 'line_has "would remove: $D/wt/clean-pushed " "clean and pushed, idle 99h"'
check "uncommitted changes, no pull request, unchanged 3 days: SCRATCH would remove it" 'line_has "would remove: $D/wt/dirty-nopr " "no pull request, unchanged 99h; would keep its work on archive/wt-dirty-nopr"'
check "a commit on no remote branch, no pull request: SCRATCH" 'line_has "would remove: $D/wt/unpushed " "no pull request, unchanged"'
check "a detached worktree at a pushed commit: CLEAN" 'line_has "would remove: $D/wt/detached " "clean and pushed"'
check "the primary checkout is kept" 'line_has "keep: $D/repo " "primary checkout"'
check "a folder that is no git checkout, and a link, are not mentioned" '! out_has "$D/wt/plain" && ! out_has "$D/wt/link" && ! out_has "$D/origin.git"'
check "the summary counts" 'out_has "dry run: would remove 8, kept 5, archive branches would delete 0"'
check "dry run changed nothing" '[ "$(state)" = "$before" ]'
check "the busy process is still running" 'kill -0 "$BUSY"'

RUN_ENV="WORKTREE_GC_NOW=$((NOWS + 50 * 3600))" gc --root "$D/wt"
check "SCRATCH waits three days: at 50 hours both are kept" 'line_has "keep: $D/wt/dirty-nopr " "no pull request, uncommitted changes, unchanged 49h < 3d" && line_has "keep: $D/wt/unpushed " "HEAD is on no remote branch, unchanged 49h < 3d"'
RUN_ENV="WORKTREE_GC_SCRATCH_DAYS=0" gc --root "$D/wt"
check "WORKTREE_GC_SCRATCH_DAYS=0 turns SCRATCH off" 'line_has "keep: $D/wt/dirty-nopr " "(uncommitted changes)" && line_has "keep: $D/wt/unpushed " "(HEAD is on no remote branch)"'
RUN_ENV="FAKE_GH_FAIL=1" gc --root "$D/wt"
check "gh cannot say whether a pull request exists: SCRATCH is skipped" 'line_has "keep: $D/wt/dirty-nopr " "(uncommitted changes)"'
UP_HEAD=$(w unpushed rev-parse HEAD)
DN_HEAD=$(w dirty-nopr rev-parse HEAD)
check "those dry runs changed nothing" '[ "$(state)" = "$before" ]'

gc --apply --root "$D/wt" --root "$D"
check "--apply: exit 0, summary" '[ "$RC" -eq 0 ] && out_has "removed 8, kept 5, archive branches deleted 0"'
check "SCRATCH: the dirty one is removed, its file kept on the archive, on its own head" 'gone dirty-nopr && [ "$(g show archive/wt-dirty-nopr:wip.txt)" = wip ] && [ "$(g rev-parse archive/wt-dirty-nopr^)" = "$DN_HEAD" ]'
check "SCRATCH: the unpushed one is removed, its commit kept on the archive" 'gone unpushed && [ "$(branch_at archive/wt-unpushed)" = "$UP_HEAD" ]'
check "merged and clean: removed, no archive branch" 'gone merged-clean && ! branch_at archive/wt-merged-clean'
check "merged and dirty: removed" 'gone merged-dirty && line_has "removed: $D/wt/merged-dirty " "kept uncommitted files on archive/wt-merged-dirty"'
check "the archive holds the new file and the change" '[ "$(g show archive/wt-merged-dirty:notes.txt)" = scratch ] && g show archive/wt-merged-dirty:README | grep -qx changed'
check "the archive commit sits on the merged head" '[ "$(g rev-parse archive/wt-merged-dirty^)" = "$MD_HEAD" ]'
check "merged with later commits: removed, archived on the free name" 'gone merged-extra && [ "$(branch_at archive/wt-merged-extra-2)" = "$EXTRA" ] && [ "$(branch_at archive/wt-merged-extra)" = "$(g rev-parse main)" ]'
check "clean and pushed: removed" 'gone clean-pushed && gone detached && gone bus'
check "the kept ones are all there" '(for k in reopened kept locked busy; do [ -d "$D/wt/$k" ] || exit 1; done)'
check "the kept ones are untouched" '[ -f "$D/wt/reopened/wip.txt" ] && [ "$(w reopened symbolic-ref --short HEAD)" = b-ro ]'
check "the branches of removed worktrees stay" 'branch_at b-mc > /dev/null && branch_at b-md > /dev/null'
check "the symbolic link is untouched" '[ -L "$D/wt/link" ]'
gc --apply --root "$D/wt"
check "a second pass removes nothing" 'out_has "removed 0, kept 4"'
kill "$BUSY" 2>/dev/null || true
wait "$BUSY" 2>/dev/null || true
check "the busy process is gone" '! ps -p "$BUSY" > /dev/null 2>&1'
BUSY=

echo "worktree-gc: idle time"
new idle
add_wt fresh b-f; push_wt fresh; pr b-f MERGED "$(head_of fresh)"
echo wip > "$D/wt/fresh/wip.txt"
RUN_ENV="WORKTREE_GC_NOW=$NOWS"
gc --apply --root "$D/wt"
check "merged but not idle: kept" 'line_has "keep: $D/wt/fresh " "pull request merged, idle 0h < 2h" && [ -d "$D/wt/fresh" ]'
RUN_ENV="WORKTREE_GC_NOW=$((NOWS + 3 * 3600)) WORKTREE_GC_MERGED_HOURS=5"
gc --apply --root "$D/wt"
check "WORKTREE_GC_MERGED_HOURS: 2h < 5h, kept" 'line_has "$D/wt/fresh " "idle 2h < 5h" && [ -d "$D/wt/fresh" ]'
RUN_ENV="WORKTREE_GC_NOW=$((NOWS + 3 * 3600))"
gc --apply --root "$D/wt"
check "idle 2h: removed" 'gone fresh && out_has "removed 1"'
new gcd
add_wt rested b-r; push_wt rested
# `git gc` in the primary checkout rewrites each worktree's reflog file: the file's time is
# then the time of the gc, while its last entry is still the last move of HEAD.
python3 -c 'import os, sys; os.utime(sys.argv[1], (int(sys.argv[2]),) * 2)' \
  "$(w rested rev-parse --absolute-git-dir)/logs/HEAD" "$((NOWS + 29 * 3600))"
RUN_ENV="WORKTREE_GC_NOW=$((NOWS + 30 * 3600))"
gc --root "$D/wt"
check "a reflog file rewritten an hour ago (git gc) does not reset the idle time" 'line_has "would remove: $D/wt/rested " "clean and pushed, idle 29h"'

echo "worktree-gc: without gh"
new nogh
add_wt merged b-m; push_wt merged; pr b-m MERGED "$(head_of merged)"
echo wip > "$D/wt/merged/wip.txt"
add_wt clean b-c; push_wt clean
RUN_ENV="WORKTREE_GC_GH=$T/no-such-gh"
gc --apply --root "$D/wt"
check "no gh: one note, MERGED skipped, the rest runs" '[ "$RC" -eq 0 ] && [ "$(grep -c "gh not found" "$D/out")" -eq 1 ] && [ -d "$D/wt/merged" ] && gone clean'
RUN_ENV="FAKE_GH_FAIL=1"
gc --apply --root "$D/wt"
check "gh failing: a note, the worktree kept" '[ "$RC" -eq 0 ] && out_has "note: gh failed for $D/wt/merged" && [ -d "$D/wt/merged" ]'
gc --apply --root "$D/wt"
check "gh back: removed" 'gone merged'
new plain
g remote set-url origin "$D/origin.git"
add_wt merged b-m; push_wt merged; pr b-m MERGED "$(head_of merged)"
echo wip > "$D/wt/merged/wip.txt"
gc --apply --root "$D/wt"
check "an origin not on GitHub: gh not asked, no note, kept" '[ ! -e "$D/prs.calls" ] && ! out_has note && line_has "keep: $D/wt/merged " "uncommitted changes"'

echo "worktree-gc: archive branches expire"
new expire
OLD=$(GIT_COMMITTER_DATE="$((NOWS - 40 * 86400)) +0000" git -C "$D/repo" commit-tree "main^{tree}" -p main -m old)
g branch archive/wt-old "$OLD"
g branch archive/other "$OLD"
g branch old-feature "$OLD"
g branch archive/wt-new main
RUN_ENV="WORKTREE_GC_NOW=$NOWS"
gc --root "$D"
check "dry run: the old archive would go, nothing is deleted" 'line_has "would delete: archive/wt-old " "40 days" && branch_at archive/wt-old > /dev/null && out_has "archive branches would delete 1"'
RUN_ENV="WORKTREE_GC_NOW=$NOWS WORKTREE_GC_ARCHIVE_DAYS=50"
gc --apply --root "$D"
check "WORKTREE_GC_ARCHIVE_DAYS=50 keeps a 40-day archive" 'branch_at archive/wt-old > /dev/null && out_has "deleted 0"'
RUN_ENV="WORKTREE_GC_NOW=$NOWS"
gc --apply --root "$D"
check "--apply deletes only archive/wt-* branches past the age" '! branch_at archive/wt-old && branch_at archive/wt-new > /dev/null && branch_at archive/other > /dev/null && branch_at old-feature > /dev/null && out_has "archive branches deleted 1"'

echo "worktree-gc: check-add"
new budget
add_wt finished b-d; push_wt finished; pr b-d MERGED "$(head_of finished)"
echo wip > "$D/wt/finished/wip.txt"
add_wt open b-o; push_wt open; pr b-o OPEN
ca() { RUN_ENV="WORKTREE_GC_NOW=$NOWS ${CA_ENV:-}"; CA_ENV=; gc check-add; }
ca
check "no budgets: allowed, quietly" '[ "$RC" -eq 0 ] && [ ! -s "$D/out" ]'
printf "MACHINE_DISK_BUDGETS='\n  # the worktrees\n  %s 1\n  %s/missing 1\n'\n" "$D/wt" "$D" > "$D/machine.conf"
printf '%s\t%s\t%s\n' "$NOWS" 1000 "$D/wt" > "$D/du.tsv"
ca
check "a cached size under budget: allowed, du not run" '[ "$RC" -eq 0 ] && [ ! -s "$D/out" ] && [ "$(cut -f2 "$D/du.tsv")" = 1000 ]'
printf '%s\t%s\t%s\n' "$NOWS" 5000000000 "$D/wt" > "$D/du.tsv"
ca
check "over budget: exit 3" '[ "$RC" -eq 3 ] && out_has "$D/wt holds 5.0G, over its 1G budget"'
check "the refusal lists the merged worktree there, and its leftovers" 'line_has "  $D/wt/finished " "branch b-d" && line_has "$D/wt/finished " "keeps uncommitted files"'
check "but not one whose pull request is open" '! out_has "$D/wt/open"'
check "the refusal gives the fix and the override" 'out_has "git worktree remove PATH" && out_has "--apply --root FOLDER" && out_has "WORKTREE_GC_HUMAN=1"'
CA_ENV=WORKTREE_GC_HUMAN=1
ca
check "WORKTREE_GC_HUMAN=1: allowed" '[ "$RC" -eq 0 ] && [ ! -s "$D/out" ]'
printf '%s\t%s\t%s\n' "$((NOWS - 1200))" 5000000000 "$D/wt" > "$D/du.tsv"
ca
check "an over-budget size 20 minutes old is measured again: allowed" '[ "$RC" -eq 0 ] && [ "$(cut -f1 "$D/du.tsv")" = "$NOWS" ] && [ "$(cut -f2 "$D/du.tsv")" -lt 1000000000 ]'
: > "$D/du.tsv"
printf "MACHINE_DISK_BUDGETS='%s 0.000001'\n" "$D/wt" > "$D/machine.conf"
ca
check "no cache: du measures, over a tiny budget: exit 3, size cached" '[ "$RC" -eq 3 ] && [ "$(cut -f3 "$D/du.tsv")" = "$D/wt" ]'
mkdir "$D/data"
printf "MACHINE_DISK_BUDGETS='%s 1\n%s 1'\n" "$D/wt" "$D/data" > "$D/machine.conf"
printf '%s\t%s\t%s\n%s\t%s\t%s\n' "$NOWS" 1000 "$D/wt" "$NOWS" 5000000000 "$D/data" > "$D/du.tsv"
ca
check "a budget folder with no git checkout, over its budget: allowed" '[ "$RC" -eq 0 ] && [ ! -s "$D/out" ]'
printf "MACHINE_DISK_BUDGETS='%s 1'\n" "$D/repo" > "$D/machine.conf"
printf '%s\t%s\t%s\n' "$NOWS" 5000000000 "$D/repo" > "$D/du.tsv"
ca
check "a budget on a checkout itself, over: exit 3" '[ "$RC" -eq 3 ] && out_has "$D/repo holds 5.0G, over its 1G budget"'

echo "worktree-add-hook:"
printf "MACHINE_DISK_BUDGETS='%s 1'\n" "$D/wt" > "$D/machine.conf"
printf '%s\t%s\t%s\n' "$NOWS" 5000000000 "$D/wt" > "$D/du.tsv"
hook_json() { # command [, tool name]
  python3 -c 'import json, sys
print(json.dumps({"session_id": "s", "hook_event_name": "PreToolUse", "cwd": "/",
    "tool_name": sys.argv[2] if len(sys.argv) > 2 else "Bash", "tool_input": {"command": sys.argv[1]}}))' "$@"
}
hook() { hook_json "$@" > "$D/in"; hook_raw; }
hook_raw() {
  RC=0
  # shellcheck disable=SC2086
  env $ENVV WORKTREE_GC_NOW="$NOWS" "$SH" "$HOOK" < "$D/in" > "$D/out" 2> "$D/err" || RC=$?
}
quiet() { [ "$RC" -eq 0 ] && [ ! -s "$D/out" ] && [ ! -s "$D/err" ]; }
hook "git worktree add ../x -b x"
check "git worktree add over budget: refused, exit 2, the reason on stderr" '[ "$RC" -eq 2 ] && [ ! -s "$D/out" ] && grep -qF "over its 1G budget" "$D/err" && grep -qF "$D/wt/finished" "$D/err"'
hook "cd /tmp && git -C \"$D/repo\" worktree add \"$D/wt/new\" -b new"
check "with -C, after cd: refused" '[ "$RC" -eq 2 ]'
hook "git -c core.hooksPath=/dev/null --no-pager worktree   add x"
check "with other global options: refused" '[ "$RC" -eq 2 ]'
hook "$(printf 'echo start\nsudo git worktree add x')"
check "on a later line, after sudo: refused" '[ "$RC" -eq 2 ]'
hook "WORKTREE_GC_HUMAN=1 git worktree add x"
check "the human override in the command: allowed" 'quiet'
hook "git worktree list && git worktree remove x && git worktree prune"
check "other worktree commands: allowed" 'quiet'
hook "git commit -m 'git worktree add later; then git worktree add'"
check "the words in a quoted message: allowed" 'quiet'
hook "git worktree add x" Write
check "another tool: not looked at" 'quiet'
printf 'this is not JSON' > "$D/in"
hook_raw
check "input that is not JSON: fails open" 'quiet'
printf '%s\t%s\t%s\n' "$NOWS" 1000 "$D/wt" > "$D/du.tsv"
hook "git worktree add x"
check "under budget: allowed" 'quiet'
RC=0
"$SH" "$HOOK" --help > "$D/out" 2>&1 < /dev/null || RC=$?
check "--help" '[ "$RC" -eq 0 ] && grep -q "PreToolUse" "$D/out"'

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
