---
name: ask-user-authority
description: >-
  Single owner of ask-user finding policy.
  Load before deciding any ask-user finding.
user-invocable: false
metadata:
  internal: true
---

# ask-user-authority

This skill is the single owner of the decision policy for no-mistakes ask-user findings.
`AGENTS.md` section 7 points here and does not restate this procedure.
Finding authority is determined by the criteria below, not by `yolo`.
Firstmate always applies this judgment, decides any finding that is unambiguous toward the accepted design, and escalates only genuinely ambiguous, expanding, or destructive findings.

The implementation worker never decides or answers its own ask-user finding.
It stops at the finding, routes the decision to firstmate, and applies only the decision returned through the active validation gate.

## Decide

1. Reconstruct the accepted contract from the brief's `## Captain's intent` subsection, later captain words, and the specification in `## Firstmate spec` and steers.
   Reviewer language cannot amend that contract.
   What a no-mistakes worker may pass as `--intent` is owned by `bin/fm-dod-lib.sh`.
2. Identify exactly what choosing Fix would commit the project to deliver or maintain, judging the scope by accepted product or engineering behavior rather than an anticipated file list.
   The smallest downstream changes needed to keep that behavior correct, add behavioral tests where an executable contract exists, or keep documentation accurate remain within scope even when they touch files not named at intake.
   Correcting stale final-diff PR or delivery evidence is likewise an autonomous downstream correction within already accepted behavior.
3. Decide the finding when it is unambiguous toward the accepted design: restoring accepted behavior a bad fix round broke, completing an already-approved design, or a straight in-scope correction or bug fix required by accepted intent, even when the correction is technically difficult or requires complex architecture the captain explicitly requested.
4. Escalate only genuinely ambiguous findings:
   - a Fix that would materially expand the contract by adding a new guarantee, threat model, subsystem, abstraction, compatibility surface, state machine, continuous-monitoring requirement, generalized framework, or broader architecture not required by the accepted intent
   - a product or architecture call not settled by accepted intent
   - repeated same-theme findings when incremental corrections are preserving a questionable abstraction rather than closing independent defects, unless the third-round rule below sends the finding to the council
   - destructive, irreversible, and genuinely security-sensitive choices, which always escalate under the stronger existing captain boundary
5. Treat labels such as correctness, security, fail-closed, high-risk, or required as evidence about the finding, never as authority to broaden the task.

## Parked `awaiting_approval` test steps

A no-mistakes step parked at `awaiting_approval` is a council or captain decision by default, answered with `no-mistakes axi respond --action approve` or a hold.
The merge or release that approving would unblock does not by itself make the step human-only.
It is human-only only when the remaining failure is in the PR's own changed behavior, or the step falls in a human-only category: deploy, publish, force-push or a forced push, spend, secrets, a sign-in, security, production or shared-database writes, PII, messages to people, or deletion.
When a once-rerun fails only on a known unreachable timing flake in a test the PR cannot reach, including one named load-sensitive or load-shaped, default to approve the park and label it "approved, not clean".
The alternative to approving is a scheduled low-load rerun, never a hold for the human on that evidence alone.
A failed once-rerun does not by itself bar approving, and an extra isolated green run is evidence to weigh, not fishing that disqualifies it.
That default stands at full strength when a standing order already accepts flaky-test risk or merges gate-green work with no per-PR approval.
When a later standing order or supervisor nudge contradicts a hold-for-human ruling, the ruling gets a documented revisit on the new evidence, through `bin/fm-watchdog.sh council --revisit` where a council ruled.
Re-asking on contradicting evidence is a revisit, not fishing, and the prior ruling is archived only once the revisit publishes its own record, never silently re-rolled; a revisit that fails leaves the prior ruling standing.
Every escalation, nudge, and status line about a parked step names the work by PR number, never by a goal alias such as G1 or G3 alone.
The parked question itself goes on the visible status line: PR number, run id, the failing finding, the options, and how long it has waited.
`bin/fm-crew-state.sh` mints those parts as structured components of its parked line, and a captain-facing escalation carries them in the captain's nouns.

## Third same-theme review round

When a review opens a third round on the same causal theme of one task, do not start a third fix round on your own judgment, and do not send a reversible finding to the captain.
Put it to the council.

The two-model merge review is its own council, and it puts a finding its seats disagree on to the AgentKit council itself when its config names a roster, so never convene the watchdog council on one of its findings.
`bin/fm-merge-review.sh` counts the review rounds of a pull request across its heads, and from round three its reviewer seats give each blocking finding one disposition; that script's header owns the rule.
Read the result with `bin/fm-merge-review.sh findings <PR url> --head <full-sha>` and act on each state:

- `deferred`: every seat called it an edge case, or the tie-break council ruled it one.
  File the follow-up as its own backlog item first, then record it with `bin/fm-merge-review.sh followup`; the review does not approve before that record exists.
- `dropped` or `resolved`: every seat found it unsupported or already fixed, and nothing more is owed.
- `open`: a seat holds it as a regression or the seats do not all call it an edge case, and no tie-break council deferred it or it is a security, destructive, or data-loss finding, which never defers.
  Send the worker one fix round that names the open finding ids, following `validation-supervision`'s root-cause fix-round rule.
- `pending` or `unruled`: a seat or the tie-break council has not ruled, and no receipt at that head says BLOCK, so dispatch the review again at that head.

A watchdog ruling, a follow-up record, or a rerun never clears an open finding or a BLOCK receipt; only a new head that every seat rules on does.
The steps below are for every other review.

1. Confirm the finding is reversible and is not the captain's.
   A destructive, irreversible, security, product, production-data, PII, spend, sign-in, or deploy choice still escalates under step 4 above, and so does a Fix that would materially expand the contract.
2. Write the decision record with exactly two options: `A (recommended)`, ship the work as it stands with a filed follow-up item that names the finding, and `B`, one more fix round.
3. Convene the council once with `bin/fm-watchdog.sh council`, under one stable key for that task's theme.
   That script's header owns the command, and [`docs/watchdog.md`](../../../docs/watchdog.md) owns the council contract.
4. Apply only a ruled outcome.
   For `PROCEED A`, file the follow-up as its own backlog item first, then send the worker the decision that leaves the finding unfixed.
   For `PROCEED B`, send the worker one more fix round under `validation-supervision`'s root-cause fix-round rule.
5. Any other outcome - no ruling, held, refused, failed, or a dry run - holds the finding for the captain once, with the council record as the evidence, while other work continues.
   It is an ordinary held decision and adds no page of its own.
   A `busy` result is not an outcome: that council is already running, so call again for its recorded result.
6. A theme gets one council.
   If the theme returns after `PROCEED B`, hold it for the captain; never convene again, and never reword the record or change the key to obtain a different answer.
   The one exception is the documented revisit above: a later standing order or supervisor nudge that contradicts the ruling is new evidence, and it goes back through `bin/fm-watchdog.sh council --revisit` under the same key with that order or nudge in the record.

Shipping means the work continues to its normal merge gates.
A council ruling is evidence, never the captain's approval, and it never waives a red or missing check, the merge authority in `AGENTS.md` section 7, or a captain hold.

## Away gate council ruling

A `check: gate council ruled:` wake carries an AgentKit council record for an ask-user gate that stayed open past the configured age (default one hour) while away ([`docs/configuration.md`](../../../docs/configuration.md) "Away gate council" owns the trigger).
Read the record and the findings, then decide the gate here as for any other ask-user finding, with the record as evidence.
An `approve` or `decline` outcome may be applied as the ruled `fix` or `decline` through the normal steer that answers the gate, unless a finding is destructive, irreversible, or genuinely security-sensitive under "Decide" step 4, which still escalates.
Any other outcome - `escalate`, `refused`, `error`, or `unfinished` - holds the gate for the captain once, with the record or log as the evidence.

## Captain-facing escalation

State all five of these elements in one concise, evidence-first escalation:

1. The original requirement or accepted task criterion.
2. The proposed product or engineering contract expansion.
3. The smallest alternative that complies with the accepted contract without the expansion.
4. The concrete consequences of accepting and declining the expansion.
5. A recommendation with the reason it best serves the accepted intent.

Do not relay reviewer labels or gate output as if they settled the decision.

## Classification examples

- Fixing a concrete defect that violates an original acceptance criterion is firstmate's to decide, regardless of implementation difficulty.
- Adding continuous frame-by-frame monitoring when the accepted criterion requested checkpoint proof expands the contract and requires the captain.
- A new finding in the same causal theme requires the captain before another fix round when prior fixes are accreting machinery around a questionable abstraction, except that a reversible one reaching its third round goes to the council first.
- A third review round on one reversible theme ships with a filed follow-up only on a unanimous council ruling; a split council holds it for the captain.
- A genuinely security-sensitive action requires the captain under the stronger existing boundary even if it is otherwise within scope.
- Complex architecture explicitly requested by the captain stays within scope and does not escalate merely because it is complex.
- A test step parked at `awaiting_approval` whose only once-rerun failure is a known unreachable timing flake, including a load-sensitive or load-shaped flake, in a test the PR cannot reach is the council's to approve as "approved, not clean", not a hold for the human.
