---
name: validation-supervision
description: Load when a ship starts or already has an active no-mistakes validation run, including a mid-run requirement change or finding, and before deciding or answering any ask-user finding.
user-invocable: false
metadata:
  internal: true
---

# Validation supervision

For a no-mistakes ship, the worker starts validation itself right after its implementation commit, announced by a `working:` handoff line under its Definition of done, so firstmate sends no go.
Steer it to start validation, using the harness invocation owned by `harness-adapters`, only when it has not started: it stopped after committing, or an older brief's pre-validation `done:` handoff is waiting with no run attributed to the task.
The task worker that starts a no-mistakes run drives the pipeline and owns every `no-mistakes axi run` and `no-mistakes axi respond` call through the next gate or outcome.
For a named PR check outside that worker-owned run, firstmate arms the check watch and the paused worker does not poll; `process-event-sources` owns its lifecycle and historical-result revalidation.
Firstmate never invokes `no-mistakes axi respond` for a crew-owned run.
`bin/fm-dod-lib.sh` owns the worker-side `--intent` contract.
Every lane listens for its park events: when a crew-owned run is working and `bin/fm-procevent.sh list` shows neither a `task:<id>/listening` nor a `task:<id>/round-open` owner for that task's no-mistakes source (an absent row or `task:<id>/dead` counts as not listening), steer the worker to arm its completion listener under its Definition of done, so a parked gate reaches it within minutes.
Once validation starts, prefer routing new requirements to follow-up work rather than expanding the current task, unless a new requirement completely invalidates the work being validated; however, the smallest downstream changes needed to keep already accepted product or engineering behavior correct, add behavioral tests where an executable contract exists, or keep documentation accurate remain within the current task even when they touch files not named at intake, and corrections required to satisfy already accepted intent are not new requirements.

Only a current, explicit captain instruction that completely invalidates the work being validated keeps the task with the same worker instead of routing it to follow-up work or handing it to a replacement.
That worker cancels the active run through no-mistakes axi's supported abort command and confirms through axi status that the run has stopped before changing any code.
The worker then follows `branch_sync.next_action` from structured axi status: use axi sync's supported guarded recovery only when its code is `recover_custody`, and otherwise proceed only when structured status confirms that branch ownership is already returned and no recovery is required.
Custody recovery settles branch ownership, not content: the worker must replace the obsolete work from the correct pre-invalidation base rather than building on top of the recovered-but-obsolete head, keeping the obsolete run's own pipeline-fix commits out of what gets validated and shipped.
Apart from that single supported abort, do not hand-edit, commit, restart, or start a second validation run while the obsolete run still owns the branch.
Once ownership is settled, validate exactly once against that final head so no obsolete or intermediate head is ever treated as authoritative.
Outside that supersession sequence, `bin/fm-pr-resync.sh <task-id> <worktree> <branch>` is the one owner for a branch stale or diverged against the pipeline's published head; steer the worker to it and never relay hand-run archive, reset, or sync steps.

An ask-user finding returns as `needs-decision`; firstmate loads `ask-user-authority` and either decides or escalates per that skill.
Send the same worker one exact decision naming the decision key, step, action, affected finding IDs, instructions where needed, and exact response command, passing `--resolve-key` so the worker's open decision record closes at answer time.
Cover every finding the gate holds in that one response command - your decision on the ask-user IDs plus the worker's choice for every other finding from its snapshot's `other:` line, through `--findings` and `--ignore` - so one fix round settles them all.
Include `--instructions` (or `--instructions-file`) reinforcing `bin/fm-dod-lib.sh`'s fix-round rule: name each finding's root cause before fixing, search the whole change for every instance of that root cause, fix all of them in the same round, and list the fixed instances in the round report.
Relay a captain's answer in the captain's words and append those words to the brief's `## Captain's intent` as AGENTS.md section 7 requires, so this worker or any replacement carries it into a later run's `--intent`.
Require the matching `resolved` event, forbid `--yes`, and require the worker to process every synchronous return until completion or a genuinely new escalation.
Resume fleet supervision immediately after the decision lands.

Judge validation by the resolved state line from [`bin/fm-crew-state.sh`](../../../bin/fm-crew-state.sh), whose header owns outcome mappings and CI-monitor/daemon exceptions, never by shell liveness, the last status event, or a raw run record.
Workers parked at approval or fix-review must follow the active gate help.
A worker hand-editing, committing, aborting, or restarting during an active validation run duplicates pipeline ownership outside the supersession sequence above; steer it back to the gate response flow.
The worker reports the PR when CI first becomes green rather than waiting for merge monitoring to finish.

When a covered merge review blocks the PR, steer the fix round with the open finding ids from `bin/fm-merge-review.sh findings <PR url> --head <full-sha>`, so the worker and the next round's reviewers name the same findings.
Require the worker in that steer to follow `bin/fm-dod-lib.sh`'s fix-round rule: name each finding's root cause before fixing, search the whole change for every instance of that root cause, fix all of them in that same round rather than only the flagged line, and list the fixed instances in its round report.
From the third review round, `ask-user-authority` "Third same-theme review round" owns what each finding state requires.
