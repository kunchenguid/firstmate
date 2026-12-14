Mode: Droid secondmate protocol reference.

This protocol applies only to a local Droid secondmate on the Orca route, rendered for a home with a valid parent binding.
Droid primary, worker, and remote secondmate sessions cannot select this protocol.

The parent home owns supervision for this home.
Its watcher keeps this home's watcher running in managed hold, so crew events reach this home's durable wake queue even while this session is busy, and it alone rings this terminal.
Do not arm a watcher, start a foreground wait, or poll from this session.
Ordinary parent mail stays in the original steering inbox; the parent watcher queues a wake in this home that names that record.

Launch and relaunch admit a Droid secondmate only after a read-only check of the Orca backend, this protocol, operator hook policy, a ready local Orca runtime, and a runnable Droid binary.
A refused relaunch leaves the running mate untouched.
A launch becomes deliverable only after its own generation's Stop hook acknowledges and the parent records this terminal's incarnation and Droid process.
A failed handshake leaves the replacement undeliverable while this home and its pending wakes stay in place.

Delivery requires the current local Orca terminal incarnation, the recorded Droid process in that terminal's session tree, a current-generation idle hook record, and an empty composer.
The parent watcher fences delivery against lifecycle changes and rings each pending row at most once per generation; a replacement generation may ring the same pending row.

When the wake ring arrives, run `bin/fm-wake-drain.sh` and handle the queued events and any referenced unread steering records.
Move a handled steering record to the parent inbox's `handled/` directory before running the exact `WAKE_ACK_REQUIRED` acknowledgement.
Apply the routed-work and return-channel rules in `data/charter.md`, then end the turn.
If delivery or drain fails, leave pending wakes in place and report the failure to the parent.
