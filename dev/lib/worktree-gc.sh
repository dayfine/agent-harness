#!/bin/sh
# worktree-gc.sh: remove finished git worktrees, and say no to a new one while the disk is over
# its budget. Rule: .agents/rules/machine-resources.md, "Worktrees".
#
#   worktree-gc.sh [--apply] [--root DIR]...
#       Look at every git worktree directly under each root and print one line per decision.
#       A dry run by default: --apply removes and deletes. Never touched: a path in the keep
#       file, a locked worktree, one whose path is on a running process's command line (ps),
#       and a primary checkout. Three rules remove a worktree, always through
#       `git worktree remove --force`:
#       MERGED  its branch has a merged pull request on its GitHub origin and no open one, and
#               it has been idle WORKTREE_GC_MERGED_HOURS. Dirty or not: what the merged pull
#               request does not hold (uncommitted files, commits after its head) is first kept
#               on a local branch archive/wt-<folder> (archive/wt-<folder>-2 when that name holds
#               something else). If that fails, or a submodule has changes, it is kept.
#       CLEAN   nothing uncommitted, HEAD on a remote branch, idle WORKTREE_GC_IDLE_HOURS.
#       SCRATCH no pull request was ever opened from its branch, or only closed ones (so neither
#               rule above will ever fit), and it has uncommitted files or HEAD is on no remote
#               branch, and nothing in it changed for WORKTREE_GC_SCRATCH_DAYS: idle as below,
#               and no changed or untracked file is newer either. What it holds is first kept on
#               archive/wt-<folder> as under MERGED. Skipped when gh cannot say whether a pull
#               request exists. WORKTREE_GC_SCRATCH_DAYS=0 turns the rule off.
#       Then local archive/wt-* branches whose last commit is older than
#       WORKTREE_GC_ARCHIVE_DAYS are deleted, in every repository a root showed. The last line
#       counts what was removed (or would be) and kept. Exit 0; 4 on a usage error.
#   worktree-gc.sh check-add
#       For a hook (worktree-add-hook.sh): may a session add a worktree now? Exit 0 yes, quietly;
#       exit 3 when a folder of MACHINE_DISK_BUDGETS is over its budget, printing which, the
#       worktrees under it whose pull request is merged (the MERGED rule, idle time aside), and
#       the fix. Only a budget folder that holds code counts: one that is a git checkout or has
#       one directly under it. A budget on any other folder (run records, caches, scratch) is
#       machine-watch.sh's to report and no reason to refuse a worktree. WORKTREE_GC_HUMAN=1
#       allows it.
#
# Idle is the hours since the newest of: the worktree folder's modification time, its HEAD
# commit's commit time, and the last move of its HEAD (the time in the last entry of its
# reflog; not the reflog file's own time, which `git gc` in the primary checkout resets for
# every worktree). Editing a file deep in the tree does not count; a commit, a checkout or a
# new top-level file does.
#
# The MERGED rule asks `gh pr list` (gh on PATH, or WORKTREE_GC_GH) about the branch on the
# remote "origin" when that is a github.com URL. Without gh, or when gh fails, the rule is
# skipped with a note and the rest runs. A pull request from a fork with the same branch name
# counts too. Changes inside a submodule's own history are not archived.
#
# Settings, from the environment or the machine's config file
# (HEAVY_RUN_CONF, default ~/.config/agent-harness/machine.conf, assignments only):
#   WORKTREE_GC_ROOTS         folders whose direct subfolders are looked at, one per line. Add
#                             the folder of the primary clones too, so that their archive
#                             branches expire when no worktree is left.
#   WORKTREE_GC_KEEP          the keep file: one path per line, # comments
#                             (default ~/.config/agent-harness/keep-worktrees.txt)
#   WORKTREE_GC_MERGED_HOURS  idle hours before the MERGED rule (default 2)
#   WORKTREE_GC_IDLE_HOURS    idle hours before the CLEAN rule (default 24)
#   WORKTREE_GC_SCRATCH_DAYS  days with no change before the SCRATCH rule (default 3; 0 = off)
#   WORKTREE_GC_ARCHIVE_DAYS  age in days at which an archive/wt-* branch goes (default 30)
#   WORKTREE_GC_GH            the gh program (default: gh on PATH)
#   MACHINE_DISK_BUDGETS      one "FOLDER GIGABYTES" per line (also read by machine-watch.sh)
#   WORKTREE_GC_DU_CACHE      folder sizes, "time bytes folder" per line, shared with
#                             machine-watch.sh (default ~/.local/state/agent-harness/
#                             machine-du-cache.tsv). A size under budget is trusted for an hour;
#                             a refusal needs one measured in the last 10 minutes.
#   WORKTREE_GC_NOW           the time, in seconds since 1970, for tests
#
# harness: reusable
set -eu

USAGE_RC=4
REFUSED_RC=3
NL='
'
CACHE_MAX_AGE=3600
REFUSE_MAX_AGE=600

_die() { echo "worktree-gc: $1" >&2; exit "${2:-$USAGE_RC}"; }
_say() { printf 'worktree-gc: %s\n' "$*"; }
_is_number() { case "$1" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac; }
_trim() { printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'; }
_expand() { # a leading ~ is the home folder
  # shellcheck disable=SC2088  # the text "~/", not an expansion
  case "$1" in
    "~") printf '%s' "$HOME" ;;
    "~/"*) printf '%s/%s' "$HOME" "${1#??}" ;;
    *) printf '%s' "$1" ;;
  esac
}
_physical() { (cd "$1" 2>/dev/null && pwd -P); }
_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }
_reflog_time() { # the time in the last entry of a reflog file; nothing when it has none
  tail -n 1 "$1" 2>/dev/null | cut -f1 | sed -n 's/^.* \([0-9][0-9]*\) [-+][0-9][0-9]*$/\1/p'
}
_holds_checkouts() { # is the folder a git checkout, or is one directly under it?
  [ ! -e "$1/.git" ] || return 0
  for sub in "$1"/*/; do
    [ ! -e "${sub}.git" ] || return 0
  done
  return 1
}

_load_conf() {
  conf=${HEAVY_RUN_CONF:-${XDG_CONFIG_HOME:-$HOME/.config}/agent-harness/machine.conf}
  case "$conf" in */*) ;; *) conf=./$conf ;; esac
  if [ -f "$conf" ]; then
    # shellcheck disable=SC1090  # the machine's own file
    . "$conf"
  fi
  WORKTREE_GC_ROOTS=${WORKTREE_GC_ROOTS:-}
  KEEP_FILE=${WORKTREE_GC_KEEP:-${XDG_CONFIG_HOME:-$HOME/.config}/agent-harness/keep-worktrees.txt}
  MERGED_HOURS=${WORKTREE_GC_MERGED_HOURS:-2}
  IDLE_HOURS=${WORKTREE_GC_IDLE_HOURS:-24}
  SCRATCH_DAYS=${WORKTREE_GC_SCRATCH_DAYS:-3}
  ARCHIVE_DAYS=${WORKTREE_GC_ARCHIVE_DAYS:-30}
  NOW=${WORKTREE_GC_NOW:-$(date +%s)}
  for v in "$MERGED_HOURS" "$IDLE_HOURS" "$SCRATCH_DAYS" "$ARCHIVE_DAYS" "$NOW"; do
    _is_number "$v" || _die "WORKTREE_GC_MERGED_HOURS, _IDLE_HOURS, _SCRATCH_DAYS, _ARCHIVE_DAYS and _NOW must be whole numbers"
  done
  MACHINE_DISK_BUDGETS=${MACHINE_DISK_BUDGETS:-}
  DU_CACHE=${WORKTREE_GC_DU_CACHE:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-harness/machine-du-cache.tsv}
  if [ -n "${WORKTREE_GC_GH:-}" ]; then
    GH=$WORKTREE_GC_GH
    [ -x "$GH" ] || GH=
  else
    GH=$(command -v gh 2>/dev/null || true)
  fi
  GH_NOTED=
}

# The keep file, as a list of paths, each as written and as the physical path.
_load_keep() {
  KEEP=
  [ -f "$KEEP_FILE" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in '#'*) continue ;; esac
    line=$(_trim "$(printf '%s' "$line" | sed 's/[[:space:]]#.*//')")
    [ -n "$line" ] || continue
    p=$(_expand "$line")
    [ "$p" = / ] || p=${p%/}
    KEEP="$KEEP$NL$p"
    if phys=$(_physical "$p"); then KEEP="$KEEP$NL$phys"; fi
  done < "$KEEP_FILE"
}

_listed() { printf '%s\n' "$2" | grep -qxF -- "$1"; }

# Is the path on a running process's command line, followed by the end or a character
# that cannot be part of a file name (so /a/wt-1 does not count for /a/wt-10)?
_in_use() {
  printf '%s\n' "$PS_LINES" | P=$1 awk '
    BEGIN { p = ENVIRON["P"] }
    { s = $0
      while ((i = index(s, p)) > 0) {
        c = substr(s, i + length(p), 1)
        if (c == "" || c !~ /[A-Za-z0-9._-]/) { found = 1; exit }
        s = substr(s, i + 1)
      } }
    END { exit !found }'
}

# The branch's pull requests on GitHub: prints "open", "merged SHA" or "none".
# Returns 2 when origin is not on GitHub, 1 when gh is missing or fails.
_pr_state() { # worktree branch
  url=$(git -C "$1" config --get remote.origin.url 2>/dev/null) || return 2
  repo=$(printf '%s\n' "$url" | sed -E -n -e 's#/$##' -e 's#\.git$##' \
    -e 's#^(https://github\.com/|ssh://git@github\.com/|git@github\.com:)([^/]+/[^/]+)$#\2#p')
  [ -n "$repo" ] || return 2
  [ -n "$GH" ] || return 1
  # shellcheck disable=SC2016  # jq, not the shell
  answer=$("$GH" pr list --repo "$repo" --head "$2" --state all --limit 30 --json state,headRefOid --jq \
    'if any(.[]; .state == "OPEN") then "open" else ((map(select(.state == "MERGED"))[0].headRefOid // "") as $h | if $h == "" then "none" else "merged " + $h end) end' \
    2>/dev/null) || return 1
  case "$answer" in
    open | none | "merged "?*) printf '%s\n' "$answer" ;;
    *) return 1 ;;
  esac
}

# Keep on a local branch what the merged pull request does not hold. Sets ARCHIVED to the
# branch. The uncommitted files are committed through an index of their own in the worktree's
# admin folder (which `git worktree remove` deletes), so the worktree's own index and branch are
# never changed and no hook runs.
_archive() { # worktree gitdir folder-name dirty(1 or empty)
  commit=$(git -C "$1" rev-parse --verify HEAD) || return 1
  if [ -n "$4" ]; then
    idx=$2/worktree-gc-index
    cp "$2/index" "$idx" 2>/dev/null || :
    GIT_INDEX_FILE=$idx git -C "$1" add -A > /dev/null 2>&1 || return 1
    tree=$(GIT_INDEX_FILE=$idx git -C "$1" write-tree) || return 1
    msg="archive: leftovers of worktree $3 (${ARCHIVE_WHY:-its pull request was merged})"
    if git -C "$1" var GIT_COMMITTER_IDENT > /dev/null 2>&1; then
      commit=$(git -C "$1" commit-tree "$tree" -p "$commit" -m "$msg") || return 1
    else
      commit=$(git -C "$1" -c user.name=worktree-gc -c user.email=worktree-gc@localhost \
        commit-tree "$tree" -p "$commit" -m "$msg") || return 1
    fi
  fi
  base=archive/wt-$(printf '%s' "$3" | tr -c 'A-Za-z0-9._-' '-')
  git check-ref-format "refs/heads/$base" || base=archive/wt-worktree
  ARCHIVED=$base
  n=1
  while held=$(git -C "$1" rev-parse -q --verify "refs/heads/$ARCHIVED"); do
    [ "$held" != "$commit" ] || return 0
    n=$((n + 1))
    ARCHIVED=$base-$n
  done
  git -C "$1" branch "$ARCHIVED" "$commit" > /dev/null
}

_remove() { # common-dir worktree
  if err=$(git -C "$1" worktree remove --force "$2" 2>&1); then return 0; fi
  REMOVE_ERR=$(printf '%s' "$err" | tr '\n' ' ')
  return 1
}

_keep() { KEPT=$((KEPT + 1)); _say "keep: $1 ($2)"; }

# Decide about one worktree. MODE gc acts (or says what it would do); MODE list only prints
# the worktrees whose pull request is merged, idle time aside, for check-add.
_decide() { # worktree
  wt=$1
  gitdir=$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null) || {
    [ "$MODE" = list ] || _keep "$wt" "not a working git checkout"
    return 0
  }
  gitdir=$(_physical "$gitdir") || gitdir=
  common=$(cd "$wt" 2>/dev/null && cd "$(git rev-parse --git-common-dir)" 2>/dev/null && pwd -P) || common=
  if [ -z "$gitdir" ] || [ -z "$common" ]; then
    [ "$MODE" = list ] || _keep "$wt" "not a working git checkout"
    return 0
  fi
  _listed "$common" "$REPOS" || REPOS="$REPOS$NL$common"
  phys=$(_physical "$wt") || phys=$wt
  if [ "$gitdir" = "$common" ]; then
    [ "$MODE" = list ] || _keep "$wt" "primary checkout"
    return 0
  fi
  if _listed "$wt" "$KEEP" || _listed "$phys" "$KEEP"; then
    [ "$MODE" = list ] || _keep "$wt" "in the keep file"
    return 0
  fi
  if [ -e "$gitdir/locked" ]; then
    [ "$MODE" = list ] || _keep "$wt" "locked"
    return 0
  fi
  if _in_use "$wt" || { [ "$phys" != "$wt" ] && _in_use "$phys"; }; then
    [ "$MODE" = list ] || _keep "$wt" "in use: a running process names it"
    return 0
  fi

  newest=$(git -C "$wt" log -1 --format=%ct 2>/dev/null || echo 0)
  _is_number "$newest" || newest=0
  for m in "$(_mtime "$wt")" "$(_reflog_time "$gitdir/logs/HEAD")"; do
    _is_number "$m" && [ "$m" -gt "$newest" ] && newest=$m
  done
  idle=$(( (NOW - newest) / 3600 ))
  [ "$idle" -ge 0 ] || idle=0
  if ! status=$(git -C "$wt" status --porcelain=v2 2>/dev/null); then
    [ "$MODE" = list ] || _keep "$wt" "git status failed"
    return 0
  fi
  dirty=
  [ -z "$status" ] || dirty=1
  branch=$(git -C "$wt" symbolic-ref -q --short HEAD 2>/dev/null || true)
  name=$(basename "$wt")

  # MERGED
  pr=none
  if [ -n "$branch" ]; then
    rc=0
    pr=$(_pr_state "$wt" "$branch") || rc=$?
    if [ "$rc" -eq 1 ]; then
      pr=unknown
      if [ -z "$GH" ]; then
        [ -n "$GH_NOTED" ] || _say "note: gh not found: the MERGED rule is skipped"
        GH_NOTED=1
      else
        _say "note: gh failed for $wt: the MERGED rule is skipped for it"
      fi
    elif [ "$rc" -ne 0 ]; then
      pr=unasked   # origin is not on GitHub: nobody can say whether a pull request exists
    fi
  fi
  case "$pr" in
    "merged "*)
      merged=${pr#merged }
      leftovers=
      [ -z "$dirty" ] || leftovers="uncommitted files"
      if ! git -C "$wt" cat-file -e "$merged^{commit}" 2>/dev/null \
        || [ -n "$(git -C "$wt" rev-list -n 1 HEAD --not "$merged" 2>/dev/null)" ]; then
        leftovers="${leftovers:+$leftovers, }commits not in the merged pull request"
      fi
      sub_dirty=$(printf '%s\n' "$status" | awk '$1 ~ /^[12]$/ && $3 ~ /^S(.M|..U)/ { print $NF; exit }')
      if [ "$MODE" = list ]; then
        printf '  %s  (branch %s, idle %dh%s)\n' "$wt" "$branch" "$idle" "${leftovers:+; keeps $leftovers on archive/wt-$name}"
        return 0
      fi
      if [ "$idle" -lt "$MERGED_HOURS" ]; then
        _keep "$wt" "pull request merged, idle ${idle}h < ${MERGED_HOURS}h"
        return 0
      fi
      if [ -n "$sub_dirty" ]; then
        _keep "$wt" "pull request merged, but submodule $sub_dirty has changes that cannot be archived"
        return 0
      fi
      if [ "$APPLY" -eq 0 ]; then
        REMOVED=$((REMOVED + 1))
        _say "would remove: $wt (pull request merged, idle ${idle}h${leftovers:+; would keep $leftovers on archive/wt-$name})"
        return 0
      fi
      ARCHIVED=
      if [ -n "$leftovers" ] && ! _archive "$wt" "$gitdir" "$name" "$dirty" 2>/dev/null; then
        _keep "$wt" "pull request merged, but archiving its leftovers failed"
        return 0
      fi
      if _remove "$common" "$wt"; then
        REMOVED=$((REMOVED + 1))
        _say "removed: $wt (pull request merged, idle ${idle}h${ARCHIVED:+; kept $leftovers on $ARCHIVED})"
      else
        _keep "$wt" "git worktree remove failed: $REMOVE_ERR${ARCHIVED:+; leftovers are on $ARCHIVED}"
      fi
      return 0
      ;;
  esac
  [ "$MODE" = gc ] || return 0

  # CLEAN, and SCRATCH for what CLEAN can never take
  why=
  [ "$pr" != open ] || why="open pull request; "
  unpushed=
  [ -n "$(git -C "$wt" branch -r --contains HEAD 2>/dev/null | head -n 1)" ] || unpushed=1
  if [ -n "$dirty" ] || [ -n "$unpushed" ]; then
    holds="uncommitted changes"
    [ -n "$dirty" ] || holds="HEAD is on no remote branch"
    if [ "$pr" != none ] || [ "$SCRATCH_DAYS" -eq 0 ]; then
      _keep "$wt" "$why$holds"
      return 0
    fi
    # The newest changed or untracked file counts here: three days must pass with no edit.
    still=$idle
    if [ -n "$dirty" ]; then
      m=$(cd "$wt" 2>/dev/null && git ls-files -z -m -o --exclude-standard 2>/dev/null \
        | head -c 200000 | tr '\0' '\n' | while IFS= read -r f; do
          [ -e "$f" ] && _mtime "$f"
        done | sort -n | tail -n 1)
      if _is_number "$m" && [ "$m" -gt "$newest" ]; then
        still=$(( (NOW - m) / 3600 ))
        [ "$still" -ge 0 ] || still=0
      fi
    fi
    sub_dirty=$(printf '%s\n' "$status" | awk '$1 ~ /^[12]$/ && $3 ~ /^S(.M|..U)/ { print $NF; exit }')
    if [ "$still" -lt $((SCRATCH_DAYS * 24)) ]; then
      _keep "$wt" "no pull request, $holds, unchanged ${still}h < ${SCRATCH_DAYS}d"
    elif [ -n "$sub_dirty" ]; then
      _keep "$wt" "no pull request, but submodule $sub_dirty has changes that cannot be archived"
    elif [ "$APPLY" -eq 0 ]; then
      REMOVED=$((REMOVED + 1))
      _say "would remove: $wt (no pull request, unchanged ${still}h; would keep its work on archive/wt-$name)"
    else
      ARCHIVED=
      if ! ARCHIVE_WHY="no pull request, unchanged ${SCRATCH_DAYS} days" _archive "$wt" "$gitdir" "$name" "$dirty" 2>/dev/null; then
        _keep "$wt" "no pull request, but archiving its work failed"
      elif _remove "$common" "$wt"; then
        REMOVED=$((REMOVED + 1))
        _say "removed: $wt (no pull request, unchanged ${still}h; kept its work on $ARCHIVED)"
      else
        _keep "$wt" "git worktree remove failed: $REMOVE_ERR; its work is on $ARCHIVED"
      fi
    fi
  elif [ "$idle" -lt "$IDLE_HOURS" ]; then
    _keep "$wt" "${why}clean and pushed, idle ${idle}h < ${IDLE_HOURS}h"
  elif [ "$APPLY" -eq 0 ]; then
    REMOVED=$((REMOVED + 1))
    _say "would remove: $wt (clean and pushed, idle ${idle}h)"
  elif _remove "$common" "$wt"; then
    REMOVED=$((REMOVED + 1))
    _say "removed: $wt (clean and pushed, idle ${idle}h)"
  else
    _keep "$wt" "git worktree remove failed: $REMOVE_ERR"
  fi
}

_scan_root() { # root
  root=$(_expand "$1")
  [ "$root" = / ] || root=${root%/}
  if [ ! -d "$root" ]; then
    [ "$MODE" = list ] || _say "note: no folder $root"
    return 0
  fi
  for d in "$root"/*; do
    [ -d "$d" ] && [ ! -L "$d" ] && [ -e "$d/.git" ] || continue
    _decide "$d"
  done
}

_expire_archives() {
  limit=$((ARCHIVE_DAYS * 86400))
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    refs=$(git -C "$repo" for-each-ref --format='%(committerdate:raw) %(refname:short)' 'refs/heads/archive/' 2>/dev/null) || continue
    while read -r when _zone ref; do
      [ -n "${ref:-}" ] || continue
      case "$ref" in archive/wt-*) ;; *) continue ;; esac
      _is_number "$when" || continue
      age=$((NOW - when))
      [ "$age" -ge "$limit" ] || continue
      days=$((age / 86400))
      if [ "$APPLY" -eq 0 ]; then
        EXPIRED=$((EXPIRED + 1))
        _say "would delete: $ref in $repo (last commit ${days} days ago)"
      elif err=$(git -C "$repo" branch -D "$ref" 2>&1); then
        EXPIRED=$((EXPIRED + 1))
        _say "deleted: $ref in $repo (last commit ${days} days ago)"
      else
        _say "note: could not delete $ref in $repo: $(printf '%s' "$err" | tr '\n' ' ')"
      fi
    done << EOF
$refs
EOF
  done << EOF
$REPOS
EOF
}

_cmd_gc() {
  APPLY=0
  ROOTS=
  while [ $# -gt 0 ]; do
    case "$1" in
      --apply) APPLY=1; shift ;;
      --dry-run) APPLY=0; shift ;;
      --root) [ $# -ge 2 ] || _die "--root needs a folder"; ROOTS="$ROOTS$NL$2"; shift 2 ;;
      *) _die "unknown option $1 (options: --apply, --root DIR)" ;;
    esac
  done
  _load_conf
  [ -n "$ROOTS" ] || ROOTS=$WORKTREE_GC_ROOTS
  [ -n "$(printf '%s' "$ROOTS" | tr -d '[:space:]')" ] || _die "no roots: give --root DIR or set WORKTREE_GC_ROOTS"
  _load_keep
  PS_LINES=$(ps -A -ww -o command= 2>/dev/null || ps -A -o command= 2>/dev/null || true)
  MODE=gc; REPOS=; REMOVED=0; KEPT=0; EXPIRED=0
  while IFS= read -r r; do
    r=$(_trim "$r")
    [ -n "$r" ] || continue
    _scan_root "$r"
  done << EOF
$ROOTS
EOF
  _expire_archives
  if [ "$APPLY" -eq 1 ]; then
    _say "removed $REMOVED, kept $KEPT, archive branches deleted $EXPIRED"
  else
    _say "dry run: would remove $REMOVED, kept $KEPT, archive branches would delete $EXPIRED (--apply to act)"
  fi
}

# ---------- check-add ----------

_cache_get() { # folder: prints "time bytes" of its entry, or nothing
  [ -f "$DU_CACHE" ] || return 0
  F=$1 awk -F'\t' '$3 == ENVIRON["F"] { w = $1; b = $2 } END { if (w != "") print w, b }' "$DU_CACHE"
}

_cache_put() { # folder bytes
  mkdir -p "$(dirname "$DU_CACHE")" 2>/dev/null || return 0
  tmp=$DU_CACHE.$$
  {
    [ ! -f "$DU_CACHE" ] || F=$1 awk -F'\t' '$3 != ENVIRON["F"]' "$DU_CACHE"
    printf '%s\t%s\t%s\n' "$NOW" "$2" "$1"
  } > "$tmp" 2>/dev/null && mv "$tmp" "$DU_CACHE" 2>/dev/null || :
}

_measure() { # folder: prints bytes
  kb=$(du -sk "$1" 2>/dev/null | awk 'NR == 1 { print $1 }')
  _is_number "$kb" || return 1
  bytes=$((kb * 1024))
  _cache_put "$1" "$bytes"
  printf '%s\n' "$bytes"
}

_over() { awk -v b="$1" -v g="$2" 'BEGIN { exit !(b > g * 1e9) }'; }
_gb() { awk -v b="$1" 'BEGIN { printf "%.1fG", b / 1e9 }'; }

# Is the folder over budget? Sets SIZE. A cached size under budget is trusted for an hour; a
# refusal is made only on a size measured in the last 10 minutes.
_folder_over() { # folder gigabytes
  cached=$(_cache_get "$1")
  if [ -n "$cached" ]; then
    when=${cached%% *}
    SIZE=${cached#* }
    age=$((NOW - when))
    if [ "$age" -ge 0 ] && [ "$age" -le "$CACHE_MAX_AGE" ] && _is_number "$SIZE"; then
      _over "$SIZE" "$2" || return 1
      [ "$age" -gt "$REFUSE_MAX_AGE" ] || return 0
    fi
  fi
  SIZE=$(_measure "$1") || return 1
  _over "$SIZE" "$2"
}

_cmd_check_add() {
  [ $# -eq 0 ] || _die "check-add takes no arguments"
  _load_conf
  [ "${WORKTREE_GC_HUMAN:-}" != 1 ] || exit 0
  [ -n "$MACHINE_DISK_BUDGETS" ] || exit 0
  over=
  while IFS= read -r line; do
    case "$line" in '#'*) continue ;; esac
    line=$(_trim "$(printf '%s' "$line" | sed 's/[[:space:]]#.*//')")
    [ -n "$line" ] || continue
    gb=${line##*[[:space:]]}
    folder=$(_trim "${line%"$gb"}")
    [ -n "$folder" ] || continue
    case "$gb" in '' | *[!0-9.]* | *.*.*) continue ;; esac
    folder=$(_expand "$folder")
    [ "$folder" = / ] || folder=${folder%/}
    [ -d "$folder" ] || continue
    _holds_checkouts "$folder" || continue
    if _folder_over "$folder" "$gb"; then
      over="$over$folder	$SIZE	$gb$NL"
    fi
  done << EOF
$MACHINE_DISK_BUDGETS
EOF
  [ -n "$over" ] || exit 0
  _load_keep
  PS_LINES=$(ps -A -ww -o command= 2>/dev/null || ps -A -o command= 2>/dev/null || true)
  MODE=list; REPOS=; APPLY=0; KEPT=0; REMOVED=0
  self=$0
  echo "worktree-gc: refused: no new worktree while a folder is over its disk budget."
  while IFS='	' read -r folder size gb; do
    [ -n "$folder" ] || continue
    echo "  $folder holds $(_gb "$size"), over its ${gb}G budget."
    list=$(_scan_root "$folder")
    if [ -n "$list" ]; then
      echo "  Worktrees there whose pull request is merged:"
      printf '%s\n' "$list"
    else
      echo "  No worktree there has a merged pull request."
    fi
  done << EOF
$over
EOF
  cat << EOF
Fix: remove finished worktrees first. Your own: git worktree remove PATH (commit or keep any
leftovers on a branch first). Merged ones idle for ${MERGED_HOURS}h or more, with their leftovers
archived: sh $self --apply --root FOLDER. Or reuse a worktree you already have (a new branch
from origin/main) instead of adding one. Only the human allows it anyway:
WORKTREE_GC_HUMAN=1 git worktree add ...
Rule: .agents/rules/machine-resources.md, "Worktrees".
EOF
  exit "$REFUSED_RC"
}

case "${1:-}" in
  -h | --help) sed -n '2,/^# harness:/p' "$0" | sed -e 's/^# \{0,1\}//' -e '$d'; exit 0 ;;
  check-add) shift; _cmd_check_add "$@" ;;
  *) _cmd_gc "$@" ;;
esac
