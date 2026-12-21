#!/usr/bin/env python3
# harness: reusable
"""lanes.py -- what each lane delivered, for dev/lib/team_report.py.

A lane is a project plus one of its worktrees and the branch checked out there. What a lane
delivered is read from records no agent CLI keeps, so work done from any CLI, or from none,
shows without an adapter:
  commits   on the lane's branch in the window that the remote's default branch does not hold
            (git log)
  PRs       opened and merged in the window from the lane's branch (GitHub, through a function
            the caller passes: prs_of)
  runs      scarce-run trials in the window of launches whose cwd in the ledger is inside the
            worktree (dev/lib/scarce-run.sh's ledger, through launches_of)
Sessions of any CLI are attached to a lane by the folders they worked in; a lane with work and
no known session has none, and says so.

Lanes are found with "git worktree list --porcelain" in each project BOARD_PROJECTS lists. A
lane is shown when it has work in the window. Totals come from lanes, never from sessions, so
a session's work is counted once: a commit reachable from two lanes' branches counts once in
the totals, a PR once per repository and number, and a launch belongs to one lane (the
deepest worktree its cwd is in).

Standard library only; git through agent_sessions.git.
"""
import os, re, sys, time

sys.dont_write_bytecode = True      # import leaves no __pycache__ beside the harness
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from agent_sessions import git  # noqa: E402

RESULTS = ("pass", "fail", "aborted")       # the trial results a lane's runs count
REMOTE = re.compile(r"^(?:[a-z+]+://(?:[^@/]+@)?([^/:]+)(?::\d+)?/|(?:[^@/]+@)?([^/:]+):)"
                    r"([^/]+)/([^/]+?)(?:\.git)?/?$")


def listed_projects(env=None):
    """The project roots BOARD_PROJECTS lists, one per line ("#" lines and blanks skipped).
    Unlike agent_sessions.project_roots() there is no fallback: no list, no lanes."""
    roots = []
    for line in (env if env is not None else os.environ).get("BOARD_PROJECTS", "").splitlines():
        root = os.path.expanduser(line.strip())
        if root and not root.startswith("#") and root not in roots:
            roots.append(root)
    return roots


def parse_worktrees(text):
    """The worktrees of "git worktree list --porcelain": [{path, head, branch, detached, bare}],
    the main worktree first. branch is the short name, "" when detached."""
    found, current = [], None
    for line in (text or "").splitlines():
        if line.startswith("worktree "):
            current = {"path": line[len("worktree "):], "head": "", "branch": "", "detached": False, "bare": False}
            found.append(current)
        elif current is None:
            continue
        elif line.startswith("HEAD "):
            current["head"] = line[len("HEAD "):]
        elif line.startswith("branch "):
            ref = line[len("branch "):]
            current["branch"] = ref[len("refs/heads/"):] if ref.startswith("refs/heads/") else ref
        elif line == "detached":
            current["detached"] = True
        elif line == "bare":
            current["bare"] = True
    return found


def remote_repository(url):
    """(host, "owner/name") of a remote's URL (https, ssh or scp-like); (None, None) when it
    is no such URL, a local path for one."""
    found = REMOTE.match((url or "").strip())
    if not found:
        return None, None
    return (found.group(1) or found.group(2)).lower(), "%s/%s" % (found.group(3), found.group(4))


def default_base(root):
    """The remote's default branch as a ref: origin/HEAD's target, else origin/main or
    origin/master when it exists (a clone made with --no-checkout, or before origin/HEAD was
    set, has no origin/HEAD); None when there is none."""
    found = git(root, "symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD")
    for ref in ([found] if found else []) + ["origin/main", "origin/master"]:
        if git(root, "rev-parse", "--verify", "-q", ref + "^{commit}"):
            return ref
    return None


def commits(root, rev, since, until, base):
    """The commits (hashes) on rev with a committer date in [since, until) that base does not
    hold, merges left out; None when they cannot be read."""
    if not rev:
        return None
    stamp = lambda moment: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(moment))
    out = git(root, "rev-list", "--no-merges", "--since=" + stamp(since), "--until=" + stamp(until - 1), rev,
              *(["--not", base, "--"] if base and base != rev else ["--"]))
    return None if out is None else [line for line in out.splitlines() if line.strip()]


def real(path):
    return os.path.realpath(path) if path else ""


def lane_of(path, lanes):
    """The lane whose worktree holds path, the deepest one when worktrees nest; None if none."""
    path, best = real(path), None
    for lane in lanes:
        top = lane["real"]
        if path == top or path.startswith(top.rstrip("/") + "/"):
            if best is None or len(top) > len(best["real"]):
                best = lane
    return best


def project_lanes(root, since, until):
    """(main worktree, its lanes, base) of one project; (None, [], None) when root is in no
    repository. Each lane: project, name, path, real, branch, main, commit hashes (None when
    unknown); runs, prs and sessions are filled in later."""
    top = git(root, "rev-parse", "--show-toplevel") if os.path.isdir(root) else None
    if not top:
        return None, [], None
    trees = [tree for tree in parse_worktrees(git(top, "worktree", "list", "--porcelain")) if not tree["bare"]]
    if not trees:
        return None, [], None
    main = trees[0]["path"]
    project, base = os.path.basename(main.rstrip("/")), default_base(main)
    trees = trees[:1] + sorted(trees[1:], key=lambda tree: os.path.basename(tree["path"].rstrip("/")))
    lanes = []
    for index, tree in enumerate(trees):
        rev = tree["branch"] or tree["head"]
        lanes.append({"project": project, "name": os.path.basename(tree["path"].rstrip("/")) or tree["path"],
                      "path": tree["path"], "real": real(tree["path"]), "branch": tree["branch"],
                      "main": index == 0, "commits": commits(main, rev, since, until, base),
                      "runs": None, "prs": None, "sessions": []})
    return main, lanes, base


def add_runs(lanes, launches, since, until):
    """Count each launch's trials in the window on the lane its cwd is in. launches: the
    ledger's launches, each {cwd, trials: [(time, result)]}; None when the project has no
    ledger, which leaves every lane's runs None."""
    if launches is None:
        return
    for lane in lanes:
        lane["runs"] = dict.fromkeys(RESULTS, 0)
    for launch in launches:
        lane = lane_of(launch.get("cwd"), lanes) if launch.get("cwd") else None
        if lane is None:
            continue
        for when, result in launch.get("trials") or []:
            if when is not None and since <= when < until and result in RESULTS:
                lane["runs"][result] += 1


def add_prs(lanes, by_branch, since):
    """Give each lane with a branch its PRs opened and merged in the window. by_branch:
    {branch: [{number, created, merged}]}, or None when they were not read (every lane's prs
    stays None)."""
    if by_branch is None:
        return
    for lane in lanes:
        prs = by_branch.get(lane["branch"], []) if lane["branch"] else []
        lane["prs"] = {"opened": [pr["number"] for pr in prs if (pr.get("created") or 0) >= since],
                       "merged": [pr["number"] for pr in prs if (pr.get("merged") or 0) >= since]}


def attach(lanes, sessions):
    """Attach sessions to the lanes they worked in. sessions: [(who, folders)], who written
    "<cli>:<name>"; a session in several lanes is named in each, once."""
    for who, folders in sessions:
        for folder in folders:
            lane = lane_of(folder, lanes) if folder else None
            if lane is not None and who not in lane["sessions"]:
                lane["sessions"].append(who)


def has_work(lane):
    runs = lane["runs"] or {}
    return bool(lane["commits"] or (lane["prs"] and (lane["prs"]["opened"] or lane["prs"]["merged"]))
                or sum(runs.values()))


def totals(lanes):
    """What the lanes delivered together, each thing once: {lanes, commits, opened, merged,
    pass, runs, prs_known, runs_known}. A commit is counted once per project, a PR once per
    project and number."""
    hashes, opened, merged = set(), set(), set()
    found = {"lanes": len(lanes), "pass": 0, "runs": 0, "prs_known": True, "runs_known": False,
             "commits_known": True}
    for lane in lanes:
        if lane["commits"] is None:
            found["commits_known"] = False
        hashes.update((lane["project"], commit) for commit in lane["commits"] or [])
        if lane["prs"] is None:
            found["prs_known"] = found["prs_known"] and not lane["branch"]
        else:
            opened.update((lane["project"], number) for number in lane["prs"]["opened"])
            merged.update((lane["project"], number) for number in lane["prs"]["merged"])
        if lane["runs"] is not None:
            found["runs_known"] = True
            found["pass"] += lane["runs"]["pass"]
            found["runs"] += sum(lane["runs"].values())
    found.update(commits=len(hashes), opened=len(opened), merged=len(merged))
    return found


def find(projects, since, until, launches_of=None, prs_of=None, sessions=()):
    """Every lane of the projects, and what each delivered in [since, until).
      launches_of(main) -> the ledger's launches of that project, or None with no ledger
      prs_of(main, branches) -> ({branch: [{number, created, merged}]}, None) or (None, why)
      sessions: [(who, folders)] (attach())
    Returns {"lanes": the lanes with work, in project order, the main worktree first and the
    others by folder name, "all": every lane, "totals": totals() of the lanes with work,
    "notes": what could not be read}."""
    every, notes, seen = [], [], set()
    for root in projects:
        main, lanes, _ = project_lanes(root, since, until)
        if main is None:
            notes.append("lanes: %s is not a git repository" % os.path.basename(root.rstrip("/")))
            continue
        if real(main) in seen:
            continue
        seen.add(real(main))
        add_runs(lanes, launches_of(main) if launches_of else None, since, until)
        branches = sorted(set(lane["branch"] for lane in lanes if lane["branch"]))
        if prs_of and branches:
            by_branch, why = prs_of(main, branches)
            if why:
                notes.append("lane PRs of %s not checked: %s" % (lanes[0]["project"], why))
            add_prs(lanes, by_branch, since)
        every += lanes
    attach(every, sessions)
    shown = [lane for lane in every if has_work(lane)]
    return {"lanes": shown, "all": every, "totals": totals(shown), "notes": notes}
