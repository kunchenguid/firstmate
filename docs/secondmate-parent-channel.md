# Secondmate parent channel

This note records why a secondmate home's captain-facing outcomes are delivered by scripts instead of by the mate model, and which script delivers each one.
`bin/fm-parent-channel-lib.sh` owns the channel contract: where the channel lives, how a line is appended, and the return codes every publisher shares.
[`remote-secondmates.md`](remote-secondmates.md) owns the transport that carries the remote form of the channel back to the parent.

## The problem

A secondmate is a firstmate in its own home, and nobody reads its chat: the captain and the main firstmate see only what is appended to the parent channel.
On 2026-09-02 four outcomes across two mate homes never reached the captain.
The watcher had delivered the parent's request within a minute each time, the mate did the work, and then the mate addressed "captain" in its own chat instead of appending to the channel.
The cause is structural rather than a one-off lapse: the mate can satisfy the [address rule in `AGENTS.md`](../AGENTS.md#firstmate) in local chat while missing the charter's later return-channel instruction.
The captain's framing of the requirement was: "the root problem is not specific to PRs, right? it looks like any message or outcomes from second mates can miss. we need to make sure our fixes are addressing this in a principled, fundamental way, not surgically treating the symptoms of just this PR update miss."
A PR-ready report was the observed symptom, but a finding, a decision, a blocker, and a failure all fail the same way, because every one of them depended on the mate model remembering to write one line.

The design goal is therefore: the parent channel must not depend on the model remembering to write to it.

## The design

The delivery rule has one sentence: the scripts report facts, the mate reports judgement.
Every captain-facing outcome that leaves durable evidence in the mate home is published on the channel by the script that records that evidence, at record time or on the next supervision poll, and the charter reserves the mate's own appends for judgement.

| Outcome | Durable evidence in the mate home | Published by |
|---|---|---|
| Ship child no-mistakes ready note (the report sentence replaces it when the note's own ready URL is GitHub-shaped or a check-result note carries any GitHub-shaped `/pull/<n>` token; otherwise the child's own note) | the child's `done:` line; `pr=`/`pr_head=` in the child's record once registered | `bin/fm-inactive-reconcile.sh` on the next poll relays the report sentence under those conditions with the recorded `pr=` (or, under [`config/pr-register-scan`](configuration.md#pr-registration-scan-configpr-register-scan), when the status log named the recorded `pr=`, the replacement pull request the terminal ready line names) and `pr_head=` only when that pull request is the record's own; otherwise it relays the child's own note; without [`config/pr-register-scan`](configuration.md#pr-registration-scan-configpr-register-scan), a report sentence with no recorded `pr=` carries a link only from the exact scrape shapes `done: PR <url>` or `done: PR <url> checks green`; `bin/fm-pr-check.sh` publishes the readiness line at registration with the canonical URL, or after the green report when [`config/ready-after-green`](configuration.md#pr-ready-line-after-green-configready-after-green) is set |
| Scout child findings | the child's `done:` line plus `data/<child>/report.md` | `bin/fm-inactive-reconcile.sh` on the next poll, with the report pointer |
| Child failed | the child's `failed:` line | `bin/fm-inactive-reconcile.sh` on the next poll |
| Child decision escalated to the captain | the task held for the captain in the mate backlog | `bin/fm-captain-hold.sh hold`, and its answer by `answer` |
| PR merged | the merge poll or the mate's own merge | `bin/fm-merge-outcome-lib.sh` |
| Child leaving the home | its final ledger line | `bin/fm-teardown.sh`, which refuses to remove the child while that line is undelivered |
| Child ended silently | terminal current state with a silent ledger | the existing inactive-outcome scan in `bin/fm-inactive-reconcile.sh` |
| Answer to a marked request | a correlated line guarded by the pending-reply record | `bin/fm-secondmate-report.sh`, which resolves the parent channel from the mate home; the pending-reply guard repairs a line stranded in the local mate's same-basename status file before recovery or escalation; [opt-in child results](configuration.md#correlated-reply-child-state-configreply-child-state) can accompany the answer |
| An outcome that exists only in the mate's reasoning | none | the charter and the `AGENTS.md` carve-outs only |

A no-mistakes ship `done:` whose terminal note is a readiness claim, such as `PR <url>` or `PR <url> checks green`, is relayed as what the mate home can see without reading the forge: that the child reported a pull request, plus the head the child recorded in `pr_head=` when the relayed pull request is the one the child's record names in its own `pr=`, never another pull request's head. The report sentence replaces the note when the note's own ready URL is GitHub-shaped, or when the note is a check-result note carrying any GitHub-shaped `/pull/<n>` token, even if the readiness claim is about another forge's change or is not about that pull request; otherwise the child's own note is relayed, including a readiness note from another forge (GitLab, Gerrit, Forgejo), an external review hand-off, or an outcome note, unless one of those conditions applies. The line keeps the `pr=` the record holds; under [`config/pr-register-scan`](configuration.md#pr-registration-scan-configpr-register-scan), when the status log has named the recorded `pr=`, a terminal ready line that names a different pull request replaces it, and the relay publishes that replacement without a `pr_head=` because it is not the record's own. Without that opt-in, when the record holds no `pr=`, a report sentence carries a link only when the terminal ready line matches the exact scrape shapes `done: PR <url>` or `done: PR <url> checks green`, optionally carrying an emission tag; a punctuated or prose-annotated ready note is relayed as the fixed sentence with no link, because the scrape is not punctuation- or prose-tolerant, and the relay never takes a link from any other prose. It is never itself a readiness signal, because readiness is decided at that child's registration from the live forge state (`bin/fm-pr-check.sh`), not from this record; the relay therefore repeats no readiness wording of its own. Re-verifying a child's pull request from the parent home is a deliberate non-goal: it would need a live forge read inside reconciliation, which buys a network dependency and a second verification loop in the supervisor and belongs to no part of this reporting contract.
The ledger delivery reads files, plus a local git reachability check on a ship `done:` with no delivery record yet (`bin/fm-dod-lib.sh`): it calls no harness, no forge, and no current-state reader, so it is identical for every harness and runtime backend.
Each delivery is keyed with the first eight hexadecimal characters of its receipt fingerprint and uses the shared append contract above, and the ledger path reuses the inactive scan's per-fingerprint receipts, so a replayed poll or restart cannot deliver an event twice while a genuinely new terminal event is delivered again.
A duplicate line is harmless and a missed one is not, so the mate may still append its own judgement about a delivered outcome, and the parent reads the script's line as the fact and the mate's line as commentary.
For marked replies, the report helper accepts no caller-selected destination and uses the channel resolver for both local and remote homes; its script header owns the exact invocation contract.
The pending-reply guard may restate only the correlated line from a local mate's `state/<mate-id>.status` onto the parent channel, which repairs the common parent-home versus mate-home mixup without accepting arbitrary mate-home sightings as acknowledgement.
Other correlated mate-home status lines remain wrong-home evidence, while a remote home's routed `state/parent-replies.status` is already the parent channel and is not classified as wrong-home.
The mate home's own status scans treat that remote channel the same way: `status_scan_parent_channel_exclude` in `bin/fm-classify-lib.sh` resolves the outbound path through the same `bin/fm-parent-channel-lib.sh` binding, and the watcher's signal scan and heartbeat backstop, the away-mode daemon's catch-all scan, and the fleet-wide folds skip exactly that resolved path, never a file name.
The remote reply adapter already mirrors every channel line into the parent home, so folding the channel again here would only spin spurious wakes and a phantom `parent-replies` task, while a `parent-replies.status` in a main home or in a local mate is an ordinary task log that keeps folding and waking.
A missed-reply escalation includes the complete first sighting path and line number in readable shell-escaped form.
A correlated reply answers the request, not the work behind it.
[Correlated reply child state](configuration.md#correlated-reply-child-state-configreply-child-state) describes the optional record path and its separate parent and secondmate opt-ins.

## What is deliberately not built

- No mirror of the mate's chat: chat can mix outcomes with other conversation, so choosing which sentence is an outcome would itself be model behavior, and every harness exposes turn text differently.
- No threshold escalation of a child's open decision or blocker: a decision the mate escalates is a captain hold, which is published; a decision the mate neither answers nor escalates is a supervision-quality question, separable from channel delivery.
- No second watcher or standalone scanner: a lightweight ledger pass runs inside the secondmate's [inactive-outcome scan](architecture.md#event-driven-supervision) and reuses its receipts and upstream append.
- No orphan lifecycle: teardown refuses instead of removing an undelivered outcome, the same way it refuses on other unlanded conditions.

## Regression coverage

`tests/fm-inactive-reconcile.test.sh` covers the ledger delivery against real ledgers with no harness: immediate done and failed delivery with the relay sentence or the child's note, PR, mode, posture, and report pointer, the recorded head named only beside the pull request the record pairs it with, once-only delivery across polls, a ship `done:` withheld while its named head exists only in the worker copy, a pending one still delivered after teardown removes that copy, a line still being appended, later routine status prose not minting a fresh parent event because the inactive receipt identity binds structured fields only, the remote route, the yield of the inactive path to a terminal ledger, and the real watcher poll driving it.
`tests/fm-captain-hold-lifecycle.test.sh` covers a mate home publishing a hold, its answer, and a distinct occurrence on re-hold, and a main home publishing nothing.
`tests/fm-pr-merge.test.sh` covers the PR-ready line at registration and the merge outcome's upward report.
`tests/fm-teardown.test.sh` covers teardown delivering a relayed ship `done:` line for a child that reported a pull request, and refusing when the channel cannot be written.
It also covers the registration-time ready line and its withholding until checks are green under `config/ready-after-green`.
`tests/fm-brief.test.sh` pins the charter's channel rule.
`tests/fm-pending-reply.test.sh` covers helper-selected local routing, remote-channel classification, same-basename restatement before false escalation, readable wrong-home diagnostics, the rule that arbitrary mate-home sightings never acknowledge a reply, default compatibility with existing settings, and the opted-in child result recorded on a correlated reply, including unfinished and finished children, missing or hand-written results, a routine resolution that appends no parent line, and an escalation close note that repeats the recorded child result.
`tests/fm-parent-channel-scan-exclusion.test.sh` covers the home-shape-aware scan exclusion against real remote, main-home, and local-mate fixtures: the watcher signal scan, both heartbeat backstops, the fleet-wide folds, and the real `fm-wake-drain.sh` end to end.

## Live verification

[`verification/secondmate-parent-channel.md`](verification/secondmate-parent-channel.md) records the dated live run: real tmux panes, both real watchers re-armed after each wake, and no model, with every delivered parent line and the parent wake it produced.
