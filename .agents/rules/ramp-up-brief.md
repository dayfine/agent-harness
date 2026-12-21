---
trigger: model_decision
description: Read before the first run on a scarce device for a new kind of problem, and when a gate refusal names a brief.
harness: reusable
---

# Ramp-up brief — one page before the first probe on a new kind of problem

Scarce runs are wasted fastest on a problem nobody has framed: no cheaper
tier, no graded number, no way back to the hard spot. So a new problem class
gets a one-page brief before its first probe or verification run. A script
checks the brief and gate rule G6 (`scarce-runs.md`) asks for it. The human
reads briefs now and then; nothing waits for that review.

## When a brief is needed

For a new **problem class**: a kind of target that needs its own approach, for
example the first backtest on live data after a series on recorded data. One
more target of a known kind is not a new class: add it to that brief's
`targets`. Kinds that were known before briefs go in `SCARCE_BRIEF_EXEMPT`.

## What comes first

`baseline` and `recording` runs need no brief, so the resource is not idle
while the brief is written. Use them to measure where things stand, to record
what the resource does, and to get one demonstration by hand or from a
known-good source. Parts 3 to 5 of the brief come from these runs.

## What it holds

`sh dev/lib/brief-check.sh new <class> --targets '<globs>' --resource <r>`
starts one from `dev/ramp-up-brief-template.md`. When `brief-check.sh check`
passes, set `status: checked`: only then does the brief cover its targets.

| | part | why |
|---|---|---|
| 1 | the acceptance verifier, its cost per run, the scarce resource | every plan is priced in runs |
| 2 | each cheaper tier: what it can and cannot test, and the one check that it predicts the tier above | a tier that does not predict the next one is not evidence |
| 3 | the state a run can read cheaply, and the recorder | every scarce run leaves data that a cheaper tier can reuse |
| 4 | a recorded demonstration | a failed run is compared with a run known to be right |
| 5 | the graded number, and whether higher or lower is better | pass or fail alone says little at a low pass rate |
| 6 | the restore point and its replay cost | a run starts at the hard spot, not at the beginning |
| 7 | the budget, the stop rules beyond the gate's, what is asked of the human at a park | the stop is decided before the streak, not during it |

## Keeping it true

- A cheaper tier that passed where the scarce verifier failed is untrusted: correct part 2 before the next probe.
  When gate rule G7 marks a tier untrusted, update that tier's `Predicts above:` line in the same change.
- When the graded number changes, update part 5 in the same change.
- After a streak stop on a class with no brief (an exempt kind, or G6 off),
  the re-plan must be the brief: write it, then name it in the `replan` note.
- A reviewer can check: every probed target has one checked brief or an exempt pattern, and what the brief points at exists.
