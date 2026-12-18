#!/usr/bin/env bash
# Evidence-driven commitment reminder back-off, the 24-hour cap notice, and the
# weekly audit, driven through fm-commitment-review.sh scan and audit with a fake
# clock. Covers: provably active work stays silent; a silent stalled commitment
# triples per reminder up to the cap; the cap notice is sent once per UTC day and
# keyed per commitment and day; status lines, progress and heartbeat files,
# identical-content artifact touches, and body edits never count as progress;
# steer, spawn, strong, and native task evidence reset the cycle; a held commitment
# restarts at the fast cadence on return; logs are pruned past retention; the audit
# reports anomalies, including a live scan failure, and files them without touching
# the enrollment ledger.
# Each group of commitments runs in its own firstmate home. The Discord sender is
# a stub, so this test never contacts Discord.
set -eu
cd "$(dirname "${BASH_SOURCE[0]}")/.."
root=$PWD
# shellcheck source=tests/lib.sh
. "$root/tests/lib.sh"
# Portable spellings of the GNU-only tools this suite drives: BSD stat/date on
# macOS take different flags, and sha256sum does not exist there at all.
sha256_text() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; }
sha256_file() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi; }
iso_epoch() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ; }
day_epoch() { date -u -d "@$1" +%Y%m%d 2>/dev/null || date -u -r "$1" +%Y%m%d; }
date_epoch() { date -u -d "@$1" +%Y-%m-%d 2>/dev/null || date -u -r "$1" +%Y-%m-%d; }
fixture=$(mktemp -d "$PWD/.commitment-backoff.XXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture/bin" "$fixture/homes"
export TASKS_AXI_BACKEND=markdown
export FM_COMMITMENT_DISCORD_SENDER="$fixture/fake-discord.mjs"
export FM_COMMITMENT_NODE_BIN="$fixture/fake-node" FM_TEST_NODE_BIN="$fixture/fake-node"
discord_log="$fixture/discord.log"
real_axi=$(command -v tasks-axi) || fail 'tasks-axi unavailable'
base=$(( $(/usr/bin/date +%s) - 20 ))
export FM_TEST_EPOCH=$base
cat > "$fixture/bin/date" <<'SH'
#!/usr/bin/env bash
if [ "$#" -eq 1 ] && [ "$1" = +%s ]; then printf '%s\n' "$FM_TEST_EPOCH"; else exec /usr/bin/date "$@"; fi
SH
cat > "$fixture/fake-node" <<'SH'
#!/usr/bin/env bash
# Stub for the reviewed Discord sender: records key and message, never networks.
key=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --key) key=${2:-}; shift 2 ;;
    *) shift ;;
  esac
done
message=$(cat)
if [ -n "${FM_TEST_DISCORD_FAIL:-}" ]; then exit 1; fi
wake_lock=free
if [ -e "${FM_WAKE_QUEUE_LOCK:-${FM_STATE_OVERRIDE:-$FM_HOME/state}/.wake-queue.lock}" ]; then wake_lock=held; fi
printf 'key=%s message=%s wake_lock=%s\n' "$key" "$message" "$wake_lock" >> "$FM_TEST_DISCORD_LOG"
SH
cat > "$fixture/bin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_TEST_AXI_FAIL_ADD:-}" ] && [ "${1:-}" = add ]; then exit 1; fi
exec "$FM_TEST_REAL_AXI" "$@"
SH
cat > "$fixture/crew-state.sh" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  active) printf 'state: working source: run-step\n' ;;
  *) printf 'state: none source: status\n' ;;
esac
SH
cat > "$fixture/fake-discord.mjs" <<'SH'
export {}
SH
chmod +x "$fixture/bin/date" "$fixture/fake-node" "$fixture/bin/tasks-axi" "$fixture/crew-state.sh"
export FM_TEST_REAL_AXI="$real_axi" FM_TEST_DISCORD_LOG="$discord_log" FM_CREW_STATE_BIN="$fixture/crew-state.sh"
export PATH="$fixture/bin:$PATH"

use_home() {  # <name>: select an isolated firstmate home for one scenario
  FM_HOME="$fixture/homes/$1"
  FM_STATE_OVERRIDE="$FM_HOME/state"
  export FM_HOME FM_STATE_OVERRIDE
  mkdir -p "$FM_HOME/data" "$FM_HOME/state" "$FM_HOME/config"
  backlog="$FM_HOME/data/backlog.md"
  ledger="$FM_HOME/data/commitments.md"
  marker="$FM_HOME/state/.commitment-review"
  reminder_dir="$FM_HOME/state/.commitment-reminder"
  decisions="$reminder_dir/decisions.log"
  failures="$reminder_dir/scan-failures.log"
  audit_dir="$FM_HOME/data/commitment-audit"
  home_hash=$(printf '%s' "$FM_HOME|$FM_STATE_OVERRIDE" | sha256_text)
  home_hash=${home_hash:0:32}
}
add_task() {  # <id> [body]
  local id=$1 body=${2:-$'Owner: Numa\nFinish line: Deliver with evidence\nNext action: Continue authorized work'}
  "$real_axi" add "$id" "task $id" --body "$body" --file "$backlog" >/dev/null || fail "add $id"
  printf '<!-- fm-commitment-intake:v2 id=%s home=%s request=11111111-1111-1111-1111-111111111111 digest=%064d -->\n' \
    "$id" "$home_hash" 0 >> "$ledger"
}
set_time() { FM_TEST_EPOCH=$1; export FM_TEST_EPOCH; }
scan() { bash "$root/bin/fm-commitment-review.sh" scan > "$fixture/scan" 2>&1 || fail "scan at $FM_TEST_EPOCH"; }
stamp() { fm_touch_epoch "$FM_TEST_EPOCH" "$marker" || fail 'stamp marker'; }
ack() {  # acknowledge whatever the last scan queued, as the watcher does
  bash "$root/bin/fm-wake-drain.sh" > "$fixture/drain" 2> "$fixture/drain.err" || fail 'drain'
  local line seq generation
  line=$(grep 'WAKE_ACK_REQUIRED:' "$fixture/drain.err" | tail -1 || true)
  [ -n "$line" ] || return 0
  seq=$(printf '%s\n' "$line" | sed -n 's/.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p')
  generation=${line##*--recovery-generation }
  [ -n "$seq" ] && [ -n "$generation" ] || fail 'missing current-generation ACK'
  bash "$root/bin/fm-wake-drain.sh" --ack-through "$seq" --recovery-generation "$generation" > "$fixture/ack" 2>&1 || fail 'ACK'
}
settle() {  # one scan at the current fake time; acknowledge only what it queued, then mark fresh
  scan
  if grep -q '^actionable: ' "$fixture/scan"; then ack; fi
  stamp
}
decision_for() { grep -F " id=$1 " "$decisions" | tail -1 || true; }
expect_decision() {  # <id> <fragment> <message>
  decision_for "$1" | grep -F -- "$2" >/dev/null || fail "$3 (last decision: $(decision_for "$1"))"
}
notices_for() {  # <commitment id> -> number of Discord notices delivered for it
  local n
  n=$(grep -Fc "message=Commitment $1 " "$discord_log" 2>/dev/null) || n=0
  printf '%s\n' "$n"
}
climb_last=0
climb_many() {  # <start> <id>...: baseline, then three silent reminders to an 8100-second cycle
  local at=$1 wait_s=300 next id
  shift
  set_time "$at"; settle
  for id in "$@"; do expect_decision "$id" 'tier=none evidence=baseline previous=300 next=300 fired=1' "$id baseline missing"; done
  for next in 900 2700 8100; do
    at=$((at + wait_s)); set_time "$at"; settle
    for id in "$@"; do expect_decision "$id" "previous=$wait_s next=$next fired=1" "$id did not back off to $next"; done
    wait_s=$next
  done
  climb_last=$at
}

# Stalled commitment, next to provably active work that must stay silent.
use_home stall
add_task active
printf 'worktree=%s\n' "$fixture" > "$FM_HOME/state/active.meta"
add_task stall
set_time "$base"; settle
[ -z "$(decision_for active)" ] || fail 'provably active work produced a reminder decision'
! grep -q 'due: task=active ' "$fixture/scan" || fail 'provably active work was surfaced to the supervisor'
expect_decision stall 'tier=none evidence=baseline previous=300 next=300 fired=1 cap=0' 'baseline reminder missing'
decision_for stall | grep -Eq '^ts=[0-9]+ iso=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z id=stall tier=[a-z]+ evidence=[^ ]+ previous=[0-9]+ next=[0-9]+ fired=[01] cap=[01]$' \
  || fail 'decision log lacks timestamp, tier, evidence, previous and next interval'

# A silent scan before the cycle elapses changes nothing; each reminder that fires
# with no evidence triples the cycle, up to the 86400-second cap.
quiet_before=$(grep -c ' id=stall ' "$decisions" || true)
set_time $((base + 180)); scan
[ "$(grep -c ' id=stall ' "$decisions" || true)" -eq "$quiet_before" ] || fail 'a quiet scan before the cycle elapsed wrote a decision'
wait_s=300; t=$((base + 300))
for next in 900 2700 8100 24300 72900 86400; do
  set_time "$t"; settle
  expect_decision stall "previous=$wait_s next=$next fired=1 cap=0" "stalled reminder did not triple to $next"
  wait_s=$next; t=$((t + wait_s))
done
# The reminder that fires after a full 86400-second cycle is the one at the cap.
set_time "$t"; settle
expect_decision stall 'previous=86400 next=86400 fired=1 cap=1' 'reminder that fired at the cap was not marked'
[ "$(notices_for stall)" -eq 1 ] || fail 'cap reminder did not send exactly one Discord blocker'
grep -F 'message=Commitment stall ' "$discord_log" | grep -F 'wake_lock=free' >/dev/null || fail 'cap notice was sent while the wake-queue lock was held'
day=$(day_epoch "$t")
digest=$(printf '%s' stall | sha256_text); digest=${digest:0:16}
grep -F "key=commitment-cap-$digest-$day " "$discord_log" >/dev/null || fail 'cap notice key is not stable per commitment and UTC day'
grep -F 'message=Commitment stall has been still for 54 hours' "$discord_log" >/dev/null \
  || fail 'cap notice does not name how long the commitment has been still'
# A same-day rescan is not a second notice.
set_time $((t + 200)); settle
[ "$(notices_for stall)" -eq 1 ] || fail 'same-day rescan resent the cap notice'
# The next day's cap reminder gets its own notice. Its delivery fails once: the
# failure is recorded and not retried the same day.
t=$((t + 86400))
export FM_TEST_DISCORD_FAIL=1; set_time "$t"; settle; unset FM_TEST_DISCORD_FAIL
expect_decision stall 'previous=86400 next=86400 fired=1 cap=1' 'second cap day was not marked'
[ "$(notices_for stall)" -eq 1 ] || fail 'a failed cap delivery was counted as sent'
grep -F 'kind=discord_failed id=stall' "$failures" >/dev/null || fail 'failed cap delivery was not recorded'
t=$((t + 86400)); set_time "$t"; settle
[ "$(notices_for stall)" -eq 2 ] || fail 'the following day did not send its own cap notice'
grep -Eo 'next=[0-9]+' <(grep -F ' id=stall ' "$decisions") | awk -F= '$2 > 86400 { bad = 1 } END { exit bad }' \
  || fail 'stalled interval exceeded the 24-hour cap'
# Two scan-failure episodes, separated by a healthy scan, feed the weekly audit.
bash "$root/bin/fm-commitment-review.sh" report-failure 2 >/dev/null || true
set_time $((t + 200)); scan; ack; stamp
bash "$root/bin/fm-commitment-review.sh" report-failure 2 >/dev/null || true
[ "$(grep -Fc 'kind=scan_failed' "$failures")" -eq 2 ] || fail 'scan failure episodes were not recorded'

# Status lines, progress and heartbeat files, an identical-content artifact touch,
# and free-text body edits are never progress: three-hourly churn for 75 hours
# reaches the cap, and the cap sends exactly one notice.
use_home quiet
mkdir -p "$FM_HOME/notes"; printf 'same\n' > "$FM_HOME/notes/quiet.txt"
add_task quiet $'Owner: Numa\nFinish line: Deliver with evidence\nNext action: Continue authorized work\nArtifact: notes/quiet.txt'
q0=$((base + 370000))
set_time "$q0"; settle
expect_decision quiet 'tier=none evidence=baseline previous=300 next=300 fired=1 cap=0' 'quiet baseline reminder missing'
t=$q0
for step in $(seq 1 25); do
  t=$((t + 10800)); set_time "$t"
  printf 'working: busy %s\n' "$step" >> "$FM_HOME/state/quiet.status"
  touch "$FM_HOME/state/quiet.progress" "$FM_HOME/state/.last-heartbeat" "$FM_HOME/state/quiet.turn-ended" "$FM_HOME/notes/quiet.txt"
  printf 'same\n' > "$FM_HOME/notes/quiet.txt"
  "$real_axi" update quiet --body "$(printf 'Owner: Numa\nFinish line: Deliver with evidence\nNext action: Continue authorized work, revision %s\nArtifact: notes/quiet.txt' "$step")" \
    --file "$backlog" >/dev/null || fail 'quiet body update'
  settle
done
[ -z "$(grep -F ' id=quiet ' "$decisions" | grep -E 'tier=(strong|action)' || true)" ] \
  || fail 'status, progress, heartbeat, or body churn counted as evidence'
[ "$(grep -F ' id=quiet ' "$decisions" | grep -c ' cap=1' || true)" -eq 1 ] || fail 'status-only commitment did not reach the cap exactly once'
[ "$(notices_for quiet)" -eq 1 ] || fail 'status-only commitment did not send exactly one cap notice'
grep -F 'message=Commitment quiet has been still for 66 hours' "$discord_log" >/dev/null \
  || fail 'status-only cap notice has the wrong stillness'

# A steer and a worker spawn, both after the last reminder, reset their cycles to
# 300s at once. They share a home so one scan evaluates both.
use_home steer
add_task act
add_task spawned
printf 'spawn_gen=g1\n' > "$FM_HOME/state/spawned.meta"
climb_many $((base + 630000)) act spawned
steer_at=$((climb_last + 5000))
mkdir -p "$FM_HOME/state/act.inbox"
printf 'schema=fm-task-inbox.v1\nat=%s\n\ndelivery names act for continuation\n' \
  "$(iso_epoch "$steer_at")" > "$FM_HOME/state/act.inbox/001.msg"
printf 'spawn_gen=g2\n' > "$FM_HOME/state/spawned.meta"
set_time "$steer_at"; settle
expect_decision act 'tier=action evidence=inbox_delivery previous=8100 next=300 fired=0' 'steer after the reminder was not action evidence'
expect_decision spawned 'tier=action evidence=worker_spawn previous=8100 next=300 fired=0' 'worker spawn was not action evidence'
set_time $((steer_at + 300)); settle
expect_decision act 'previous=300 next=900 fired=1' 'action reset did not bring the next reminder to 300s'
expect_decision spawned 'previous=300 next=900 fired=1' 'spawn reset did not bring the next reminder to 300s'

# Acknowledging a delivery moves it into handled/, which must keep the same
# identity: the move is not a second delivery and must not reset the wait. The
# delivery is dated well past the last reminder so it stays in the evidence
# window across the move; otherwise it would age out and change the snapshot
# for an unrelated reason.
mkdir -p "$FM_HOME/state/act.inbox/handled"
printf 'schema=fm-task-inbox.v1\nat=%s\n\na long-lived delivery names act\n' \
  "$(iso_epoch $((steer_at + 10000)))" > "$FM_HOME/state/act.inbox/003.msg"
set_time $((steer_at + 600)); settle
expect_decision act 'tier=action evidence=inbox_delivery' 'the long-lived delivery was not action evidence'
action_seen_before=$(sed -n 's/^action_seen=//p' "$FM_HOME/state/.commitment-reminder/act.state")
mv "$FM_HOME/state/act.inbox/003.msg" "$FM_HOME/state/act.inbox/handled/003.msg"
set_time $((steer_at + 900)); settle
action_seen_after=$(sed -n 's/^action_seen=//p' "$FM_HOME/state/.commitment-reminder/act.state")
[ "$action_seen_before" = "$action_seen_after" ] || fail 'moving a delivery into handled/ changed the action evidence'
printf 'schema=fm-task-inbox.v1\nat=%s\n\na genuinely new delivery names act\n' \
  "$(iso_epoch $((steer_at + 20000)))" > "$FM_HOME/state/act.inbox/004.msg"
set_time $((steer_at + 1200)); settle
expect_decision act 'tier=action evidence=inbox_delivery' 'a genuinely new delivery was not action evidence'

# A reminder firing advances the inbox evidence window. The scan after it must
# not read the window shift itself as a fresh delivery and undo the back-off.
use_home window
add_task window
set_time "$base"; settle
mkdir -p "$FM_HOME/state/window.inbox"
printf 'schema=fm-task-inbox.v1\nat=%s\n\nan early delivery names window\n' \
  "$(iso_epoch $((base + 100)))" > "$FM_HOME/state/window.inbox/001.msg"
printf 'schema=fm-task-inbox.v1\nat=%s\n\na long-lived delivery names window\n' \
  "$(iso_epoch $((base + 10000)))" > "$FM_HOME/state/window.inbox/002.msg"
set_time $((base + 300)); settle
expect_decision window 'tier=action evidence=inbox_delivery previous=300 next=300 fired=0' 'new deliveries were not action evidence'
set_time $((base + 600)); settle
expect_decision window 'previous=300 next=900 fired=1' 'the action cycle did not fire at its due time'
set_time $((base + 900)); settle
set_time $((base + 1200)); settle
set_time $((base + 1500)); settle
expect_decision window 'previous=900 next=2700 fired=1' 'a shifted evidence window reset the back-off'

# Strong evidence: a changed artifact sha256 or a new repo HEAD resets to 300s, and
# an identical-content artifact mtime change does not. A native task update
# (priority) resets the cycle to 300 seconds. Both commitments share a home.
mkdir -p "$fixture/repo"
git -C "$fixture/repo" init -q
git -C "$fixture/repo" config user.email test@example.invalid
git -C "$fixture/repo" config user.name Test
printf 'one\n' > "$fixture/repo/artifact.txt"
git -C "$fixture/repo" add artifact.txt
git -C "$fixture/repo" commit -q -m one
use_home artifact
add_task strong $'Owner: Numa\nFinish line: Deliver with evidence\nNext action: Continue authorized work\nArtifact: artifact.txt'
printf 'worktree=%s\n' "$fixture/repo" > "$FM_HOME/state/strong.meta"
add_task struct
climb_many $((base + 650000)) strong struct
L=$climb_last
set_time $((L + 2000)); printf 'two\n' > "$fixture/repo/artifact.txt"
"$real_axi" update struct --priority 1 --file "$backlog" >/dev/null
settle
expect_decision strong 'tier=strong evidence=artifact_sha256 previous=8100 next=300 fired=0' 'artifact content change was not strong evidence'
expect_decision struct 'tier=action evidence=native:priority previous=8100 next=300 fired=0' 'native task update did not reset the cycle to 300 seconds'
set_time $((L + 2200)); fm_touch_epoch $((L - 9000)) "$fixture/repo/artifact.txt"; settle
expect_decision strong 'tier=strong evidence=artifact_sha256 previous=8100 next=300 fired=0' 'artifact mtime change wrote a decision over the strong one'
set_time $((L + 2500)); settle
expect_decision strong 'previous=300 next=900 fired=1' 'unchanged artifact did not keep the 300s cadence'
set_time $((L + 2800))
git -C "$fixture/repo" commit -q --allow-empty -m two
settle
expect_decision strong 'tier=strong evidence=repo_head previous=900 next=300 fired=0' 'repo HEAD change was not strong evidence'
# A declaration edit is a new baseline, never progress; a real content change
# of a path already declared still is.
set_time $((L + 3100))
"$real_axi" update strong --body "$(printf 'Owner: Numa\nFinish line: Deliver with evidence\nNext action: Continue authorized work\nArtifact: artifact.txt\nArtifact: added.txt')" \
  --file "$backlog" >/dev/null || fail 'artifact declaration update'
settle
last_strong=$(grep -F ' id=strong ' "$decisions" | tail -1)
case "$last_strong" in *'tier=strong'*) fail 'adding an Artifact declaration counted as progress' ;; esac
set_time $((L + 3400)); printf 'three\n' > "$fixture/repo/artifact.txt"; settle
expect_decision strong 'tier=strong evidence=artifact_sha256 previous=900 next=300 fired=0' 'a real artifact change stopped being strong evidence'

# A held commitment keeps no reminders while held. Holding removes its cycle state,
# so on return it restarts at the fast cadence: the stale 24-hour interval neither
# delays a reminder nor sends a cap notice for time spent held. Completing a
# commitment also removes its cycle state.
use_home hold
add_task holdme
h=$((base + 900000))
set_time "$h"; settle
expect_decision holdme 'tier=none evidence=baseline previous=300 next=300 fired=1 cap=0' 'hold baseline reminder missing'
t=$h; wait_s=300
for next in 900 2700 8100 24300 72900 86400; do
  t=$((t + wait_s)); set_time "$t"; settle
  expect_decision holdme "previous=$wait_s next=$next fired=1 cap=0" "hold scenario did not climb to $next"
  wait_s=$next
done
t=$((t + wait_s)); set_time "$t"; settle
expect_decision holdme 'previous=86400 next=86400 fired=1 cap=1' 'hold scenario did not reach the cap'
[ "$(notices_for holdme)" -eq 1 ] || fail 'hold scenario did not send its cap notice'
"$real_axi" hold holdme --reason "held for a decision" --file "$backlog" >/dev/null || fail 'could not hold the commitment'
held_lines=$(grep -c ' id=holdme ' "$decisions" || true)
t=$((t + 200)); set_time "$t"; settle
t=$((t + 90000)); set_time "$t"; scan
[ "$(grep -c ' id=holdme ' "$decisions" || true)" -eq "$held_lines" ] || fail 'a held commitment wrote a reminder decision'
"$real_axi" unhold holdme --file "$backlog" >/dev/null || fail 'could not release the hold'
set_time "$t"; settle
expect_decision holdme 'tier=none evidence=baseline previous=300 next=300 fired=1 cap=0' 'returned commitment kept its stale cycle'
[ "$(notices_for holdme)" -eq 1 ] || fail 'time spent held produced a cap notice'
"$real_axi" 'done' holdme --file "$backlog" >/dev/null || fail 'could not complete the commitment'
set_time $((t + 200)); scan
[ ! -e "$reminder_dir/holdme.state" ] || fail 'a completed commitment kept its cycle state'

# A deadline crossing the 24-hour boundary is a wall-clock change, not native
# evidence: the review key, cadence, and pending reminder must not change.
use_home deadline
deadline_at=$(( (base + 1000000) / 86400 * 86400 ))
add_task deadline-task "$(printf 'Owner: Numa\nFinish line: Deliver with evidence\nNext action: Continue authorized work\nDeadline: %s' "$(date_epoch "$deadline_at")")"
d=$((deadline_at - 86400 - 100))
set_time "$d"; scan
deadline_key=$(awk -F '\t' '$3 == "check" && $5 ~ /task=deadline-task / { print $4 }' "$FM_HOME/state/.wake-queue")
[ -n "$deadline_key" ] || fail 'deadline baseline did not queue a review'
grep -Fxq 'cycle_interval=300' "$reminder_dir/deadline-task.state" || fail 'deadline baseline did not start at 300 seconds'
rm -f "$marker"
set_time $((d + 101)); scan
[ "$(awk -F '\t' '$3 == "check" && $5 ~ /task=deadline-task / { print $4 }' "$FM_HOME/state/.wake-queue")" = "$deadline_key" ] \
  || fail 'crossing the 24-hour deadline boundary changed the review key'
grep -Fxq 'cycle_interval=300' "$reminder_dir/deadline-task.state" || fail 'crossing the 24-hour deadline boundary tripled the cycle'
! grep -q '^actionable: ' "$fixture/scan" || fail 'crossing the 24-hour deadline boundary re-fired the reminder'

# Weekly audit: anomalies are reported and filed, the summary is durable, the
# enrollment ledger is untouched, and a clean home is silent.
aud=$((base + 680000))
use_home stall
set_time "$aud"
# A commitment that finished or vanished after its silent week is not stalled:
# its old decisions must not raise new follow-up work.
add_task retired
"$real_axi" 'done' retired --file "$backlog" >/dev/null || fail 'could not complete the audit fixture'
for ts in $((aud - 200000)) $((aud - 100000)); do
  printf 'ts=%s iso=%s id=retired tier=none evidence=no_observable_progress previous=300 next=300 fired=0 cap=0\n' "$ts" "$(iso_epoch "$ts")" >> "$decisions"
  printf 'ts=%s iso=%s id=gone tier=none evidence=no_observable_progress previous=300 next=300 fired=0 cap=0\n' "$ts" "$(iso_epoch "$ts")" >> "$decisions"
done
ledger_before=$(sha256_file "$ledger")
printf 'ts=1 iso=1970-01-01T00:00:01Z id=ancient tier=none evidence=no_observable_progress previous=300 next=300 fired=0 cap=0\n' >> "$decisions"
audit_out=$(bash "$root/bin/fm-commitment-review.sh" audit) || fail 'weekly audit failed'
[ "$(sha256_file "$ledger")" = "$ledger_before" ] || fail 'weekly audit touched the enrollment ledger'
! grep -Fq ' id=ancient ' "$decisions" || fail 'audit kept a decision older than the retention window'
grep -F ' id=stall ' "$decisions" >/dev/null || fail 'audit pruned decisions inside the retention window'
printf '%s\n' "$audit_out" | grep -F 'task=stall type=never_left_none' >/dev/null || fail 'audit missed the never-left-none stall'
printf '%s\n' "$audit_out" | grep -F 'task=retired type=never_left_none' >/dev/null && fail 'audit raised a finding for a completed commitment'
printf '%s\n' "$audit_out" | grep -F 'task=gone type=never_left_none' >/dev/null && fail 'audit raised a finding for a non-enrolled commitment'
printf '%s\n' "$audit_out" | grep -F 'type=repeated_scan_failures count=2' >/dev/null || fail 'audit missed repeated scan failures'
printf '%s\n' "$audit_out" | grep -F 'type=discord_failed count=1' >/dev/null || fail 'audit missed the undelivered cap notice'
printf '%s\n' "$audit_out" | grep -F 'type=scan_failing' >/dev/null || fail 'audit missed a scan failure that is still live'
[ "$(printf '%s\n' "$audit_out" | wc -l)" -le 6 ] || fail 'audit output was not short'
grep -Fq 'commitment-audit-' "$backlog" || fail 'audit anomaly was not filed as ordinary work'
report="$audit_dir/$(date_epoch "$aud").md"
[ -f "$report" ] || fail 'audit summary was not written durably'
for fragment in 'commitment audit week=' 'decisions=' 'tiers=strong:' 'cap_hits=' 'scan_failures=2' 'reminders task=stall fired='; do
  grep -F -- "$fragment" "$report" >/dev/null || fail "audit summary lacks $fragment"
done
use_home quiet
quiet_out=$(bash "$root/bin/fm-commitment-review.sh" audit) || fail 'quiet audit failed'
printf '%s\n' "$quiet_out" | grep -F 'task=quiet type=never_left_none' >/dev/null \
  || fail 'audit missed the status-only commitment that never left none'
printf '%s\n' "$quiet_out" | grep -F 'repeated_scan_failures' >/dev/null && fail 'audit reported failures that did not happen'
clean="$fixture/homes/clean"
mkdir -p "$clean/data" "$clean/state"
clean_out=$(FM_HOME="$clean" FM_STATE_OVERRIDE="$clean/state" bash "$root/bin/fm-commitment-review.sh" audit) || fail 'clean audit failed'
[ -z "$clean_out" ] || fail 'clean audit was not silent'
# A live scan failure is reported even when its log line is old, and a finding that
# cannot be filed makes the audit fail, so the watcher retries it.
use_home failing
bash "$root/bin/fm-commitment-review.sh" report-failure 2 >/dev/null || true
set_time "$aud"
if FM_TEST_AXI_FAIL_ADD=1 bash "$root/bin/fm-commitment-review.sh" audit > "$fixture/failing-audit.out" 2>/dev/null; then
  fail 'audit reported success although its finding could not be filed'
fi
grep -F 'type=scan_failing' "$fixture/failing-audit.out" >/dev/null || fail 'failing audit did not report the live scan failure'
if [ -f "$backlog" ] && grep -Fq 'scan-failing' "$backlog"; then fail 'a finding that could not be filed was recorded'; fi
bash "$root/bin/fm-commitment-review.sh" audit >/dev/null || fail 'audit did not succeed once filing recovered'
grep -F 'scan-failing' "$backlog" >/dev/null || fail 'recovered audit did not file the live scan failure'

printf 'ok - evidence-driven commitment reminder backoff and weekly audit\n'
