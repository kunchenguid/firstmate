<!-- fm:supervision-protocol:v3 harness=agy -->
Mode: Antigravity Stop-hook-owned supervision.

When this session owns supervision and away mode is not active:
1. Drain first with `bin/fm-wake-drain.sh`.
   After handling all emitted wakes and reconciling open decisions, run the exact `--ack-through` command printed as `WAKE_ACK_REQUIRED`; until then the work remains durable for idempotent re-handling after interruption.
2. Routine watcher arm and re-arm are owned by the Stop hook (`.agents/hooks.json` running `bin/fm-turnend-guard-agy.sh`), never by you.
   By default the hook ends the turn at once and hands the watcher cycle to a detached `bin/fm-agy-rewake.sh` rewaker, so the session stays idle and captain messages can reach the idle composer while supervision waits.
3. An actionable close arrives as a message in this conversation that starts with `firstmate watcher wake`.
   On that wake, run `bin/fm-wake-drain.sh` first and handle it.
   Do not run `bin/fm-watch-arm.sh` after an ordinary wake; the next turn end starts the next background cycle automatically.
   Do not invent a wake from an attach-status line alone; drain and act only on real wake records, the drain's `OPEN DECISIONS` entries, or a real watcher reason line.
4. Antigravity hands its message channel only to tool commands, so when this conversation has no registered channel the hook continues the turn once with a `[supervision-register]` notice.
   Run exactly `bin/fm-agy-rewake.sh register`, reply with one short line, and end the turn.
5. If registration or startup fails, or the home uses the [Antigravity opt-out](../configuration.md#harness-restrictions-and-credentials), the synchronous Stop hook delivers the wake as a `watcher` follow-up.
   On a timed `[supervision-park]` follow-up, end the turn silently to start the next cycle.
6. The Stop hook stands down when nothing needs supervision or when away mode owns it.
7. On a `turn-end-guard` follow-up or message, supervision could not establish a live cycle.
   Inspect the watcher startup path rather than turning the notice into a repeating manual-arm loop; `bin/fm-turnend-guard.sh --agy` enforces a bounded 3-block repair nag before failing open with `{}`.
8. Treat `watcher: started ...` and `watcher: attached ...` in watcher output as proof that one live cycle exists.
   The durable wake queue preserves actionable events between a wake and the next cycle; [`watcher-continuity.md`](../watcher-continuity.md) owns the exact session-lock recovery boundary.
9. Waiting on background supervision is silent: do not send idle progress.

The watcher itself remains `bin/fm-watch.sh`, and `bin/fm-watch-arm.sh` remains the verified arm wrapper that the rewaker (or the fallback park) runs as its own tracked child; a home that runs the supervision host parks on `bin/fm-supervision-host.sh park` in the arm's place.
Re-arm attaches to an existing healthy cycle when one is already present and follows its verified successor chain.
See [`watcher-continuity.md`](../watcher-continuity.md) for the arm-layer successor and clean-close failure contract.
See [`turnend-guard.md`](../turnend-guard.md) for the bounded repair nag and supersession contract.
