#!/usr/bin/env bash
# Claude permission-request events through the busy writer and durable watcher.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

# shellcheck source=bin/fm-classify-lib.sh
. "$ROOT/bin/fm-classify-lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-claude-permission)
EV="$ROOT/bin/fm-busy-event.sh"
PAYLOAD='{"hook_event_name":"PermissionRequest","session_id":"s1","tool_name":"Bash","tool_input":{"command":"cat example"}}'

request() {
  printf '%s' "$PAYLOAD" | "$EV" permission-request "$1" t1 --gen "$2"
}

watch_checkpoint() {
  local state=$1 fakebin=$2
  PATH="$fakebin:$PATH" FM_HOME="${state%/state}" FM_STATE_OVERRIDE="$state" \
    FM_BACKEND=tmux FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 \
    FM_HEARTBEAT=999999 FM_SECONDMATE_LIVENESS_SECS=99999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 8
}

test_request_is_durable_and_idempotent() {
  local dir state fakebin gen output before key delivered
  dir=$(make_case permission)
  state="$dir/state"; fakebin="$dir/fakebin"
  mkdir -p "$dir/config"
  : > "$dir/config/supervision-host-off"
  gen=$("$EV" arm "$state" t1) || fail 'arm failed'
  before=$(cat "$state/t1.busy-state")
  output=$(request "$state" "$gen") || fail 'permission request failed'
  [ -z "$output" ] || fail 'permission request returned a decision to Claude'
  request "$state" "$gen" || fail 'duplicate request failed'
  [ "$(wc -l < "$state/t1.status" | tr -d ' ')" = 1 ] || fail 'duplicate request wrote a second status'
  [ "$(cat "$state/t1.busy-state")" = "$before" ] || fail 'request changed busy state'
  grep -q 'needs-decision .*Claude permission prompt for Bash.*never answer with keys' "$state/t1.status" \
    || fail 'request did not route the security decision'
  output=$(watch_checkpoint "$state" "$fakebin") || fail "watcher did not surface the request: $output"
  assert_contains "$output" "signal: $state/t1.status" 'request did not use the signal path'
  grep -q "$(printf '\tsignal\tt1.status\tneeds-decision:')" "$state/.wake-queue" \
    || fail 'request did not retain decision routing in the durable queue'
  key=$(sed -n 's/.*\[key=\([^]]*\)\].*/\1/p' "$state/t1.status")
  printf 'resolved [at=%s] [key=%s]: test decision recorded\n' "$(date +%s)" "$key" >> "$state/t1.status"
  cp "$state/t1.status" "$dir/expected.status"
  request "$state" "$gen" || fail 'repeated handled event failed'
  cmp -s "$state/t1.status" "$dir/expected.status" || fail 'handled event reopened the decision'
  delivered=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_print_deduped "$2"' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$state/.wake-queue")
  [ "$(printf '%s\n' "$delivered" | awk -F '\t' '$3 == "signal" && $4 == "t1.status" { n++ } END { print n+0 }')" = 1 ] \
    || fail "duplicate request delivered a second wake: $delivered"
  pass 'one permission request produces one durable decision signal without answering or changing busy state'
}

test_request_identity_and_generation() {
  local dir state gen next payload
  dir=$(make_case identities); state="$dir/state"
  gen=$("$EV" arm "$state" t1)
  printf 'first request\n' > "$dir/transcript"
  payload=$(jq -cn --arg transcript "$dir/transcript" '{hook_event_name:"PermissionRequest",session_id:"s1",tool_name:"Bash",tool_input:{command:"same"},transcript_path:$transcript}')
  printf '%s' "$payload" | "$EV" permission-request "$state" t1 --gen "$gen" || fail 'first request failed'
  printf 'second request\n' >> "$dir/transcript"
  printf '%s' "$payload" | "$EV" permission-request "$state" t1 --gen "$gen" || fail 'next request failed'
  [ "$(wc -l < "$state/t1.status" | tr -d ' ')" = 2 ] || fail 'a later identical tool request was suppressed'
  next=$("$EV" arm "$state" t1)
  if request "$state" "$gen" 2>/dev/null; then fail 'old incarnation was accepted'; fi
  [ "$(wc -l < "$state/t1.status" | tr -d ' ')" = 4 ] || fail 'old incarnation wrote a decision'
  request "$state" "$next" || fail 'replacement incarnation was suppressed'
  if printf '{}' | "$EV" permission-request "$state" t1 --gen "$next" 2>/dev/null; then
    fail 'malformed permission event was accepted'
  fi
  [ "$(wc -l < "$state/t1.status" | tr -d ' ')" = 5 ] || fail 'invalid event changed status'
  pass 'later requests and replacement incarnations remain distinct; stale and malformed events are refused'
}

closed_log_case() {  # <kind> <worker-line> <close>
  local dir state gen
  dir=$(make_case "closed-$1-${2%%:*}-$3"); state="$dir/state"
  printf 'kind=%s\n' "$1" > "$state/t1.meta"
  gen=$("$EV" arm "$state" t1) || fail "arm failed: $*"
  request "$state" "$gen" || fail "request failed: $*"
  case "$2" in
    resolved:*) printf 'resolved [key=%s]: answered\n' \
      "$(sed -n 's/.*\[key=\([^]]*\)\].*/\1/p' "$state/t1.status")" >> "$state/t1.status" ;;
    *) printf '%s\n' "$2" >> "$state/t1.status" ;;
  esac
  cp "$state/t1.status" "$dir/expected.status"
  case "$3" in
    stop) "$EV" apply "$state" t1 idle --gen "$gen" --source claude-hook --event stop ;;
    arm) "$EV" arm "$state" t1 >/dev/null ;;
    retire) "$EV" retire "$state" t1 --gen "$gen" ;;
  esac || fail "close failed: $*"
  cmp -s "$state/t1.status" "$dir/expected.status" || fail "closed decision got another line: $*"
  [ ! -e "$state/t1.permission-keys" ] || fail "sidecar was retained: $*"
  case "$2" in
    resolved:*) ;;
    *)
      [ "$(status_current_line "$state/t1.status" "$1")" = "$2" ] || fail "current status lost the outcome: $*"
      [ "$(last_status_line "$state/t1.status")" = "$2" ] || fail "last status lost the outcome: $*"
      ;;
  esac
}

test_close_adds_nothing_to_a_closed_decision() {
  local kind line close
  for kind in ship scout; do
    for line in 'done: PR ready' 'failed: build broke' 'resolved: explicit'; do
      for close in stop arm retire; do
        closed_log_case "$kind" "$line" "$close"
      done
    done
  done
  pass 'closing a prompt keeps a finished or failed status and never resolves a closed decision again'
}

test_resume_closes_the_decision() {
  local dir state gen
  dir=$(make_case resume); state="$dir/state"
  gen=$("$EV" arm "$state" t1)
  request "$state" "$gen" || fail 'request failed'
  [ -n "$(status_own_open_decisions "$state/t1.status")" ] || fail 'request did not open a decision'
  "$EV" apply "$state" t1 busy --gen "$gen" --source claude --event stop || fail 'resume failed'
  [ -z "$(status_own_open_decisions "$state/t1.status")" ] || fail 'resume left the decision open'
  "$EV" apply "$state" t1 idle --gen "$gen" --source claude --event stop || fail 'second event failed'
  [ "$(grep -c '^resolved' "$state/t1.status")" = 1 ] || fail 'decision resolved more than once'
  pass 'a resume event closes the permission decision exactly once'
}

test_relaunch_closes_the_abandoned_decision() {
  local dir state gen
  dir=$(make_case relaunch); state="$dir/state"
  gen=$("$EV" arm "$state" t1)
  request "$state" "$gen" || fail 'request failed'
  "$EV" arm "$state" t1 >/dev/null || fail 'relaunch failed'
  [ -z "$(status_own_open_decisions "$state/t1.status")" ] || fail 'relaunch left the decision open'
  case "$(last_status_line "$state/t1.status")" in
    'resolved '*']: Claude permission prompt no longer pending') ;;
    *) fail 'abandoned prompt was not closed with neutral wording' ;;
  esac
  pass 'arming a replacement closes the abandoned permission decision'
}

test_request_is_durable_and_idempotent
test_relaunch_closes_the_abandoned_decision
test_resume_closes_the_decision
test_close_adds_nothing_to_a_closed_decision
test_request_identity_and_generation
