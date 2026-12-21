Mode: Abacus AI background-notify supervision.

This protocol assumes the seat was launched with `bin/fm-abacusai-primary.sh`, which loads the turn-end guard and the pre-tool seatbelts; session start prints a separate hooks warning line when it was not.

When this session owns supervision and away mode is not active:
1. Drain first with `bin/fm-wake-drain.sh`.
   After handling all emitted wakes and reconciling open decisions and unread status lines, run the exact `--ack-through` command printed as `WAKE_ACK_REQUIRED`; until then the work remains durable for idempotent re-handling after interruption.
2. Source `__FM_X_MODE_ENV__` first when Relay is active.
3. First cycle: arm with the abacusai background task, as its own call:

   the `Bash` tool with `run_in_background: true` on:
   `[ -f __FM_X_MODE_ENV_SH__ ] && . __FM_X_MODE_ENV_SH__; exec bin/fm-watch-arm.sh`

4. Trust only the arm's one-line status.
5. `watcher: started ...` or `watcher: attached ...` means a live cycle exists.
   On attach, the background task follows verified identity-matched successors instead of exiting when the first cycle ends.
6. Failure or missing cycle only: `watcher: FAILED ...` means supervision is down; fix and re-arm.
7. After a successful start or attach status, end the turn.
   The background task remains the live wait until it returns an actionable wake or failure.
8. Waiting is silent.
9. Never use shell `&` for firstmate supervision.
10. Never bundle the arm onto another command.
    A shell `&`, a truncating pipe, or bundling is denied automatically by the PreToolUse seatbelt (`bin/fm-arm-pretool-check.sh`).

abacusai re-invokes the agent automatically when the background arm exits.
When that resume arrives:
1. Run `bin/fm-wake-drain.sh` first.
2. Read the arm's output for the reason line only when the drain does not already explain the wake.
3. Handle `signal`, `stale`, `check`, or `heartbeat` using the harness-neutral contract in `AGENTS.md`.
4. Ordinary wake: re-arm the next cycle with the same background `bin/fm-watch-arm.sh` call if the home still needs supervision, as `bin/fm-supervision-lib.sh` defines it.
5. Do not invent a wake from an attach-status line alone.
   Drain the queue and act only on real wake records, the drain's `OPEN DECISIONS` and `UNREAD STATUS` entries, or a real watcher reason line.
   Re-arm attaches to an existing healthy cycle when one is already present and follows its verified successor chain.
   See [`watcher-continuity.md`](../watcher-continuity.md) for the arm-layer successor and clean-close failure contract.

The Stop hook runs `bin/fm-turnend-guard.sh` as a backstop, not the normal wake path.
When it blocks, it compels one continuation per turn; arm the watcher with the background protocol above before ending that turn.

abacusai caps both self-driven paths between typed messages:
- Stop-hook continuations: after 8 in a row since the last typed message, abacusai ends the turn anyway and prints `Stop hooks kept the agent going 8 times in a row, so it stopped anyway.`
- Automatic resumes: after 20 background resumes since the last typed message, or once the background-wake credit budget is spent, abacusai shows `automatic resumes paused (...) · type to continue`.
Either cap only ends the self-driven loop: every wake stays durable in the wake queue, and the next wake or typed message resumes work, as for omp.
After a cap, a typed message's turn drains first and re-arms the watcher before anything else.
