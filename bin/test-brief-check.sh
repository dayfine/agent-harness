#!/bin/sh
# Tests for dev/lib/brief-check.sh and dev/ramp-up-brief-template.md. Every
# brief lives in a temp dir. A valid brief here is the template with each
# placeholder filled, so the template and the check are tested together.
# Needs python3.
# Run with: sh bin/test-brief-check.sh    (TEST_SH=dash to run the script under dash)
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BC="$SCRIPT_DIR/../dev/lib/brief-check.sh"
TEMPLATE="$SCRIPT_DIR/../dev/ramp-up-brief-template.md"
SH=${TEST_SH:-sh}
PASS=0
FAIL=0
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
RUN_ENV=
TAB=$(printf '\t')

ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { # label, shell condition
  if eval "$2"; then ok "$1"; else bad "$1 [$2]"; fi
}

# A fresh scenario: an empty project folder $W with its briefs in $D.
new() {
  W="$T/$1"
  D="$W/dev/briefs"
  mkdir -p "$W"
}

bc() { # brief-check.sh arguments; sets RC, both streams in $W/out. Env for one call: RUN_ENV="X=1"
  RC=0
  # shellcheck disable=SC2086
  (cd "$W" && env SCARCE_RUN_CONF= SCARCE_BRIEF_DIR= ${RUN_ENV:-} "$SH" "$BC" "$@") > "$W/out" 2>&1 < /dev/null || RC=$?
  RUN_ENV=
}

edit() { # class, sed arguments: rewrites $D/class.md
  f="$D/$1.md"
  shift
  sed "$@" "$f" > "$f.tmp"
  mv "$f.tmp" "$f"
}

brief() { # class, globs [, status]: the template with every placeholder filled
  bc new "$1" --targets "$2" --resource bench-1
  edit "$1" -e 's/<higher or lower>/lower/' -e '/^- None:/d' -e 's/<[^<>]*>/9 of 10 on the bench/g' \
    -e "s/^status: draft/status: ${3:-checked}/"
}

out_has() { grep -q -- "$1" "$W/out"; }
problems() { grep -c -v '^brief-check:' "$W/out" || true; }

echo "brief-check: usage"
new usage
bc
check "no command: exit 4 with the usage line" '[ "$RC" -eq 4 ] && out_has "usage: brief-check.sh check"'
bc review
check "unknown command: exit 4" '[ "$RC" -eq 4 ]'
bc check --colour red
check "unknown option: exit 4" '[ "$RC" -eq 4 ] && out_has "unknown option: --colour"'
bc covers
check "covers with no target: exit 4" '[ "$RC" -eq 4 ]'
bc --help
check "--help prints the header" '[ "$RC" -eq 0 ] && out_has "Predicts above:" && out_has "Exit: 0"'
bc check
check "no briefs folder: nothing to check, exit 0" '[ "$RC" -eq 0 ] && out_has "no brief in dev/briefs"'
check "the template is under 80 lines" '[ "$(wc -l < "$TEMPLATE")" -lt 80 ]'

echo "brief-check: new"
new new
bc new alpha-walk --targets 'alpha-walk-*, alpha-run-?' --resource bench-1
check "new writes dev/briefs/<class>.md and prints the path" '[ "$RC" -eq 0 ] && out_has "^dev/briefs/alpha-walk.md$" && [ -f "$D/alpha-walk.md" ]'
check "new fills the front matter as a draft" 'grep -q "^class: alpha-walk$" "$D/alpha-walk.md" && grep -q "^targets: alpha-walk-\*, alpha-run-?$" "$D/alpha-walk.md" && grep -q "^resource: bench-1$" "$D/alpha-walk.md" && grep -q "^status: draft$" "$D/alpha-walk.md"'
check "the copy is no template and carries its class in the title" '! grep -q "^harness:" "$D/alpha-walk.md" && grep -q "^# Ramp-up brief: alpha-walk$" "$D/alpha-walk.md"'
bc check
check "a new brief is a draft that parses: warnings, exit 0" '[ "$RC" -eq 0 ] && out_has "warning: section 1: .Cost per run:. still holds the template.s placeholder text" && out_has "0 problem(s), 18 warning(s)"'
echo "mine" >> "$D/alpha-walk.md"
bc new alpha-walk --targets 'other-*' --resource bench-2
check "new refuses to overwrite: exit 1, file kept" '[ "$RC" -eq 1 ] && out_has "alpha-walk.md exists" && grep -q "^mine$" "$D/alpha-walk.md" && grep -q "^resource: bench-1$" "$D/alpha-walk.md"'
bc new Alpha_Walk --targets 'a-*' --resource bench-1
check "a class that is not kebab-case: exit 4" '[ "$RC" -eq 4 ] && [ ! -f "$D/Alpha_Walk.md" ]'
bc new beta-backtest --resource bench-1
check "new without --targets: exit 4" '[ "$RC" -eq 4 ] && [ ! -f "$D/beta-backtest.md" ]'
bc new beta-backtest --targets 'beta-[ab]' --resource bench-1
check "a glob with brackets: exit 4" '[ "$RC" -eq 4 ]'
bc new beta-backtest --targets 'beta-*' --resource 'bench 1'
check "a resource of two words: exit 4" '[ "$RC" -eq 4 ]'
bc new beta-backtest --dir "$W/elsewhere" --targets 'beta-*' --resource bench-1
check "--dir names the folder" '[ "$RC" -eq 0 ] && [ -f "$W/elsewhere/beta-backtest.md" ]'
echo "SCARCE_BRIEF_DIR=plans/briefs" > "$W/conf"
RUN_ENV="SCARCE_RUN_CONF=$W/conf"
bc new beta-backtest --targets 'beta-*' --resource bench-1
check "SCARCE_BRIEF_DIR from the config names the folder, from the top folder" '[ "$RC" -eq 0 ] && [ -f "$W/plans/briefs/beta-backtest.md" ]'
RUN_ENV="SCARCE_RUN_CONF=$W/missing"
bc check
check "a config file that does not exist: exit 4" '[ "$RC" -eq 4 ]'

echo "brief-check: a valid brief"
new valid
brief alpha-walk 'alpha-walk-*'
bc check
check "the template with every placeholder filled passes as checked" '[ "$RC" -eq 0 ] && out_has "1 brief(s), 0 problem(s), 0 warning(s)" && [ "$(problems)" -eq 0 ]'
bc check "$D/alpha-walk.md"
check "check FILE reads that file" '[ "$RC" -eq 0 ] && out_has "1 brief(s), 0 problem(s)"'
cp "$TEMPLATE" "$D/ramp-up-brief-template.md"
bc check
check "a file tagged harness: template in the folder is skipped" '[ "$RC" -eq 0 ] && out_has "1 brief(s), 0 problem(s)"'
bc check "$D/ramp-up-brief-template.md"
check "the template named as FILE is not a brief: exit 1" '[ "$RC" -eq 1 ] && out_has "front matter: class:"'
edit alpha-walk -e 's/^- Cost per run: /**Cost per run:** /' -e 's/^  - Can test: /Can test: /'
bc check
check "a label in bold or without a list dash is read" '[ "$RC" -eq 0 ]'
edit alpha-walk -e '/^- Tier:/d'
bc check
check "a tier without a Tier: line is read" '[ "$RC" -eq 0 ]'
edit alpha-walk -e '/Can test:/d' -e '/Cannot test:/d' -e '/Predicts above:/d' -e 's/^## 3\./- None: the bench is the only place the firmware runs\
\
## 3./'
bc check
check "a None: line with a reason stands for the tiers" '[ "$RC" -eq 0 ]'
edit alpha-walk -e 's/^- None: .*/- None: <why there is no cheaper tier>/'
bc check
check "a None: line with the placeholder: exit 1" '[ "$RC" -eq 1 ] && out_has "section 2: .None:. still holds the template.s placeholder text"'

echo "brief-check: each missing part"
new parts
while IFS='|' read -r section label; do
  rm -rf "$D"
  brief alpha-walk 'alpha-walk-*'
  edit alpha-walk -e "/^ *- $label:/d"
  bc check
  check "section $section without '$label:': exit 1, named" '[ "$RC" -eq 1 ] && out_has "^dev/briefs/alpha-walk.md: section $section: .*no .$label:. line" && [ "$(problems)" -eq 1 ]'
done << EOF
1|Accepted when
1|Cost per run
1|Scarce resource
2|Can test
2|Cannot test
2|Predicts above
3|Readable state
3|Recorder
4|Demonstration
5|Graded number
5|Better is
6|Restore point
6|Replay cost
7|Budget
7|Stop
7|Escalate
EOF
for section in 1 2 3 4 5 6 7; do
  rm -rf "$D"
  brief alpha-walk 'alpha-walk-*'
  edit alpha-walk -e "/^## $section\\. /d"
  bc check
  check "without the heading of section $section: exit 1, named" '[ "$RC" -eq 1 ] && out_has "section $section: missing: add the heading .## $section\. "'
done
rm -rf "$D"
brief alpha-walk 'alpha-walk-*'
edit alpha-walk -e 's/^## 6\. Restore point/## 6. Budget and stops/'
bc check
check "a section with another title: exit 1" '[ "$RC" -eq 1 ] && out_has "section 6: the heading is .Budget and stops., expected .## 6. Restore point."'
rm -rf "$D"
brief alpha-walk 'alpha-walk-*'
edit alpha-walk -e 's/^## 4\. Ground truth/## X/' -e 's/^## 5\. Graded number/## 4. Ground truth/' -e 's/^## X/## 5. Graded number/'
bc check
check "sections out of order: exit 1" '[ "$RC" -eq 1 ] && out_has "alpha-walk.md: sections: out of order: found 1 2 3 5 4 6 7, expected 1 to 7 in order"'
rm -rf "$D"
brief alpha-walk 'alpha-walk-*'
edit alpha-walk -e '/^- Tier:/d' -e '/Can test:/d' -e '/Cannot test:/d' -e '/Predicts above:/d'
bc check
check "section 2 with no tier and no None: line: exit 1" '[ "$RC" -eq 1 ] && out_has "section 2: needs a tier"'
rm -rf "$D"
brief alpha-walk 'alpha-walk-*'
edit alpha-walk -e 's/^## 3\./- None: nothing cheaper\
\
## 3./'
bc check
check "section 2 with a tier and a None: line: exit 1" '[ "$RC" -eq 1 ] && out_has "section 2: has both a tier and a .None:. line"'
edit alpha-walk -e '/^- None:/d' -e 's/^## 3\./- Tier: replay of a recorded run\
  - Can test: the reader on real frames\
\
## 3./'
bc check
check "a second tier that lacks two lines: both named" '[ "$RC" -eq 1 ] && out_has "section 2: tier 2 has no .Cannot test:. line" && out_has "section 2: tier 2 has no .Predicts above:. line" && [ "$(problems)" -eq 2 ]'

echo "brief-check: placeholder text"
new placeholder
brief alpha-walk 'alpha-walk-*'
edit alpha-walk -e 's/^- Budget: .*/- Budget: <runs or hours>/'
bc check
check "the template's placeholder: exit 1" '[ "$RC" -eq 1 ] && out_has "section 7: .Budget:. still holds the template.s placeholder text"'
edit alpha-walk -e 's/^- Budget: .*/- Budget: 20 runs or <runs or hours>/'
bc check
check "the template's placeholder inside other text: exit 1" '[ "$RC" -eq 1 ] && out_has "section 7: .Budget:. still holds"'
edit alpha-walk -e 's/^- Budget: .*/- Budget: <to be decided>/'
bc check
check "a line that is only another <...>: exit 1" '[ "$RC" -eq 1 ] && out_has "section 7: .Budget:. still holds"'
edit alpha-walk -e 's/^- Budget: .*/- Budget: 20 runs, logs in runs\/<launch id>.log/'
bc check
check "real text that holds a <word> passes" '[ "$RC" -eq 0 ]'
edit alpha-walk -e 's/^- Budget: .*/- Budget: TODO ask/'
bc check
check "a TODO: exit 1" '[ "$RC" -eq 1 ] && out_has "section 7: .Budget:. holds a TODO"'
edit alpha-walk -e 's/^- Budget: .*/- Budget:   /'
bc check
check "an empty line: exit 1" '[ "$RC" -eq 1 ] && out_has "section 7: .Budget:. is empty"'
edit alpha-walk -e 's/^- Budget: .*/- Budget: 20 runs/' -e 's/^- Better is: .*/- Better is: closer/'
bc check
check "Better is: takes higher or lower only" '[ "$RC" -eq 1 ] && out_has "section 5: .Better is:. must say higher or lower"'
edit alpha-walk -e 's/^- Better is: .*/- Better is: Higher (more steps done)/'
bc check
check "Better is: Higher with a remark passes" '[ "$RC" -eq 0 ]'

echo "brief-check: front matter"
new front
brief alpha-walk 'alpha-walk-*'
edit alpha-walk -e '1,6d'
bc check
check "no front matter: exit 1" '[ "$RC" -eq 1 ] && out_has "alpha-walk.md: front matter: missing"'
rm -rf "$D"
brief alpha-walk 'alpha-walk-*'
edit alpha-walk -e '6d'
bc check
check "front matter that is not closed: exit 1" '[ "$RC" -eq 1 ] && out_has "front matter: missing"'
for key in class targets resource status; do
  rm -rf "$D"
  brief alpha-walk 'alpha-walk-*'
  edit alpha-walk -e "/^$key:/d"
  bc check
  check "without the key $key: exit 1" '[ "$RC" -eq 1 ] && out_has "front matter: $key: is missing or empty"'
done
rm -rf "$D"
brief alpha-walk 'alpha-walk-*'
edit alpha-walk -e 's/^class: .*/class: Alpha Walk/'
bc check
check "a class that is not kebab-case: exit 1" '[ "$RC" -eq 1 ] && out_has "front matter: class: .Alpha Walk. is not a kebab-case name"'
edit alpha-walk -e 's/^class: .*/class: alpha-run/'
bc check
check "a class that differs from the file name: exit 1" '[ "$RC" -eq 1 ] && out_has "front matter: class: .alpha-run. does not match the file name"'
edit alpha-walk -e 's/^class: .*/class: alpha-walk/' -e 's/^status: .*/status: done/'
bc check
check "a status that is not draft or checked: exit 1" '[ "$RC" -eq 1 ] && out_has "front matter: status: .done. must be draft or checked"'
edit alpha-walk -e 's/^status: .*/status: checked/' -e 's/^targets: .*/targets: alpha-walk-*, alpha run/'
bc check
check "a target glob with a blank: exit 1" '[ "$RC" -eq 1 ] && out_has "front matter: targets: .alpha run. is not a glob"'
edit alpha-walk -e 's/^targets: .*/targets: <glob>, <glob>/'
bc check
check "the template's targets: exit 1" '[ "$RC" -eq 1 ] && out_has "front matter: targets: .<glob>. is not a glob"'
edit alpha-walk -e 's/^targets: .*/targets: alpha-walk-*/' -e 's/^resource: .*/resource: the bench/'
bc check
check "a resource of two words: exit 1" '[ "$RC" -eq 1 ] && out_has "front matter: resource: .the bench. must be one word"'
bc check "$D/none.md"
check "a FILE that does not exist: exit 1" '[ "$RC" -eq 1 ] && out_has "none.md: file: cannot be read"'

echo "brief-check: draft and checked"
new draft
brief alpha-walk 'alpha-walk-*' draft
bc check
check "a complete draft: exit 0, told to set status: checked" '[ "$RC" -eq 0 ] && out_has "alpha-walk.md: note: every check passes: set status: checked"'
edit alpha-walk -e '/^- Recorder:/d' -e '/^## 6\. /d'
bc check
check "a draft that lacks parts: warnings, exit 0" '[ "$RC" -eq 0 ] && out_has "warning: section 3: no .Recorder:. line" && out_has "warning: section 6: missing" && out_has "0 problem(s), 2 warning(s)"'
edit alpha-walk -e 's/^status: draft/status: checked/'
bc check
check "the same brief as checked: problems, exit 1" '[ "$RC" -eq 1 ] && out_has "alpha-walk.md: section 3: no .Recorder:. line" && ! out_has "warning:" && out_has "2 problem(s), 0 warning(s)"'
edit alpha-walk -e 's/^status: checked/status: draft/' -e 's/^resource: .*/resource:/'
bc check
check "a draft with bad front matter: exit 1" '[ "$RC" -eq 1 ] && out_has "front matter: resource: is missing or empty"'

echo "brief-check: covers"
new covers
brief alpha-walk 'alpha-walk-*, alpha-run-?'
brief beta-backtest 'beta-backtest-*' draft
bc covers alpha-walk-7
check "a checked brief covers a target its glob matches: target, class, path" '[ "$RC" -eq 0 ] && [ "$(cat "$W/out")" = "$(printf "alpha-walk-7\talpha-walk\tdev/briefs/alpha-walk.md")" ]'
bc covers alpha-run-3
check "the second glob and ? match" '[ "$RC" -eq 0 ] && out_has "^alpha-run-3${TAB}alpha-walk${TAB}"'
bc covers alpha-run-12
check "? is one character: no brief, exit 1 with one line" '[ "$RC" -eq 1 ] && out_has "^brief-check: no checked brief covers alpha-run-12 in dev/briefs$" && [ "$(wc -l < "$W/out")" -eq 1 ]'
bc covers Alpha-Walk-7
check "a glob matches by case" '[ "$RC" -eq 1 ]'
bc covers beta-backtest-1
check "a draft does not cover, and is named" '[ "$RC" -eq 1 ] && out_has "no checked brief covers beta-backtest-1 in dev/briefs (dev/briefs/beta-backtest.md matches but is a draft)"'
bc covers alpha-walk-1 beta-backtest-1 alpha-run-2
check "several targets: one line each, exit 1 when one has no brief" '[ "$RC" -eq 1 ] && out_has "^alpha-walk-1${TAB}alpha-walk${TAB}" && out_has "^alpha-run-2${TAB}alpha-walk${TAB}" && out_has "covers beta-backtest-1 " && [ "$(wc -l < "$W/out")" -eq 3 ]'
edit beta-backtest -e 's/^status: draft/status: checked/' -e '/^- Demonstration:/d'
bc covers beta-backtest-1
check "status: checked on a brief that fails its check does not cover" '[ "$RC" -eq 1 ] && out_has "beta-backtest.md matches but fails its check"'
bc covers --dir "$W/nowhere" alpha-walk-7
check "a folder that does not exist covers nothing" '[ "$RC" -eq 1 ]'
bc covers --dir "$D" alpha-walk-7
check "covers --dir" '[ "$RC" -eq 0 ] && out_has "^alpha-walk-7${TAB}alpha-walk${TAB}"'

echo "brief-check: overlap"
new overlap
brief alpha-walk 'alpha-walk-*'
brief beta-backtest 'beta-backtest-*'
bc check
check "briefs with separate targets: no problem" '[ "$RC" -eq 0 ] && out_has "2 brief(s), 0 problem(s)"'
brief alpha-all 'gamma-*, alpha-*'
bc check
check "a wider glob in a second brief: exit 1, both files named" '[ "$RC" -eq 1 ] && out_has "^dev/briefs/alpha-walk.md: front matter: targets: .alpha-walk-\*. overlaps .alpha-\*. in dev/briefs/alpha-all.md: one target, one brief$" && [ "$(problems)" -eq 1 ]'
bc covers alpha-walk-1
check "covers takes the first brief by file name" '[ "$RC" -eq 0 ] && out_has "^alpha-walk-1${TAB}alpha-all${TAB}"'
edit alpha-all -e 's/^targets: .*/targets: *-walk-night/'
bc check
check "globs that meet without one holding the other: exit 1" '[ "$RC" -eq 1 ] && out_has "overlaps .\*-walk-night."'
edit alpha-all -e 's/^targets: .*/targets: alpha-wal?-1/' -e 's/^status: .*/status: draft/'
bc check
check "a draft that overlaps is a problem too" '[ "$RC" -eq 1 ] && out_has "overlaps .alpha-wal?-1."'
edit alpha-all -e 's/^targets: .*/targets: alpha-walk, alpha-wal?/'
bc check
check "globs one character short of meeting: no problem" '[ "$RC" -eq 0 ]'

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
