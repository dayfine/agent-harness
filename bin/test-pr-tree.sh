#!/bin/sh
# Smoke test of dev/lib/pr-tree.sh with a fake gh that serves fixture JSON: the
# entry point, the config file and the whole output, text and --json. The tree,
# the queue and the reports are tested one by one in dev/lib/pr_tree_test.py.
# Run with: sh bin/test-pr-tree.sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TREE="$SCRIPT_DIR/../dev/lib/pr-tree.sh"
PASS=0
FAIL=0
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
export PYTHONDONTWRITEBYTECODE=1

# Fake gh: `pr list --repo R` prints $FIX/<R with / as _>.json; `repo view`
# answers the default branch (main) or, with no repo, the current one.
mkdir -p "$T/bin"
cat > "$T/bin/gh" <<'GH'
#!/bin/sh
case "$1 $2" in
  "pr list")
    while [ $# -gt 0 ]; do [ "$1" = --repo ] && repo=$2; shift; done
    cat "$FIX/$(printf '%s' "$repo" | tr / _).json" ;;
  "repo view")
    case "$*" in
      *defaultBranchRef*) echo main ;;
      *nameWithOwner*) echo me/proj ;;
    esac ;;
  *) echo "fake gh: unexpected $*" >&2; exit 1 ;;
esac
GH
chmod +x "$T/bin/gh"

# pr NUMBER TITLE HEAD BASE OWNER [DECISION [LATEST_STATE]] -> one PR object.
pr() {
  _latest=""; [ -n "${7:-}" ] && _latest="{\"state\": \"$7\"}"
  printf '{"number": %s, "title": "%s", "headRefName": "%s", "baseRefName": "%s", "isDraft": false, "reviewDecision": "%s", "latestReviews": [%s], "url": "https://example.invalid/%s", "headRepositoryOwner": {"login": "%s"}}' \
    "$1" "$2" "$3" "$4" "${6:-}" "$_latest" "$1" "$5"
}
# fixture CASE REPO PR... -> writes the JSON list gh returns for REPO.
fixture() {
  _case=$1; _repo=$2; shift 2
  mkdir -p "$T/$_case"
  { printf '['; _sep=""; for _p in "$@"; do printf '%s%s' "$_sep" "$_p"; _sep=", "; done; printf ']\n'; } \
    > "$T/$_case/$(printf '%s' "$_repo" | tr / _).json"
}

# check LABEL CASE EXPECTED_FILE ARGS... -> runs pr-tree.sh in $T/CASE.
check() {
  label=$1; case_=$2; want=$3; shift 3
  set +e
  (cd "$T/$case_" && FIX="$T/$case_" PATH="$T/bin:$PATH" sh "$TREE" "$@") > "$T/out" 2>&1
  rc=$?
  set -e
  if [ "$rc" = 0 ] && cmp -s "$want" "$T/out"; then
    echo "  PASS: $label"; PASS=$((PASS + 1))
  else
    echo "  FAIL: $label (rc $rc)"; diff "$want" "$T/out" | sed 's/^/    /' || true; FAIL=$((FAIL + 1))
  fi
}

# --- Fixtures ---

# Two roots on main, one with a child and one upstream twin; an upstream-only
# PR; another owner's upstream PR (dropped); an excluded PR; a send order.
fixture roots me/proj \
  "$(pr 12 "Zed on X" z x me)" "$(pr 11 "Why" y main me)" "$(pr 10 "Ex" x main me)" \
  "$(pr 13 "Excluded" q main me)" "$(pr 14 "Also ready" v main me)"
fixture roots org/proj \
  "$(pr 100 "Ex" x main me "" APPROVED)" "$(pr 101 "Upstream only" w main me CHANGES_REQUESTED)" \
  "$(pr 102 "Not ours" x main other)"
cat > "$T/roots/pr-tree.json" <<'JSON'
{"fork": "me/proj", "upstream": "org/proj", "limit": 2, "order": [14, 11], "exclude": [13]}
JSON

# --- Expected output (captured from the heredoc version of pr-tree.sh) ---

cat > "$T/want-roots" <<'EOF'
## PR tree (me/proj → org/proj)

```
main
├── #10 ⇄ U#100 (approved)  Ex
│   └── #12  Zed on X
├── #11  Why
├── #13  Excluded
├── #14  Also ready
└── U#101 (changes requested)  Upstream only
```

## Queue

**Review now** (open upstream: 2 of 2):
- #10 ⇄ U#100 (approved)  Ex
- U#101 (changes requested)  Upstream only

**Send next** (0 free slots):
- none (no free slot)

**After that** (parents merged, waiting for a slot):
- #14  Also ready
- #11  Why
EOF

cat > "$T/want-json" <<'EOF'
{
  "tree": [
    "main",
    "├── #10 ⇄ U#100 (approved)  Ex",
    "│   └── #12  Zed on X",
    "├── #11  Why",
    "├── #13  Excluded",
    "├── #14  Also ready",
    "└── U#101 (changes requested)  Upstream only"
  ],
  "review_now": [
    "#10 ⇄ U#100 (approved)  Ex",
    "U#101 (changes requested)  Upstream only"
  ],
  "send_next": [],
  "after_that": [
    "#14  Also ready",
    "#11  Why"
  ],
  "free_slots": 0
}
EOF

echo "pr-tree:"
check "two roots, upstream twin, order and exclude" roots "$T/want-roots" --config pr-tree.json
check "--json" roots "$T/want-json" --config pr-tree.json --json

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
