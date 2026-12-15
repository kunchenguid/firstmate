#!/usr/bin/env bash
# fm-handoff-ack.sh <nonce> <sha256-read-from-document>
# Run by the successor after reading the handoff, BEFORE session-start.
# Writes the ack owned by fm-handoff-lib.sh, then requests the serialized
# one-time transfer in fm-lock.sh. Every rejection emits handoff_reject and
# arms the check that ends a late successor (bin/fm-reset-audit.sh arm).
# A predecessor proven dead yields the ordinary stale takeover, recorded as
# handoff_ack reason=stale_takeover rather than lock_transferred.
# The ack also keeps the claim's handoff path and predecessor pid, start, and
# endpoint, so the predecessor's self-exit stays bound to this nonce after the
# claim is retired. The ack never closes or signals the predecessor: after the
# committed transfer the predecessor's own bin/fm-handoff-launch.sh ends its
# session through bin/fm-handoff-close.sh. A stale takeover closes nothing.
set -eu
umask 077
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:?FM_HOME must name the handoff home}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-handoff-lib.sh
. "$SCRIPT_DIR/fm-handoff-lib.sh"
nonce=${1:-}
# A reject records this successor's harness pid (0 when it cannot be read)
# and that process's identity digest (ident=, omitted when it cannot be read):
# bin/fm-handoff-reconcile.sh closes a late successor's terminal only when
# that pid is still live inside the terminal's own session and is still the
# same process.
reject() {
  local rpid rident
  # shellcheck disable=SC2119 # Intentional 0-arg call: compute ancestry pids, do not pass reject's reason.
  rpid=$(fm_session_lock_anchor_pid 2>/dev/null | head -n 1) || rpid=0
  rident=$(fm_handoff_pid_ident "$rpid") || rident=''
  fm_handoff_event handoff_reject "$nonce" 0 "$rpid" "$(fm_handoff_endpoint_handle || true)" "$1" "$rident"
  FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-reset-audit.sh" arm --if-needed >/dev/null 2>&1 || true
  exit 1
}
case "$nonce" in ''|*[!a-f0-9]*) reject invalid_nonce ;; esac
claim="$STATE/.handoff-pending"
[ -f "$claim" ] && [ ! -L "$claim" ] || reject missing_claim
claim_held=0
trap '[ "$claim_held" -eq 0 ] || fm_lock_release "$STATE/.lock.acquire"' EXIT
deadline=$(jq -er '.deadline | numbers' "$claim") || reject invalid_claim
remaining=$((deadline - $(date +%s)))
[ "$remaining" -gt 0 ] || reject expired_claim
fm_lock_acquire_wait_max "$STATE/.lock.acquire" "$remaining" || reject claim_busy
claim_held=1
[ "$(jq -r .nonce "$claim")" = "$nonce" ] || reject stale_nonce
[ "$(date +%s)" -lt "$(jq -r .deadline "$claim")" ] || reject expired_claim
[ "$(cat "$STATE/.lock")" = "$(jq -r .predecessor_pid "$claim")" ] || reject ownership_changed
sha=$(jq -er .sha256 "$claim") || reject invalid_claim
doc=$(jq -er .handoff "$claim") || reject invalid_claim
[ "${2:-}" = "$sha" ] && [ "$(fm_handoff_hash "$doc")" = "$sha" ] || reject hash_mismatch
export FM_HANDOFF_NONCE="$nonce"
pid=$(fm_handoff_anchor_pid) || reject no_harness
[ "$pid" != "$(jq -r .predecessor_pid "$claim")" ] || reject predecessor_ack
fm_harness_pid_alive "$pid" || reject no_harness
handle=$(fm_handoff_endpoint_handle) || reject no_terminal
case "$handle" in ''|*[!A-Za-z0-9_.:%-]*) reject no_terminal ;; esac
start=$(fm_session_process_start "$pid") || reject no_harness
tmp=$(mktemp "$FM_HOME/data/.handoff-ack.XXXXXX") || reject write_failed
jq --arg nonce "$nonce" --arg sha "$sha" --arg handle "$handle" \
  --arg start "$start" --argjson pid "$pid" \
  'if .nonce != $nonce then error("stale claim") else
    {version:1,nonce:$nonce,sha256:$sha,harness_pid:$pid,fm_lock_pid:$pid,harness_start:$start,terminal_handle:$handle,
      handoff,predecessor_pid,predecessor_start,
      predecessor_backend:(.predecessor_backend // null),predecessor_terminal:(.predecessor_terminal // null)} end' \
  "$claim" > "$tmp" 2>/dev/null || { rm -f "$tmp"; reject stale_nonce; }
mv "$tmp" "$FM_HOME/data/handoff-ack-$nonce.json"
fm_lock_release "$STATE/.lock.acquire"
claim_held=0
lock_out=$(FM_HANDOFF_NONCE="$nonce" bash "$SCRIPT_DIR/fm-lock.sh") || reject lock_refused
reason=lock_transferred
case "$lock_out" in *handoff_takeover=stale_takeover*) reason=stale_takeover ;; esac
fm_handoff_event handoff_ack "$nonce" 0 "$pid" "$handle" "$reason"
