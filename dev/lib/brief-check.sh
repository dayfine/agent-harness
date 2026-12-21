#!/bin/sh
# harness: reusable
# brief-check.sh — check ramp-up briefs, and say which brief covers a target.
#
# A ramp-up brief is the one-page plan for a new problem class on a scarce
# verifier: a copy of dev/ramp-up-brief-template.md, kept as <class>.md in the
# briefs folder. Gate rule G6 of scarce-run.sh asks this script which brief
# covers a target. Rules: .agents/rules/ramp-up-brief.md.
#
# usage:
#   brief-check.sh check  [--dir DIR] [FILE...]
#   brief-check.sh covers [--dir DIR] TARGET...
#   brief-check.sh new    [--dir DIR] CLASS --targets GLOBS --resource R
#   -h or --help prints this.
#
#   check   reads each FILE (default: every *.md in the briefs folder that is
#           not tagged harness: template) and prints one line per problem:
#           the file, the part (front matter or section N) and what is wrong.
#           A brief with `status: draft` must have valid front matter; what
#           its sections still lack is printed as a warning. A brief with
#           `status: checked` must pass everything. Two briefs among those
#           read whose targets can match one target name are a problem.
#   covers  prints `target<TAB>class<TAB>path` for each TARGET that a brief
#           covers: the first brief by file name with `status: checked` that
#           passes its check and has a targets glob matching the name. Each
#           TARGET with none gets one line on stderr.
#   new     copies the template to DIR/CLASS.md with the front matter filled
#           and `status: draft`, and prints the path. It never overwrites.
#
# Front matter, between two `---` lines at the top of the file:
#   class     kebab-case name of the problem class; the file is <class>.md
#   targets   comma-separated globs of the ledger targets the brief covers;
#             * and ? only, for example `alpha-walk-*, alpha-run-?`
#   resource  the scarce resource, one word
#   status    draft or checked
# Sections, in this order, as `## N. Title`, each with its labelled lines:
#   1. Acceptance verifier          Accepted when:  Cost per run:  Scarce resource:
#   2. Cheaper tiers                per tier Can test:  Cannot test:  Predicts above:
#                                   (a Tier: line may name it), or one None: line
#   3. Readable state and recorder  Readable state:  Recorder:
#   4. Ground truth                 Demonstration:
#   5. Graded number                Graded number:  Better is: higher|lower
#   6. Restore point                Restore point:  Replay cost:
#   7. Stop rules and budget        Budget:  Stop:  Escalate:
# A labelled line is `Label: text`, with or without a list dash. Its text must
# not be empty, the template's `<...>` placeholder or a TODO.
#
# The briefs folder: --dir, else SCARCE_BRIEF_DIR from the config scarce-run.sh
# reads (SCARCE_RUN_CONF, else dev/scarce-run.conf in this worktree, else the
# one in the main worktree), else dev/briefs. A relative SCARCE_BRIEF_DIR
# starts at the worktree's top folder. Needs python3.
#
# Exit: 0 no problem (check), every target covered (covers), file written
# (new); 1 a problem, a target with no brief, or the file exists; 4 usage.

set -eu

given=
for arg in "$@"; do
  case "$arg" in
    -h | --help)
      awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "$0"
      exit 0
      ;;
    --dir) given=1 ;;
  esac
done
command -v python3 > /dev/null 2>&1 || { echo "brief-check: needs python3" >&2; exit 1; }

dir=
if [ -z "$given" ]; then
  # The same lookup as scarce-run.sh, so that the gate and this script agree.
  SCARCE_REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || SCARCE_REPO_ROOT=$PWD
  main=$SCARCE_REPO_ROOT
  common=$(git rev-parse --git-common-dir 2>/dev/null) || common=
  [ -z "$common" ] || main=$(cd "$common/.." && pwd)
  conf=${SCARCE_RUN_CONF:-}
  if [ -n "$conf" ]; then
    [ -f "$conf" ] || { echo "brief-check: no config file: $conf (SCARCE_RUN_CONF)" >&2; exit 4; }
    case "$conf" in */*) ;; *) conf=./$conf ;; esac
  elif [ -f "$SCARCE_REPO_ROOT/dev/scarce-run.conf" ]; then
    conf=$SCARCE_REPO_ROOT/dev/scarce-run.conf
  elif [ -f "$main/dev/scarce-run.conf" ]; then
    conf=$main/dev/scarce-run.conf
  fi
  # shellcheck disable=SC1090
  [ -z "$conf" ] || . "$conf"
  dir=${SCARCE_BRIEF_DIR:-dev/briefs}
  case "$dir" in /*) ;; *) dir=$SCARCE_REPO_ROOT/$dir ;; esac
fi

exec python3 - "$dir" "$(dirname "$0")/../ramp-up-brief-template.md" "$@" << 'PY'
import fnmatch
import functools
import os
import re
import sys

SECTIONS = (
    ("Acceptance verifier", ("Accepted when", "Cost per run", "Scarce resource")),
    ("Cheaper tiers", ()),
    ("Readable state and recorder", ("Readable state", "Recorder")),
    ("Ground truth", ("Demonstration",)),
    ("Graded number", ("Graded number", "Better is")),
    ("Restore point", ("Restore point", "Replay cost")),
    ("Stop rules and budget", ("Budget", "Stop", "Escalate")),
)
TIER = ("Can test", "Cannot test", "Predicts above")
KEYS = ("class", "targets", "resource", "status")
OPTIONS = {"check": ("dir",), "covers": ("dir",), "new": ("dir", "targets", "resource")}
USAGE = "usage: brief-check.sh check [FILE...] | covers TARGET... | new CLASS --targets GLOBS --resource R (--help for all of it)"
HEADING = re.compile(r"^##\s+(\d+)\.\s+(.*?)\s*$")
LABEL = re.compile(r"^\s*(?:[-*]\s+)?(?:\*\*)?([A-Z][A-Za-z ]*):(?:\*\*)?\s*(.*)$")
PLACEHOLDER = re.compile(r"<[^<>\n]*>")
KEBAB = re.compile(r"[a-z0-9]+(-[a-z0-9]+)*")
GLOB = re.compile(r"[^\s,<>\[\]]+")
WORD = re.compile(r"[^\s<>]+")
TOKENS = set()  # the template's placeholders


def die(message, code=4):
    print("brief-check: " + message, file=sys.stderr)
    sys.exit(code)


def show(path):
    rel = os.path.relpath(os.path.realpath(path), os.path.realpath(os.getcwd()))
    return path if rel.startswith("..") else rel


def value_problem(value):
    value = value.strip()
    if not value:
        return "is empty"
    if PLACEHOLDER.fullmatch(value) or any(token in value for token in TOKENS):
        return "still holds the template's placeholder text"
    if "TODO" in value:
        return "holds a TODO"
    return None


def read_front(lines):
    """The front matter as a dict and the index of the first body line, or None."""
    if not lines or lines[0].strip() != "---":
        return None, 0
    front = {}
    for index in range(1, len(lines)):
        if lines[index].strip() == "---":
            return front, index + 1
        key, colon, value = lines[index].partition(":")
        if colon:
            front.setdefault(key.strip(), value.strip())
    return None, 0


def check_front(brief, front):
    def bad(message):
        brief["parse"].append(("front matter", message))

    for key in KEYS:
        if not front.get(key):
            bad("%s: is missing or empty" % key)
    name = front.get("class", "")
    if name and not KEBAB.fullmatch(name):
        bad("class: '%s' is not a kebab-case name such as alpha-walk" % name)
    elif name and os.path.basename(brief["path"]) != name + ".md":
        bad("class: '%s' does not match the file name: a brief is kept as <class>.md" % name)
    brief["class"] = name
    globs = [glob.strip() for glob in front.get("targets", "").split(",")] if front.get("targets") else []
    wrong = [glob for glob in globs if not GLOB.fullmatch(glob)]
    for glob in wrong:
        bad("targets: '%s' is not a glob of target names (no blanks, no brackets; * and ? only)" % glob)
    brief["globs"] = [] if wrong else globs
    resource = front.get("resource", "")
    if resource and not WORD.fullmatch(resource):
        bad("resource: '%s' must be one word" % resource)
    brief["status"] = front.get("status", "")
    if brief["status"] and brief["status"] not in ("draft", "checked"):
        bad("status: '%s' must be draft or checked" % brief["status"])


def check_tiers(bad, lines):
    tiers, none = [], None
    for label, value in lines:
        if label == "None":
            none = value if none is None else none
        elif label == "Tier" or label in TIER:
            if label == "Tier" or not tiers or label in tiers[-1]:
                tiers.append({})
            tiers[-1][label] = value
    if tiers and none is not None:
        bad("has both a tier and a 'None:' line: keep one")
    elif none is not None:
        if value_problem(none):
            bad("'None:' " + value_problem(none))
    elif not tiers:
        bad("needs a tier ('Can test:', 'Cannot test:', 'Predicts above:') or a 'None:' line with the reason")
    for number, tier in enumerate(tiers, 1):
        for label in (("Tier",) if "Tier" in tier else ()) + TIER:
            if label not in tier:
                bad("tier %d has no '%s:' line" % (number, label))
            elif value_problem(tier[label]):
                bad("tier %d: '%s:' %s" % (number, label, value_problem(tier[label])))


def check_labels(bad, labels, lines):
    for label in labels:
        values = [value for found, value in lines if found == label]
        if not values:
            bad("no '%s:' line" % label)
        elif value_problem(values[0]):
            bad("'%s:' %s" % (label, value_problem(values[0])))
        elif label == "Better is" and values[0].split()[0].lower().strip(".,;`*") not in ("higher", "lower"):
            bad("'Better is:' must say higher or lower")


def check_body(brief, body):
    def bad(number, message):
        brief["content"].append(("section %d" % number, message))

    found, order, current = {}, [], None
    for line in body:
        heading = HEADING.match(line)
        if heading:
            number, current = int(heading.group(1)), None
            if number in found:
                bad(number, "appears twice")
            elif 1 <= number <= len(SECTIONS):
                current = []
                found[number] = (heading.group(2), current)
                order.append(number)
        elif re.match(r"^##?\s", line):
            current = None
        elif current is not None and LABEL.match(line):
            current.append((LABEL.match(line).group(1).strip(), LABEL.match(line).group(2)))
    for number, (title, labels) in enumerate(SECTIONS, 1):
        if number not in found:
            bad(number, "missing: add the heading '## %d. %s'" % (number, title))
            continue
        if found[number][0].lower() != title.lower():
            bad(number, "the heading is '%s', expected '## %d. %s'" % (found[number][0], number, title))
        if labels:
            check_labels(lambda message, n=number: bad(n, message), labels, found[number][1])
        else:
            check_tiers(lambda message, n=number: bad(n, message), found[number][1])
    if order != sorted(order):
        brief["content"].append(("sections", "out of order: found %s, expected 1 to %d in order"
                                 % (" ".join(str(n) for n in order), len(SECTIONS))))


def load(path):
    """One brief. parse: what makes the file no brief at all. content: what a checked brief may not lack."""
    brief = {"path": path, "parse": [], "content": [], "globs": [], "class": "", "status": "", "template": False}
    try:
        with open(path, encoding="utf-8") as handle:
            lines = handle.read().splitlines()
    except (OSError, UnicodeDecodeError) as error:
        brief["parse"].append(("file", "cannot be read: %s" % error))
        return brief
    front, start = read_front(lines)
    if front is None:
        brief["parse"].append(("front matter", "missing: start the file with ---, the keys %s, then ---" % ", ".join(KEYS)))
        return brief
    brief["template"] = front.get("harness") == "template"
    check_front(brief, front)
    check_body(brief, lines[start:])
    return brief


def folder_briefs(folder):
    try:
        names = sorted(name for name in os.listdir(folder) if name.endswith(".md"))
    except OSError:
        return []
    return [brief for brief in (load(os.path.join(folder, name)) for name in names) if not brief["template"]]


def overlap(a, b):
    """True when one target name can match both globs (* and ? only)."""
    @functools.lru_cache(maxsize=None)
    def go(i, j):
        if i == len(a) and j == len(b):
            return True
        if i < len(a) and a[i] == "*":
            return go(i + 1, j) or (j < len(b) and go(i, j + 1))
        if j < len(b) and b[j] == "*":
            return go(i, j + 1) or (i < len(a) and go(i + 1, j))
        if i == len(a) or j == len(b):
            return False
        return (a[i] == "?" or b[j] == "?" or a[i] == b[j]) and go(i + 1, j + 1)

    return go(0, 0)


def cmd_check(folder, files):
    briefs = [load(path) for path in files] if files else folder_briefs(folder)
    if not briefs:
        print("brief-check: no brief in %s" % show(folder))
        return 0
    problems = warnings = 0
    for brief in briefs:
        path = show(brief["path"])
        draft = brief["status"] == "draft"
        for part, message in brief["parse"]:
            print("%s: %s: %s" % (path, part, message))
        for part, message in brief["content"]:
            print("%s: %s%s: %s" % (path, "warning: " if draft else "", part, message))
        problems += len(brief["parse"]) + (0 if draft else len(brief["content"]))
        warnings += len(brief["content"]) if draft else 0
        if draft and not brief["parse"] and not brief["content"]:
            print("%s: note: every check passes: set status: checked" % path)
    for index, first in enumerate(briefs):
        for second in briefs[index + 1:]:
            pair = next(((g, h) for g in first["globs"] for h in second["globs"] if overlap(g, h)), None)
            if pair:
                print("%s: front matter: targets: '%s' overlaps '%s' in %s: one target, one brief"
                      % (show(second["path"]), pair[1], pair[0], show(first["path"])))
                problems += 1
    print("brief-check: %d brief(s), %d problem(s), %d warning(s)" % (len(briefs), problems, warnings))
    return 1 if problems else 0


def cmd_covers(folder, targets):
    if not targets:
        die("covers takes at least one TARGET")
    briefs = [brief for brief in folder_briefs(folder) if not brief["parse"]]
    code = 0
    for target in targets:
        near = None
        for brief in briefs:
            if not any(fnmatch.fnmatchcase(target, glob) for glob in brief["globs"]):
                continue
            if brief["status"] == "checked" and not brief["content"]:
                print("%s\t%s\t%s" % (target, brief["class"], show(brief["path"])))
                break
            near = near or brief
        else:
            code = 1
            why = ""
            if near:
                why = " (%s matches but %s)" % (show(near["path"]), "is a draft" if near["status"] == "draft" else "fails its check")
            print("brief-check: no checked brief covers %s in %s%s" % (target, show(folder), why), file=sys.stderr)
    return code


def cmd_new(folder, template, options, rest):
    if len(rest) != 1 or not options.get("targets") or not options.get("resource"):
        die("new takes CLASS --targets GLOBS --resource R")
    name, resource = rest[0], options["resource"]
    globs = [glob.strip() for glob in options["targets"].split(",")]
    if not KEBAB.fullmatch(name):
        die("CLASS must be a kebab-case name such as alpha-walk: '%s'" % name)
    for glob in globs:
        if not GLOB.fullmatch(glob):
            die("--targets takes comma-separated globs of target names (no blanks, no brackets): '%s'" % glob)
    if not WORD.fullmatch(resource):
        die("--resource must be one word: '%s'" % resource)
    try:
        with open(template, encoding="utf-8") as handle:
            lines = handle.read().splitlines()
    except OSError as error:
        die("cannot read the template: %s" % error, 1)
    front, start = read_front(lines)
    if front is None:
        die("the template has no front matter: %s" % template, 1)
    head = ["---", "class: " + name, "targets: " + ", ".join(globs), "resource: " + resource, "status: draft", "---"]
    path = os.path.join(folder, name + ".md")
    try:
        os.makedirs(folder, exist_ok=True)
        with open(path, "x", encoding="utf-8") as handle:
            handle.write("\n".join(head + [line.replace("<problem-class>", name) for line in lines[start:]]) + "\n")
    except FileExistsError:
        die("%s exists: edit it, or pick another class name" % show(path), 1)
    except OSError as error:
        die("cannot write %s: %s" % (path, error), 1)
    print(show(path))
    return 0


def main(folder, template, args):
    command = args[0] if args else ""
    if command not in OPTIONS:
        die(USAGE)
    options, rest, index = {}, [], 1
    while index < len(args):
        if not args[index].startswith("--"):
            rest.append(args[index])
            index += 1
            continue
        if args[index][2:] not in OPTIONS[command]:
            die("unknown option: " + args[index])
        if index + 1 >= len(args):
            die(args[index] + " needs a value")
        options[args[index][2:]] = args[index + 1]
        index += 2
    folder = options.get("dir") or folder
    try:
        with open(template, encoding="utf-8") as handle:
            TOKENS.update(PLACEHOLDER.findall(handle.read()))
    except OSError:
        pass
    if command == "check":
        return cmd_check(folder, rest)
    if command == "covers":
        return cmd_covers(folder, rest)
    return cmd_new(folder, template, options, rest)


sys.exit(main(sys.argv[1], sys.argv[2], sys.argv[3:]))
PY
