---
harness: template
class: <problem-class>
targets: <glob>, <glob>
resource: <resource>
status: draft
---

# Ramp-up brief: <problem-class>

One page, written before the first probe or verification run on a new kind of
target. Replace every `<...>`, run `sh dev/lib/brief-check.sh check`, then set
`status: checked`. Keep the labels: the check reads them. Baseline and
recording runs need no brief. Rule: `.agents/rules/ramp-up-brief.md`.

## 1. Acceptance verifier

What decides that a target is done, and what one run of it costs.

- Accepted when: <the result that counts as accepted>
- Cost per run: <minutes, money or tokens for one run>
- Scarce resource: <the device, job slot or seat a run occupies>

## 2. Cheaper tiers

Each tier under the verifier, cheapest first. Keep the tiers or the `None:` line, not both.

- Tier: <name of the tier and the cost of one run>
  - Can test: <what a pass at this tier shows>
  - Cannot test: <what it cannot show>
  - Predicts above: <the one check that shows it predicts the tier above, and its last result>
- None: <why there is no cheaper tier>

## 3. Readable state and recorder

What a run can read cheaply while it runs, and what it leaves behind.

- Readable state: <what is read during a run, and how>
- Recorder: <what every scarce run saves for reuse, and where>

## 4. Ground truth

One recorded run that is known to be right.

- Demonstration: <a recorded run by a human or a known-good source, and where it is>

## 5. Graded number

What one run reports besides pass or fail.

- Graded number: <the number and its unit>
- Better is: <higher or lower>

## 6. Restore point

How a run gets back to the hard spot without replaying what already works.

- Restore point: <the shortest way back to the hard spot>
- Replay cost: <time or runs from the restore point to the hard spot>

## 7. Stop rules and budget

When work on this class stops, and what is asked of the human then.

- Budget: <runs or hours>
- Stop: <conditions beyond the gate's defaults>
- Escalate: <what is asked of the human at a park>
