Mode: Claude Stop-hook-owned supervision.

When you own supervision and away mode is inactive:

1. Drain first with `bin/fm-wake-drain.sh`, including on `Stop hook feedback` (`signal:`, `stale:`, `check:`, or `heartbeat`).
   Read every row, including OPEN DECISIONS, UNREAD STATUS and RECORD DIVERGENCE.
   Handle the wakes, reconcile those entries, then run the exact generation-bound `--ack-through` command printed as `WAKE_ACK_REQUIRED` once.
   Until then, interrupted work remains durable for idempotent re-handling.
2. On an attach-status line alone, still drain; act only on drain entries or a real watcher reason.
   `watcher: started` and `watcher: attached` confirm a live cycle only.
   Leave all arming to the Stop hook at turn end.
   Wait silently while parked.
3. On the one `firstmate watcher auto-arm FAILED` notice, drain and inspect the failure.
   If the hook fails to claim the home or exhausts recovery, follow the emitted repair guidance and inspect hook registration and watcher startup before ending the turn.

See [watcher continuity](../watcher-continuity.md#claude-stop-hook) for ownership and cycle handling, and the [turn-end guard](../turnend-guard.md#guard-predicates) for the Stop and mid-turn checks.
