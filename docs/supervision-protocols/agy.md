<!-- fm:supervision-protocol:v3 harness=agy -->
Mode: Antigravity Stop-hook-owned supervision.
agy loads only the first 24,000 bytes of `AGENTS.md`, so the session-start hook injects the rest as an `AGENTS.md, continued.` message beside the digest; it is part of your operating contract and carries the same authority.

When this session owns supervision and away mode is not active:
1. Drain first with `bin/fm-wake-drain.sh`.
   After handling all emitted wakes and reconciling open decisions, run the exact `--ack-through` command printed as `WAKE_ACK_REQUIRED`; until then the work remains durable for idempotent re-handling after interruption.
2. Routine watcher arm and re-arm are owned by the Stop hook (`.agents/hooks.json` running `bin/fm-turnend-guard-agy.sh`), never by you.
   By default, Antigravity runs that hook synchronously and awaits it, so every turn end while supervision is needed parks the turn boundary open on one home-scoped watcher cycle, with no model command and no model tokens spent while parked.
   When the home opts in with [the Antigravity async flag](../configuration.md#harness-restrictions-and-credentials), the Stop hook ends the turn at once and hands the watcher cycle to a detached `bin/fm-agy-rewake.sh` rewaker so the session stays idle and captain messages can reach the idle composer while supervision waits.
3. An actionable close wakes you as a follow-up turn carrying the `watcher` operational kind when the park emits `{"decision":"continue","reason":"..."}`, or as a message in this conversation that starts with `firstmate watcher wake` when the opt-in rewaker is active.
   On that wake, run `bin/fm-wake-drain.sh` first and handle it.
   Do not run `bin/fm-watch-arm.sh` after an ordinary wake; the next turn end starts the next cycle automatically when supervision is still needed.
   Do not invent a wake from an attach-status line alone; drain and act only on real wake records, the drain's `OPEN DECISIONS` entries, or a real watcher reason line.
4. In the default synchronous park, the hook checks its tracked child every `FM_AGY_PARK_POLL` seconds (default 2) and waits on it under the 28800-second hook timeout, so an idle cycle spends no turn.
   Only when the optional `FM_AGY_PARK_TIMEOUT` bound is set and passes without a wake does it stop the child and return `{"decision":"continue","reason":"..."}` carrying `[supervision-park]`; end the turn briefly so the next turn boundary parks again.
   When nothing needs supervision, away mode owns it, or the park closed beside a verified healthy watcher, the hook returns `{}` and allows normal turn completion.
   When `.executionNum` reaches the loop ceiling (`FM_AGY_TURNEND_LOOP_CEILING`, default 180) while supervision is still needed, the hook returns one `FIRSTMATE SUPERVISION FOLLOW-UP CEILING REACHED` notice; drain and handle queued wakes yourself, and past the ceiling the hook returns `{}`.
   Only normal turn completions with `.terminationReason == "NO_TOOL_CALL"` trigger supervision; other termination reasons pass through with `{}`.
5. The captain keeps control while the hook is parked.
   A message sent while parked supersedes the older park through `state/.agy-park-owner`, making the older park stand down cleanly with `{}` without emitting duplicate wakes.
6. When the home opts in to the detached rewaker, Antigravity hands its message channel only to tool commands, so when this conversation has no registered channel the hook continues the turn once with a `[supervision-register]` notice.
   Run exactly `bin/fm-agy-rewake.sh register`, reply with one short line, and end the turn.
   If registration or rewaker startup fails, execution falls back to the synchronous Stop-hook park.
   If a background wake send fails or times out, the rewaker retries with bounded backoff while keeping the wake queued; if retries are exhausted, it queues a durable `agy-rewake-delivery` check wake, clears the channel so the next turn end re-prompts `[supervision-register]` with the failure notice, and surfaces the failure to the captain.
7. On a `turn-end-guard` follow-up or message, supervision could not establish a live cycle.
   Inspect the watcher startup path rather than turning the notice into a repeating manual-arm loop; `bin/fm-turnend-guard.sh --agy` enforces a bounded 3-block repair nag before failing open with `{}`.
8. Treat `watcher: started ...` and `watcher: attached ...` in watcher output as proof that one live cycle exists.
   On attach, the arm follows verified identity-matched successors instead of exiting when the first cycle ends.
   The durable wake queue preserves actionable events between a wake and the next cycle; [`watcher-continuity.md`](../watcher-continuity.md) owns the exact session-lock recovery boundary.
9. Waiting on hook-owned or background supervision is silent: do not send idle progress.

The watcher itself remains `bin/fm-watch.sh`, and `bin/fm-watch-arm.sh` remains the verified arm wrapper that the Stop hook (or the opt-in rewaker) runs as its own tracked child; a home that runs the supervision host parks on `bin/fm-supervision-host.sh park` in the arm's place.
Re-arm attaches to an existing healthy cycle when one is already present and follows its verified successor chain.
See [`watcher-continuity.md`](../watcher-continuity.md) for the arm-layer successor and clean-close failure contract.
See [`turnend-guard.md`](../turnend-guard.md) for the bounded repair nag and supersession contract.
