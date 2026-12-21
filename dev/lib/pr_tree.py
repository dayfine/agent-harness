#!/usr/bin/env python3
# harness: reusable
"""pr_tree.py -- the program behind dev/lib/pr-tree.sh.

Run it through pr-tree.sh, whose header is the manual (usage, config, output).
Standard library only; needs gh on PATH. Importing it runs nothing: main()
reads the settings, asks gh and prints, and the parts it uses (the tree, the
queue and the two reports) are tested one by one in dev/lib/pr_tree_test.py.
"""
import argparse, json, os, subprocess, sys

FIELDS = "number,title,headRefName,baseRefName,isDraft,reviewDecision,latestReviews,url,headRepositoryOwner"


def gh(*args):
    return subprocess.check_output(["gh", *args], text=True)


def review_state(p):
    # reviewDecision is empty when the repo requires no review, so fall back
    # to each reviewer's latest review.
    decision = p.get("reviewDecision") or ""
    latest = {r.get("state") for r in p.get("latestReviews") or []}
    if decision == "CHANGES_REQUESTED" or "CHANGES_REQUESTED" in latest:
        return "changes requested"
    if decision == "APPROVED" or "APPROVED" in latest:
        return "approved"
    if latest:
        return "reviewed"
    return "awaiting review"


def ours(up_prs, owner):
    """The upstream PRs made from a branch of OWNER's fork."""
    return [p for p in up_prs if (p.get("headRepositoryOwner") or {}).get("login") == owner]


class Forest:
    """One node per head branch: the fork PR and/or the upstream PR made from it,
    each nested under the node whose branch it is based on."""

    def __init__(self, fork_prs, up_prs, fork_default, up_default=None):
        self.fork_default = fork_default
        self.up_default = up_default
        self.nodes = {}
        for p in fork_prs:
            self.nodes.setdefault(p["headRefName"], {})["fork"] = p
        for p in up_prs:
            self.nodes.setdefault(p["headRefName"], {})["up"] = p
        self.children = {}
        self.roots = []
        for head in self.nodes:
            base = self.base_of(head)
            if base in self.nodes and base != head:
                self.children.setdefault(base, []).append(head)
            else:
                self.roots.append(head)

    def pr(self, head):
        n = self.nodes[head]
        return n.get("fork") or n["up"]

    def base_of(self, head):
        # The fork PR carries the stacking; an upstream-only PR sits on main.
        return self.pr(head)["baseRefName"]

    def num(self, head):
        return self.pr(head)["number"]

    def label(self, head):
        n = self.nodes[head]
        parts = []
        if "fork" in n:
            parts.append(f"#{n['fork']['number']}")
        if "up" in n:
            u = n["up"]
            parts.append(f"U#{u['number']} ({review_state(u)})")
        base = self.base_of(head)
        note = ""
        if base not in self.nodes and base not in (self.fork_default, self.up_default):
            note = f"  ⚠ base {base} has no open PR (merged or deleted?)"
        return f"{' ⇄ '.join(parts)}  {self.pr(head)['title']}{note}"

    def _walk(self, head, prefix, last, out):
        out.append(f"{prefix}{'└── ' if last else '├── '}{self.label(head)}")
        kids = sorted(self.children.get(head, []), key=self.num)
        for i, k in enumerate(kids):
            self._walk(k, prefix + ("    " if last else "│   "), i == len(kids) - 1, out)

    def lines(self):
        """The tree, one line per PR: each base branch of a root, then its PRs."""
        out = []
        by_base = {}
        for r in self.roots:
            by_base.setdefault(self.base_of(r), []).append(r)
        for base in sorted(by_base):
            out.append(base)
            rs = sorted(by_base[base], key=self.num)
            for i, r in enumerate(rs):
                self._walk(r, "", i == len(rs) - 1, out)
        return out


def queue(forest, upstream, limit, order=(), exclude=()):
    """Review now (open upstream PRs), the fork PRs ready to send (based on the
    default branch, not upstream yet, not excluded) in send order, and the free slots."""
    nodes = forest.nodes
    review_now = sorted((h for h, n in nodes.items() if "up" in n), key=forest.num)
    exclude = set(exclude)
    ready = [h for h, n in nodes.items()
             if "up" not in n and "fork" in n and n["fork"]["baseRefName"] == forest.fork_default
             and n["fork"]["number"] not in exclude]
    rank = {n: i for i, n in enumerate(order)}
    ready.sort(key=lambda h: (rank.get(nodes[h]["fork"]["number"], len(rank)), forest.num(h)))
    slots = max(0, limit - len(review_now)) if upstream else len(ready)
    return {"review_now": review_now, "ready": ready, "slots": slots}


def json_report(forest, q):
    slots = q["slots"]
    return json.dumps({"tree": forest.lines(), "review_now": [forest.label(h) for h in q["review_now"]],
                       "send_next": [forest.label(h) for h in q["ready"][:slots]],
                       "after_that": [forest.label(h) for h in q["ready"][slots:]],
                       "free_slots": slots}, ensure_ascii=False, indent=2)


def text_report(forest, q, fork, upstream, limit):
    label, ready, slots, review_now = forest.label, q["ready"], q["slots"], q["review_now"]
    tree = forest.lines()
    out = [f"## PR tree ({fork}" + (f" → {upstream}" if upstream else "") + ")\n", "```",
           "\n".join(tree) if tree else "(no open PRs)", "```\n", "## Queue\n"]
    if upstream:
        out.append(f"**Review now** (open upstream: {len(review_now)} of {limit}):")
        out += [f"- {label(h)}" for h in review_now] or ["- none"]
        out.append("")
    out.append(f"**Send next** ({slots} free slot{'s' if slots != 1 else ''}):")
    out += [f"- {label(h)}" for h in ready[:slots]]
    if not ready[:slots]:
        out.append("- none" + (" (no free slot)" if ready else " (no PR has all its parents merged)"))
    if ready[slots:]:
        out.append("\n**After that** (parents merged, waiting for a slot):")
        out += [f"- {label(h)}" for h in ready[slots:]]
    return "\n".join(out)


def settings(a, cfg, ask=gh):
    """Flags, else the config, else the current repo (ASK runs gh)."""
    fork = a.fork or cfg.get("fork") or ask("repo", "view", "--json", "nameWithOwner", "--jq", ".nameWithOwner").strip()
    return {"fork": fork, "upstream": a.upstream or cfg.get("upstream"),
            "author": a.author or cfg.get("author") or fork.split("/")[0],
            "limit": a.limit if a.limit is not None else cfg.get("limit", 2),
            "order": cfg.get("order", []), "exclude": cfg.get("exclude", [])}


def parse_args(argv):
    ap = argparse.ArgumentParser(prog="pr-tree.sh")
    ap.add_argument("--config", default="dev/pr-tree.json")
    ap.add_argument("--fork")
    ap.add_argument("--upstream")
    ap.add_argument("--author")
    ap.add_argument("--limit", type=int)
    ap.add_argument("--json", action="store_true")
    return ap.parse_args(argv)


def main(argv=None, ask=gh):
    a = parse_args(argv)
    cfg = {}
    if os.path.exists(a.config):
        with open(a.config) as f:
            cfg = json.load(f)
    s = settings(a, cfg, ask)

    def prs(repo, extra=()):
        return json.loads(ask("pr", "list", "--repo", repo, "--state", "open", "--limit", "200",
                              "--json", FIELDS, *extra))

    def default_branch(repo):
        return ask("repo", "view", repo, "--json", "defaultBranchRef", "--jq", ".defaultBranchRef.name").strip()

    fork, upstream = s["fork"], s["upstream"]
    fork_prs = prs(fork)
    fork_default = default_branch(fork)
    up_prs, up_default = [], None
    if upstream:
        up_prs = ours(prs(upstream, ("--author", s["author"])), fork.split("/")[0])
        up_default = default_branch(upstream)
    forest = Forest(fork_prs, up_prs, fork_default, up_default)
    q = queue(forest, upstream, s["limit"], s["order"], s["exclude"])
    if a.json:
        print(json_report(forest, q))
    else:
        print(text_report(forest, q, fork, upstream, s["limit"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
