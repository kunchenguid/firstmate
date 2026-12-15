#!/usr/bin/env bash
set -eu
cd "$(dirname "${BASH_SOURCE[0]}")/.."
root=$PWD
# shellcheck source=tests/lib.sh
. "$root/tests/lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$root/bin/fm-timeout-lib.sh"
# Portable spellings of the GNU-only tools this suite drives: BSD stat/date on
# macOS take different flags, and sha256sum does not exist there at all.
sha256_text() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; }
iso_epoch() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ; }
stat_mtime() { if [ "$(uname)" = Darwin ]; then /usr/bin/stat -f %m "$1"; else stat -c %Y "$1"; fi; }
stat_mode_uid_links() { if [ "$(uname)" = Darwin ]; then /usr/bin/stat -f '%Lp:%u:%l' "$1"; else stat -c '%a:%u:%h' "$1"; fi; }
fixture=$(mktemp -d "$PWD/.commitment-followup.XXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture/home/data" "$fixture/home/state" "$fixture/home/config" "$fixture/bin"
export FM_HOME="$fixture/home" FM_STATE_OVERRIDE="$fixture/home/state" TASKS_AXI_BACKEND=markdown
backlog="$FM_HOME/data/backlog.md"
queue="$FM_HOME/state/.wake-queue"
marker="$FM_HOME/state/.commitment-review"
# A caller may already have a fake tasks-axi shim on PATH (the portability half
# runs as a child of this same suite); FM_TEST_REAL_AXI names the true binary it
# wraps, and without it a nested run would resolve the shim and recurse.
real_axi=${FM_TEST_REAL_AXI:-$(command -v tasks-axi)} || fail 'tasks-axi unavailable'
cat > "$fixture/bin/date" <<'SH'
#!/usr/bin/env bash
if [ "$#" -eq 1 ] && [ "$1" = +%s ]; then printf '%s\n' "$FM_TEST_EPOCH"; else exec /usr/bin/date "$@"; fi
SH
cat > "$fixture/bin/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in add|start|done|update|hold|unhold|block|unblock) printf '%s\n' "$1" >> "$FM_TEST_ACTIONS" ;; esac
if [ "${1:-}" = show ]; then printf x >> "$FM_TEST_SHOWS"; fi
exec "$FM_TEST_REAL_AXI" "$@"
SH
chmod +x "$fixture/bin/date" "$fixture/bin/tasks-axi"
export FM_TEST_REAL_AXI="$real_axi" FM_TEST_ACTIONS="$fixture/actions" FM_TEST_SHOWS="$fixture/shows"
export PATH="$fixture/bin:$PATH"
if [ "${1:-}" = --portability-fixture ]; then
  FM_TEST_EPOCH=$(/usr/bin/date +%s)
  export FM_TEST_EPOCH
  : > "$FM_TEST_ACTIONS"
  : > "$FM_TEST_SHOWS"
  export FM_TEST_PORTABILITY_CHILD="$fixture/portable-children"
  cat > "$fixture/reject-associative-local.sh" <<'SH'
case "${0##*/}" in
  fm-commitment-review.sh)
    set -o functrace
    trap '[[ $BASH_COMMAND != "local -A "* && $BASH_COMMAND != "declare -A "* ]] || exit 2' DEBUG
    if [ "${1:-}" = scan-work ]; then printf 'scan-work\n' >> "$FM_TEST_PORTABILITY_CHILD"; fi
    ;;
esac
SH
  portable_review() { BASH_ENV="$fixture/reject-associative-local.sh" bash "$root/bin/fm-commitment-review.sh" "$@"; }
  if BASH_ENV="$fixture/reject-associative-local.sh" bash -c 'f() { local -A legacy=(); }; f' "$root/bin/fm-commitment-review.sh" > "$fixture/assoc-check" 2>&1; then
    fail 'portable shell fixture accepted associative locals'
  fi
  BASH_ENV="$fixture/reject-associative-local.sh" bash -c 'f() { local -a rows=(); rows[0]=first; [ "${rows[0]}" = first ]; }; f' "$root/bin/fm-commitment-review.sh" \
    || fail 'portable shell fixture rejected indexed locals'
  home_hash=$(printf '%s' "$FM_HOME|$FM_STATE_OVERRIDE" | sha256_text)
  printf '<!-- fm-commitment-cancel:v1 id=port-1 home=%s -->\n' "${home_hash:0:32}" > "$FM_HOME/data/commitments.md"
  for n in $(seq 1 18); do
    id="port-$n"
    "$real_axi" add "$id" "portable task $n" --body $'Owner: Numa\nFinish line: Deliver with evidence\nNext action: Continue authorized work' --file "$backlog" >/dev/null || fail 'portable native add'
    printf '<!-- fm-commitment-intake:v2 id=%s home=%s request=11111111-1111-1111-1111-111111111111 digest=%064d -->\n' "$id" "${home_hash:0:32}" 0 >> "$FM_HOME/data/commitments.md"
    if [ "$n" -eq 2 ]; then
      printf '<!-- fm-commitment-cancel:v1 id=port-2 home=%s -->\n' "${home_hash:0:32}" >> "$FM_HOME/data/commitments.md"
      printf '<!-- fm-commitment-intake:v2 id=port-2 home=%s request=22222222-2222-2222-2222-222222222222 digest=%064d -->\n' "${home_hash:0:32}" 0 >> "$FM_HOME/data/commitments.md"
    elif [ "$n" -eq 3 ]; then
      printf '<!-- fm-commitment-cancel:v1 id=port-3 home=%s -->\n' "${home_hash:0:32}" >> "$FM_HOME/data/commitments.md"
    fi
  done
  portable_review needed || fail 'portable enrollment did not require supervision'
  portable_review ready > "$fixture/portable-ready" || fail 'portable ready failed'
  if ! { grep -Fq 'task=port-1 priority=' "$fixture/portable-ready" && grep -Fq 'task=port-2 priority=' "$fixture/portable-ready" \
    && ! grep -Fq 'task=port-3 priority=' "$fixture/portable-ready"; }; then
    fail 'portable ready lost ordered enrollment state'
  fi
  : > "$FM_TEST_SHOWS"
  portable_review scan > "$fixture/portable-scan" || fail 'portable first scan failed'
  [ "$(wc -c < "$FM_TEST_SHOWS")" -ge 16 ] || fail 'portable timed scan child skipped native rows'
  progress="$FM_HOME/state/.commitment-review-progress"
  if ! { [ -f "$progress" ] && grep -Fq $'\tport-17\t' "$progress"; }; then
    fail 'portable scan did not pause at its enrolled cursor'
  fi
  printf '<!-- fm-commitment-cancel:v1 id=port-17 home=%s -->\n' "${home_hash:0:32}" >> "$FM_HOME/data/commitments.md"
  portable_review scan > "$fixture/portable-resume" || fail 'portable scan did not resume past canceled cursor'
  if ! { [ ! -e "$progress" ] && grep -Fq 'task=port-18 ' "$queue" && grep -Fq 'task=port-1 ' "$queue" \
    && grep -Fq 'task=port-2 ' "$queue" && ! grep -Fq 'task=port-3 ' "$queue"; }; then
    fail 'portable scan lost or resurrected a binding'
  fi
  [ "$(grep -c '^scan-work$' "$FM_TEST_PORTABILITY_CHILD")" -eq 2 ] || fail 'portable fixture missed a timed scan child'
  for n in $(seq 1 10000); do
    printf '<!-- fm-commitment-intake:v2 id=historical-%s home=%s request=11111111-1111-1111-1111-111111111111 digest=%064d -->\n' "$n" "${home_hash:0:32}" 0
    printf '<!-- fm-commitment-cancel:v1 id=historical-%s home=%s -->\n' "$n" "${home_hash:0:32}"
  done >> "$FM_HOME/data/commitments.md"
  BASH_ENV="$fixture/reject-associative-local.sh" fm_run_timed 20 bash "$root/bin/fm-commitment-review.sh" needed \
    || fail 'historical cancellations made enrollment replay unbounded'
  printf 'ok - portable ordered ledger replay and timed scan child\n'
  exit 0
fi
base=$(( $(/usr/bin/date +%s) - 2 ))
export FM_TEST_EPOCH=$base
"$real_axi" add followup 'unfinished work' --body $'Owner: Numa\nFinish line: Deliver with evidence\nNext action: Continue authorized work' --file "$backlog" >/dev/null || fail 'native add'
home_hash=$(printf '%s' "$FM_HOME|$FM_STATE_OVERRIDE" | sha256_text)
printf '<!-- fm-commitment-intake:v2 id=followup home=%s request=11111111-1111-1111-1111-111111111111 digest=%064d -->\n' "${home_hash:0:32}" 0 > "$FM_HOME/data/commitments.md"
scan() { bash "$root/bin/fm-commitment-review.sh" scan > "$fixture/scan" || fail "scan at $FM_TEST_EPOCH"; }
scan_unavailable() {
  local status=0
  bash "$root/bin/fm-commitment-review.sh" scan > "$fixture/scan" || status=$?
  [ "$status" -eq 2 ] || fail "unavailable native scan did not report failure at $FM_TEST_EPOCH"
}
scan_with_timing() {  # <loop-entry> <after-pending> <after-secondmate> <after-procevent> <after-surface> <call-entry> <prior-exit> <prior-rc>
  FM_COMMITMENT_REVIEW_LOOP_ENTRY_EPOCH=$1 \
    FM_COMMITMENT_REVIEW_AFTER_PENDING_EPOCH=$2 \
    FM_COMMITMENT_REVIEW_AFTER_SECONDMATE_EPOCH=$3 \
    FM_COMMITMENT_REVIEW_AFTER_PROCEVENT_EPOCH=$4 \
    FM_COMMITMENT_REVIEW_AFTER_SURFACE_EPOCH=$5 \
    FM_COMMITMENT_REVIEW_CALL_ENTRY_EPOCH=$6 \
    FM_COMMITMENT_REVIEW_PRIOR_CALL_EXIT_EPOCH=$7 \
    FM_COMMITMENT_REVIEW_PRIOR_CALL_RC=$8 \
    bash "$root/bin/fm-commitment-review.sh" scan > "$fixture/scan" \
    || fail "timed scan at $FM_TEST_EPOCH"
}
stamp() { fm_touch_epoch "$FM_TEST_EPOCH" "$marker" || fail 'marker timestamp'; }
count() { grep -Fc 'commitment review due: task=followup ' "$queue" || true; }
ack() {
  bash "$root/bin/fm-wake-drain.sh" > "$fixture/drain" 2> "$fixture/drain.err" || fail 'drain'
  local line seq generation
  line=$(grep 'WAKE_ACK_REQUIRED:' "$fixture/drain.err" | tail -1)
  seq=$(printf '%s\n' "$line" | sed -n 's/.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p')
  generation=${line##*--recovery-generation }
  [ -n "$seq" ] && [ -n "$generation" ] || fail 'missing current-generation ACK'
  bash "$root/bin/fm-wake-drain.sh" --ack-through "$seq" --recovery-generation "$generation" > "$fixture/ack" 2>&1 || fail 'ACK'
}
: > "$FM_TEST_ACTIONS"
: > "$FM_TEST_SHOWS"
scan
[ "$(count)" -eq 1 ] || fail 't=0 initial review'
ln -s "$fixture/unusable-ack-directory" "$FM_HOME/state/.commitment-review-acks"
bash "$root/bin/fm-wake-drain.sh" > "$fixture/failed-drain" 2> "$fixture/failed-drain.err" || fail 'failed receipt drain'
failed_ack=$(grep 'WAKE_ACK_REQUIRED:' "$fixture/failed-drain.err" | tail -1)
failed_seq=$(printf '%s\n' "$failed_ack" | sed -n 's/.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p')
failed_generation=${failed_ack##*--recovery-generation }
[ -n "$failed_seq" ] && [ -n "$failed_generation" ] || fail 'failed receipt drain lacked an ACK'
failed_rc=0
bash "$root/bin/fm-wake-drain.sh" --ack-through "$failed_seq" --recovery-generation "$failed_generation" > "$fixture/failed-ack" 2>&1 || failed_rc=$?
[ "$failed_rc" -ne 0 ] && [ "$(count)" -eq 1 ] && [ ! -e "$fixture/unusable-ack-directory" ] \
  || fail 'unwritable receipt consumed a recoverable review row'
rm "$FM_HOME/state/.commitment-review-acks"
ack
[ ! -s "$queue" ] || fail 't=0 ACK did not consume review'
stamp
FM_TEST_EPOCH=$((base + 180)); export FM_TEST_EPOCH
: > "$FM_TEST_SHOWS"
scan
[ -s "$FM_TEST_SHOWS" ] && [ "$(count)" -eq 0 ] || fail 't=180 ordinary scan bookkeeping'
stamp
FM_TEST_EPOCH=$((base + 300)); export FM_TEST_EPOCH
: > "$FM_TEST_SHOWS"
scan
[ -s "$FM_TEST_SHOWS" ] && [ "$(count)" -eq 1 ] || fail 't=300 follow-up missed deadline'
[ ! -s "$FM_TEST_ACTIONS" ] || fail 'review repeated a native action'
stamp
FM_TEST_EPOCH=$((base + 360)); export FM_TEST_EPOCH
: > "$FM_TEST_SHOWS"
scan
[ ! -s "$FM_TEST_SHOWS" ] && [ "$(count)" -eq 1 ] || fail 't=360 pending review duplicated or scan budget lost'
bash -c '. bin/fm-wake-lib.sh; fm_wake_append check unrelated-key "unrelated row"' || fail 'unrelated queue row'
unrelated=$(grep -F $'\tcheck\tunrelated-key\t' "$queue")
old_key=$(awk -F '\t' '$3 == "check" && $5 ~ /task=followup / {print $4}' "$queue")
"$real_axi" update followup --priority 3 --file "$backlog" >/dev/null || fail 'native update'
mkdir -p "$FM_HOME/state/followup.inbox"
printf 'schema=fm-task-inbox.v1\nat=%s\n\ndelivery names followup\n' \
  "$(iso_epoch "$FM_TEST_EPOCH")" > "$FM_HOME/state/followup.inbox/001.msg"
scan
[ "$(count)" -eq 1 ] || fail 'changed fingerprint left duplicate pending review'
new_key=$(awk -F '\t' '$3 == "check" && $5 ~ /task=followup / {print $4}' "$queue")
[ "$old_key" != "$new_key" ] || fail 'changed native row kept old fingerprint'
grep -Fx "$unrelated" "$queue" >/dev/null || fail 'unrelated row removed'
ack
[ "$(count)" -eq 0 ] || fail 'current-generation ACK left review pending'
grep -Fx "$unrelated" "$queue" >/dev/null && fail 'unrelated row was not acknowledged with the presented batch'
FM_TEST_EPOCH=$((base + 540)); export FM_TEST_EPOCH
scan
[ "$(count)" -eq 0 ] || fail 'follow-up was not spaced after ACK'
stamp
FM_TEST_EPOCH=$((base + 660)); export FM_TEST_EPOCH
scan
[ "$(count)" -eq 1 ] || fail 'changed fingerprint lost subsequent spaced follow-up'
[ ! -s "$FM_TEST_ACTIONS" ] || fail 'native task action repeated'
ack
stamp
cat > "$fixture/bin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = show ] && [ "${2:-}" = followup ]; then printf x >> "$FM_TEST_SHOWS"; exit 124; fi
exec "$FM_TEST_REAL_AXI" "$@"
SH
chmod +x "$fixture/bin/tasks-axi"
FM_TEST_EPOCH=$((base + 840)); export FM_TEST_EPOCH
scan_unavailable
stamp
FM_TEST_EPOCH=$((base + 960)); export FM_TEST_EPOCH
: > "$FM_TEST_SHOWS"
scan_unavailable
[ -s "$FM_TEST_SHOWS" ] && [ "$(count)" -eq 0 ] || fail 'due UNKNOWN native read was not deferred safely'
[ "$(stat_mtime "$marker")" -ne "$((base + 840))" ] || fail 'due UNKNOWN scan did not advance its throttle marker'
stamp
FM_TEST_EPOCH=$((base + 961)); export FM_TEST_EPOCH
: > "$FM_TEST_SHOWS"
scan_unavailable
[ ! -s "$FM_TEST_SHOWS" ] || fail 'UNKNOWN due scan bypassed the unchanged scan budget repeatedly'
cat > "$fixture/bin/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in add|start|done|update|hold|unhold|block|unblock) printf '%s\n' "$1" >> "$FM_TEST_ACTIONS" ;; esac
if [ "${1:-}" = show ]; then printf x >> "$FM_TEST_SHOWS"; fi
exec "$FM_TEST_REAL_AXI" "$@"
SH
chmod +x "$fixture/bin/tasks-axi"
"$real_axi" add trace-peer 'second enrolled diagnostic subject' --body $'Owner: Numa\nFinish line: Preserve bounded evidence\nNext action: Continue authorized observation' --file "$backlog" >/dev/null || fail 'diagnostic peer add'
printf '<!-- fm-commitment-intake:v2 id=trace-peer home=%s request=22222222-2222-2222-2222-222222222222 digest=%064d -->\n' "${home_hash:0:32}" 0 >> "$FM_HOME/data/commitments.md"
printf 'v1\ntask=followup\ntask=trace-peer\n' > "$FM_HOME/state/.commitment-review-diagnostic-enable"
chmod 600 "$FM_HOME/state/.commitment-review-diagnostic-enable"
rm -f "$marker"
FM_TEST_EPOCH=$((base + 1200)); export FM_TEST_EPOCH
: > "$FM_TEST_SHOWS"
scan
trace="$FM_HOME/state/.commitment-review-diagnostic"
[ "$(stat_mode_uid_links "$trace")" = "600:$(id -u):1" ] || fail 'diagnostic trace is not owner-only and single-link'
[ "$(grep -Ec '^task=(followup|trace-peer) ' "$trace")" -eq 2 ] || fail 'diagnostic trace did not retain exactly the selected two commitments'
grep -F 'native=read' "$trace" >/dev/null || fail 'diagnostic trace did not bind a natural native-row evaluation'
grep -F 'outcome=' "$trace" >/dev/null || fail 'diagnostic trace omitted publication or deferral outcome'
! grep -F 'Owner:' "$trace" >/dev/null || fail 'diagnostic trace retained task body text'
[ ! -s "$FM_TEST_ACTIONS" ] || fail 'diagnostic output repeated a native task action'
grep -F 'loop_entry_epoch=unavailable after_pending_epoch=unavailable after_secondmate_epoch=unavailable after_procevent_epoch=unavailable after_surface_epoch=unavailable call_entry_epoch=unavailable prior_call_exit_epoch=unavailable prior_call_rc=unavailable' "$trace" >/dev/null \
  || fail 'direct producer scan invented caller timing context'
stamp
FM_TEST_EPOCH=$((base + 1201)); export FM_TEST_EPOCH
: > "$FM_TEST_SHOWS"
scan_with_timing $((base + 1190)) $((base + 1191)) $((base + 1192)) $((base + 1193)) $((base + 1194)) $((base + 1195)) $((base + 1180)) 7
[ ! -s "$FM_TEST_SHOWS" ] || fail 'diagnostic trace performed a second native evaluation under the unchanged scan budget'
grep -F "loop_entry_epoch=$((base + 1190)) after_pending_epoch=$((base + 1191)) after_secondmate_epoch=$((base + 1192)) after_procevent_epoch=$((base + 1193)) after_surface_epoch=$((base + 1194)) call_entry_epoch=$((base + 1195)) prior_call_exit_epoch=$((base + 1180)) prior_call_rc=7" "$trace" >/dev/null \
  || fail 'diagnostic trace did not retain supplied natural-call timing context'
stamp
FM_TEST_EPOCH=$((base + 1202)); export FM_TEST_EPOCH
scan_with_timing invalid $((base + 1200)) $((base + 1199)) $((base + 1201)) $((base + 1201)) $((base + 1201)) $((base + 1190)) 0
grep -F "loop_entry_epoch=unavailable after_pending_epoch=$((base + 1200)) after_secondmate_epoch=unavailable after_procevent_epoch=$((base + 1201)) after_surface_epoch=$((base + 1201)) call_entry_epoch=$((base + 1201)) prior_call_exit_epoch=$((base + 1190)) prior_call_rc=0" "$trace" >/dev/null \
  || fail 'invalid loop entry hid independent ordered call and prior timing'
stamp
FM_TEST_EPOCH=$((base + 1203)); export FM_TEST_EPOCH
scan_with_timing $((base + 1190)) $((base + 1191)) $((base + 1192)) $((base + 1193)) $((base + 1194)) '' $((base + 1180)) 7
grep -F "loop_entry_epoch=$((base + 1190)) after_pending_epoch=$((base + 1191)) after_secondmate_epoch=$((base + 1192)) after_procevent_epoch=$((base + 1193)) after_surface_epoch=$((base + 1194)) call_entry_epoch=unavailable prior_call_exit_epoch=$((base + 1180)) prior_call_rc=7" "$trace" >/dev/null \
  || fail 'missing call entry discarded ordered predecessor and prior evidence'
stamp
FM_TEST_EPOCH=$((base + 1204)); export FM_TEST_EPOCH
scan_with_timing invalid $((base + 1191)) $((base + 1190)) $((base + 1192)) $((base + 1193)) '' $((base + 1180)) 7
grep -F "loop_entry_epoch=unavailable after_pending_epoch=$((base + 1191)) after_secondmate_epoch=unavailable after_procevent_epoch=$((base + 1192)) after_surface_epoch=$((base + 1193)) call_entry_epoch=unavailable prior_call_exit_epoch=$((base + 1180)) prior_call_rc=7" "$trace" >/dev/null \
  || fail 'missing call and loop entry lost independent ordered predecessors'
stamp
FM_TEST_EPOCH=$((base + 1205)); export FM_TEST_EPOCH
scan_with_timing ../../unsafe 9999999999999999999 1 2 3 9999999999999999999 $((base + 1190)) 256
grep -F 'loop_entry_epoch=unavailable after_pending_epoch=unavailable after_secondmate_epoch=1 after_procevent_epoch=2 after_surface_epoch=3 call_entry_epoch=unavailable prior_call_exit_epoch=unavailable prior_call_rc=unavailable' "$trace" >/dev/null \
  || fail 'invalid samples hid independently valid predecessor timing'
! grep -F '../../unsafe' "$trace" >/dev/null || fail 'diagnostic trace retained unsafe caller timing input'
cp "$trace" "$fixture/trace-before-disabled"
mv "$FM_HOME/state/.commitment-review-diagnostic-enable" "$fixture/diagnostic-enable-disabled"
stamp
FM_TEST_EPOCH=$((base + 1206)); export FM_TEST_EPOCH
scan_with_timing $((base + 1200)) $((base + 1200)) $((base + 1200)) $((base + 1201)) $((base + 1201)) $((base + 1201)) $((base + 1199)) 0
cmp -s "$trace" "$fixture/trace-before-disabled" || fail 'disabled diagnostic capture published timing output'
mv "$fixture/diagnostic-enable-disabled" "$FM_HOME/state/.commitment-review-diagnostic-enable"
cp "$trace" "$fixture/trace-before-clock-failure"
stamp
FM_TEST_EPOCH=clock-failure; export FM_TEST_EPOCH
clock_rc=0
bash "$root/bin/fm-commitment-review.sh" scan > "$fixture/clock-failure" || clock_rc=$?
[ "$clock_rc" -eq 1 ] || fail 'invalid diagnostic clock did not preserve the native scan failure'
cmp -s "$trace" "$fixture/trace-before-clock-failure" || fail 'failed diagnostic clock published a reconstructed timing row'
FM_TEST_EPOCH=$((base + 1206)); export FM_TEST_EPOCH
for offset in 1207 1208 1209 1210 1211 1212 1213 1214; do
  FM_TEST_EPOCH=$((base + offset)); export FM_TEST_EPOCH
  stamp
  scan
done
[ "$(wc -l < "$trace")" -le 16 ] || fail 'diagnostic trace retention exceeded its bounded maximum'
queue_before=$(cat "$queue")
unsafe="$fixture/unsafe-diagnostic-target"
rm -f "$trace"
ln -s "$unsafe" "$trace"
FM_TEST_EPOCH=$((base + 1215)); export FM_TEST_EPOCH
stamp
scan
[ -L "$trace" ] && [ ! -e "$unsafe" ] || fail 'unsafe diagnostic destination was followed or replaced'
[ "$(cat "$queue")" = "$queue_before" ] || fail 'diagnostic output failure changed the durable review queue'
delayed_home="$fixture/delayed-home"
mkdir -p "$delayed_home/data" "$delayed_home/state" "$delayed_home/config"
export FM_HOME="$delayed_home" FM_STATE_OVERRIDE="$delayed_home/state"
backlog="$FM_HOME/data/backlog.md"
queue="$FM_HOME/state/.wake-queue"
marker="$FM_HOME/state/.commitment-review"
FM_TEST_EPOCH=$((base + 2000)); export FM_TEST_EPOCH
"$real_axi" add delayed 'delayed acknowledgement' --body $'Owner: Numa\nFinish line: Finish with evidence\nNext action: Continue authorized work' --file "$backlog" >/dev/null || fail 'delayed native add'
home_hash=$(printf '%s' "$FM_HOME|$FM_STATE_OVERRIDE" | sha256_text)
printf '<!-- fm-commitment-intake:v2 id=delayed home=%s request=33333333-3333-3333-3333-333333333333 digest=%064d -->\n' "${home_hash:0:32}" 0 > "$FM_HOME/data/commitments.md"
scan
bash -c '. "$1"; fm_supervision_needed "$2"' _ "$root/bin/fm-supervision-lib.sh" "$FM_HOME/state" \
  || fail 'commitment-only home did not require supervision'
[ "$(grep -Fc 'commitment review due: task=delayed ' "$queue")" -eq 1 ] || fail 'delayed initial review missing'
FM_TEST_EPOCH=$((base + 2400)); export FM_TEST_EPOCH
scan
[ "$(grep -Fc 'commitment review due: task=delayed ' "$queue")" -eq 1 ] || fail 'unacknowledged review was duplicated'
FM_TEST_EPOCH=$((base + 2420)); export FM_TEST_EPOCH
ack
[ ! -s "$queue" ] || fail 'delayed review ACK left a pending row'
FM_TEST_EPOCH=$((base + 2600)); export FM_TEST_EPOCH
scan
[ ! -s "$queue" ] || fail 'follow-up ran before 300 seconds after delayed ACK'
FM_TEST_EPOCH=$((base + 2719)); export FM_TEST_EPOCH
scan
[ ! -s "$queue" ] || fail 'follow-up ran at 299 seconds after delayed ACK'
FM_TEST_EPOCH=$((base + 2720)); export FM_TEST_EPOCH
scan
[ "$(grep -Fc 'commitment review due: task=delayed ' "$queue")" -eq 1 ] || fail 'delayed ACK follow-up did not arrive at 300 seconds'
mkfifo "$FM_HOME/state/delayed.status"
FM_TEST_EPOCH=$((base + 2721)); export FM_TEST_EPOCH
fm_run_timed 8 bash "$root/bin/fm-commitment-review.sh" scan > "$fixture/fifo-scan" \
  || fail 'status FIFO blocked bounded metadata evidence read'
rm "$FM_HOME/state/delayed.status"
[ "$(grep -Fc 'commitment review due: task=delayed ' "$queue")" -eq 1 ] || fail 'status metadata changed pending review count'
cat > "$fixture/bin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = show ] && [ "${2:-}" = delayed ]; then : > "$FM_TEST_SLOW_ENTERED"; sleep 5; fi
exec "$FM_TEST_REAL_AXI" "$@"
SH
chmod +x "$fixture/bin/tasks-axi"
export FM_TEST_SLOW_ENTERED="$fixture/slow-entered"
FM_TEST_EPOCH=$((base + 3000)); export FM_TEST_EPOCH
start_seconds=$SECONDS
scan_rc=0
fm_run_timed 1 bash "$root/bin/fm-commitment-review.sh" scan-work > "$fixture/slow-scan" 2> "$fixture/slow-scan.err" || scan_rc=$?
case "$scan_rc" in 124|125) bounded=yes ;; *) bounded=no ;; esac
[ "$bounded" = yes ] && [ -e "$FM_TEST_SLOW_ENTERED" ] && [ "$((SECONDS - start_seconds))" -ge 1 ] && [ "$((SECONDS - start_seconds))" -lt 4 ] \
  || fail "isolated scan-work deadline did not bound slow native read (status $scan_rc elapsed $((SECONDS - start_seconds))s; $(< "$fixture/slow-scan.err"))"
rm "$fixture/bin/tasks-axi"
"$real_axi" start delayed --file "$backlog" >/dev/null || fail 'delayed native start'
"$real_axi" 'done' delayed --file "$backlog" >/dev/null || fail 'delayed native done'
scan
grep -Fxq 'active=0' "$marker" || fail 'settled native task left an active review marker'
if bash -c '. "$1"; fm_supervision_needed "$2"' _ "$root/bin/fm-supervision-lib.sh" "$FM_HOME/state"; then
  fail 'settled commitment-only home still required supervision'
fi
alternate_state="$fixture/alternate-state"
mkdir -p "$alternate_state" "$fixture/alternate-data"
export FM_HOME="$fixture/alternate-home" FM_STATE_OVERRIDE="$alternate_state"
mkdir -p "$FM_HOME/data" "$FM_HOME/config"
home_hash=$(printf '%s' "$FM_HOME|$FM_STATE_OVERRIDE" | sha256_text)
printf '<!-- fm-commitment-intake:v2 id=alternate home=%s request=11111111-1111-1111-1111-111111111111 digest=%064d -->\n' "${home_hash:0:32}" 0 > "$FM_HOME/data/commitments.md"
bash -c '. "$1"; fm_supervision_needed "$2"' _ "$root/bin/fm-supervision-lib.sh" "$alternate_state" \
  || fail 'alternate state redirected the default home ledger'
rm "$FM_HOME/data/commitments.md"
printf '<!-- fm-commitment-intake:v2 id=alternate home=%s request=11111111-1111-1111-1111-111111111111 digest=%064d -->\n' "${home_hash:0:32}" 0 > "$fixture/alternate-data/commitments.md"
FM_DATA_OVERRIDE="$fixture/alternate-data" bash -c '. "$1"; fm_supervision_needed "$2"' _ "$root/bin/fm-supervision-lib.sh" "$alternate_state" \
  || fail 'alternate data was not used with the caller home'

growth_home="$fixture/growth-home"
mkdir -p "$growth_home/data" "$growth_home/state" "$growth_home/config"
export FM_HOME="$growth_home" FM_STATE_OVERRIDE="$growth_home/state"
backlog="$FM_HOME/data/backlog.md"
queue="$FM_HOME/state/.wake-queue"
marker="$FM_HOME/state/.commitment-review"
home_hash=$(printf '%s' "$FM_HOME|$FM_STATE_OVERRIDE" | sha256_text)
for n in $(seq 1 34); do
  id="growth-$n"
  "$real_axi" add "$id" "growth task $n" --body $'Owner: Numa\nFinish line: Deliver with evidence\nNext action: Continue authorized work' --file "$backlog" >/dev/null || fail 'growth native add'
  printf '<!-- fm-commitment-intake:v2 id=%s home=%s request=11111111-1111-1111-1111-111111111111 digest=%064d -->\n' "$id" "${home_hash:0:32}" 0 >> "$FM_HOME/data/commitments.md"
done
cat > "$fixture/bin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = show ]; then printf '%s\n' "$2" >> "$FM_TEST_SHOW_LOG"; sleep 0.4; fi
exec "$FM_TEST_REAL_AXI" "$@"
SH
chmod +x "$fixture/bin/tasks-axi"
export FM_TEST_SHOW_LOG="$fixture/growth-shows"
: > "$FM_TEST_SHOW_LOG"
for cycle in 1 2 3; do
  fm_run_timed 30 bash "$root/bin/fm-commitment-review.sh" scan > "$fixture/growth-scan" || fail "growth scan cycle $cycle"
  if [ "$cycle" -lt 3 ]; then
    [ -f "$FM_HOME/state/.commitment-review-progress" ] || fail 'incomplete growth scan claimed completion'
    bash "$root/bin/fm-commitment-review.sh" needed || fail 'incomplete growth scan disabled supervision'
    "$real_axi" update growth-1 --body "$(printf 'Owner: Numa\nFinish line: Deliver with evidence\nNext action: Updated between cycles %s' "$cycle")" --file "$backlog" >/dev/null \
      || fail 'could not change early native evidence between scan chunks'
    cursor_id=growth-$((16 * cycle))
    printf '<!-- fm-commitment-cancel:v1 id=%s home=%s -->\n' "$cursor_id" "${home_hash:0:32}" >> "$FM_HOME/data/commitments.md"
    new_id=growth-$((34 + cycle))
    "$real_axi" add "$new_id" "new authorized task $cycle" --body $'Owner: Numa\nFinish line: Deliver with evidence\nNext action: Continue authorized work' --file "$backlog" >/dev/null || fail 'could not add task during scan progress'
    printf '<!-- fm-commitment-intake:v2 id=%s home=%s request=22222222-2222-2222-2222-222222222222 digest=%064d -->\n' "$new_id" "${home_hash:0:32}" 0 >> "$FM_HOME/data/commitments.md"
    if [ "$cycle" -eq 2 ]; then
      printf '<!-- fm-commitment-intake:v2 id=growth-16 home=%s request=33333333-3333-3333-3333-333333333333 digest=%064d -->\n' "${home_hash:0:32}" 0 >> "$FM_HOME/data/commitments.md"
    fi
  fi
done
[ ! -e "$FM_HOME/state/.commitment-review-progress" ] || fail 'completed growth scan retained progress'
[ "$(sort -u "$FM_TEST_SHOW_LOG" | wc -l)" -eq 36 ] || fail 'growth scan starved an enrolled native row'
for tail_id in growth-33 growth-34 growth-35 growth-36; do
  grep -F "task=$tail_id " "$queue" >/dev/null || fail "growth scan starved $tail_id"
done
[ -f "$marker" ] || fail 'growth scan did not finish its marker'
fm_run_timed 30 bash "$root/bin/fm-commitment-review.sh" scan > "$fixture/growth-recheck" || fail 'changed early task was not revisited'
[ "$(grep -c '^growth-1$' "$FM_TEST_SHOW_LOG")" -ge 2 ] && [ "$(grep -c '^growth-16$' "$FM_TEST_SHOW_LOG")" -ge 2 ] \
  || fail 'changed early task or re-opt-in was never re-evaluated'

native_home="$fixture/nonmarkdown-home"
mkdir -p "$native_home/data" "$native_home/state" "$native_home/config"
export FM_HOME="$native_home" FM_STATE_OVERRIDE="$native_home/state"
home_hash=$(printf '%s' "$FM_HOME|$FM_STATE_OVERRIDE" | sha256_text)
printf '<!-- fm-commitment-intake:v2 id=native home=%s request=11111111-1111-1111-1111-111111111111 digest=%064d -->\n' "${home_hash:0:32}" 0 > "$FM_HOME/data/commitments.md"
printf 'done\n' > "$fixture/native-state"
cat > "$fixture/bin/tasks-axi" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = show ] || exit 2
printf '%s\n' "$2" >> "$FM_TEST_SHOW_LOG"
if [ "${FM_TEST_DONE_ON_SECOND_SHOW:-0}" = 1 ] && [ "$(wc -l < "$FM_TEST_SHOW_LOG")" -eq 2 ]; then
  printf 'done\n' > "$FM_TEST_NATIVE_STATE"
fi
printf '  state: %s\n  held: no\n  blocked: no\n  priority: 2\n  created: 2026-01-01\n  blocked_by: none\n  body: "Owner: Numa\\nFinish line: Deliver\\nNext action: Proceed"\n' "$(< "$FM_TEST_NATIVE_STATE")"
SH
chmod +x "$fixture/bin/tasks-axi"
export FM_TEST_NATIVE_STATE="$fixture/native-state" FM_TEST_SHOW_LOG="$fixture/native-shows" TASKS_AXI_BACKEND=sqlite
: > "$FM_TEST_SHOW_LOG"
bash "$root/bin/fm-commitment-review.sh" scan > "$fixture/native-done" || fail 'nonmarkdown native done scan'
grep -Fxq 'active=0' "$FM_HOME/state/.commitment-review" || fail 'nonmarkdown native task was not observed done'
bash "$root/bin/fm-commitment-review.sh" needed || fail 'unsupported native evidence incorrectly disabled supervision'
printf 'queued\n' > "$fixture/native-state"
bash "$root/bin/fm-commitment-review.sh" scan > "$fixture/native-reopened" || fail 'nonmarkdown native reopen scan'
if ! { [ "$(wc -l < "$FM_TEST_SHOW_LOG")" -eq 2 ] && grep -F 'task=native ' "$FM_HOME/state/.wake-queue" >/dev/null; }; then
  fail 'nonmarkdown reopened task was hidden behind a stale marker'
fi
: > "$FM_TEST_SHOW_LOG"
FM_TEST_DONE_ON_SECOND_SHOW=1 bash "$root/bin/fm-commitment-review.sh" ready > "$fixture/ready-completed" \
  || fail 'ready could not recheck a concurrently completed task'
if ! { [ "$(wc -l < "$FM_TEST_SHOW_LOG")" -eq 2 ] && [ "$(< "$FM_TEST_NATIVE_STATE")" = 'done' ]; }; then
  fail 'ready fixture did not finish the task between its native reads'
fi
! grep -F 'task=native needs native Owner, Finish line, Next action clarification' "$fixture/ready-completed" >/dev/null \
  || fail 'ready reported native completion as missing fields'
! grep -F 'task=native priority=' "$fixture/ready-completed" >/dev/null \
  || fail 'ready selected a completed native task'
# The portable-shell half runs as its own fresh home so the main scenario's
# shared fixture state cannot mask a portability regression.
fm_run_timed 120 bash "$root/tests/fm-commitment-followup.test.sh" --portability-fixture \
  || fail 'portable ordered ledger replay and timed scan child'
printf 'ok - follow-up and bounded resumable native review\n'
