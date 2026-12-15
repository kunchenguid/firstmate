#!/usr/bin/env bash
# Run the native commitment review lifecycle independently of any watcher:
# an unavailable native read still publishes due rows and exits 2, a settled
# task retires its pending row while an unrelated queue row survives, and
# `ready` reports urgent work in priority order while naming unreadable and
# vanished enrollments as unknown rather than silently dropping them.
set -eu
cd "$(dirname "${BASH_SOURCE[0]}")/.."
root=$PWD
# shellcheck source=tests/lib.sh
. "$root/tests/lib.sh"
# Portable sha256: macOS ships shasum, not sha256sum.
sha256_text() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; }

fixture=$(mktemp -d "$PWD/.commitment-review-fixture.XXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
home="$fixture/home"
mkdir -p "$home/data" "$home/state" "$home/config" "$fixture/fakebin"
backlog="$home/data/backlog.md"
for id in settled unreadable urgent; do
  priority=4
  [ "$id" != urgent ] || priority=0
  TASKS_AXI_BACKEND=markdown tasks-axi add "$id" "Native $id work" --priority "$priority" \
    --body "$(printf 'Owner: Numa\nFinish line: Complete %s\nNext action: Work on %s' "$id" "$id")" \
    --file "$backlog" >/dev/null || fail "native add $id"
done
digest=$(printf '%s' "$home|$home/state" | sha256_text)
digest=${digest:0:32}
printf '# Commitment bindings\n\n' > "$home/data/commitments.md"
for id in settled unreadable urgent; do
  printf '<!-- fm-commitment-intake:v2 id=%s home=%s request=11111111-1111-1111-1111-111111111111 digest=%064d -->\n' \
    "$id" "$digest" 0 >> "$home/data/commitments.md"
done
printf '<!-- fm-commitment-intake:v2 id=vanished home=%s request=11111111-1111-1111-1111-111111111111 digest=%064d -->\n' \
  "$digest" 0 >> "$home/data/commitments.md"
printf '#!/usr/bin/env bash\nprintf "state: working · source: run-step · fixture activity\\n"\n' > "$fixture/crew-state"
chmod +x "$fixture/crew-state"
export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CREW_STATE_BIN="$fixture/crew-state" TASKS_AXI_BACKEND=markdown
expect_unknown_scan() {
  local scan_status=0
  bash bin/fm-commitment-review.sh scan >/dev/null || scan_status=$?
  [ "$scan_status" -eq 2 ] || fail 'scan with one unreadable native row did not report failure'
}
expect_unknown_scan
grep -F 'task=settled ' "$home/state/.wake-queue" >/dev/null || fail 'due row was not published'
bash -c '. bin/fm-wake-lib.sh; fm_wake_append check unrelated-key "unrelated row"' || fail 'unrelated queue row'
unrelated=$(grep -F $'\tcheck\tunrelated-key\t' "$home/state/.wake-queue")
touch "$home/state/settled.meta"
TASKS_AXI_BACKEND=markdown tasks-axi start settled --file "$backlog" >/dev/null || fail 'native start'
TASKS_AXI_BACKEND=markdown tasks-axi 'done' settled --file "$backlog" >/dev/null || fail 'native done'
bash bin/fm-commitment-review.sh ready > "$fixture/settled-ready" || fail 'ready'
! grep -F 'task=settled ' "$fixture/settled-ready" >/dev/null || fail 'ready selected a done task'
expect_unknown_scan
! grep -F 'task=settled ' "$home/state/.wake-queue" >/dev/null || fail 'done task kept its pending row'
grep -Fx "$unrelated" "$home/state/.wake-queue" >/dev/null || fail 'retiring a done task removed an unrelated row'
[ -f "$home/state/settled.meta" ] || fail 'review retired a done task metadata file'
real_axi=${FM_TEST_REAL_AXI:-$(command -v tasks-axi)} || fail 'tasks-axi unavailable'
cat > "$fixture/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = show ] && [ "${2:-}" = unreadable ]; then exit 124; fi
exec "$FM_TEST_REAL_AXI" "$@"
SH
chmod +x "$fixture/fakebin/tasks-axi"
fm_touch_epoch "$(( $(date +%s) - 181 ))" "$home/state/.commitment-review"
scan_status=0
PATH="$fixture/fakebin:$PATH" FM_TEST_REAL_AXI="$real_axi" bash bin/fm-commitment-review.sh scan >/dev/null || scan_status=$?
[ "$scan_status" -eq 2 ] || fail 'scan with a timed-out native read did not report failure'
PATH="$fixture/fakebin:$PATH" FM_TEST_REAL_AXI="$real_axi" bash bin/fm-commitment-review.sh ready > "$fixture/selected" || fail 'ready with unknown rows'
grep -F 'task=urgent priority=0 ' "$fixture/selected" >/dev/null || fail 'ready dropped urgent work'
grep -F 'task=unreadable native evidence unavailable' "$fixture/selected" >/dev/null || fail 'ready hid an unreadable enrollment'
grep -F 'task=vanished native evidence unavailable' "$fixture/selected" >/dev/null || fail 'ready hid a vanished enrollment'
PATH="$fixture/fakebin:$PATH" FM_TEST_REAL_AXI="$real_axi" bash bin/fm-wake-drain.sh > "$fixture/drained" 2> "$fixture/drain-errors" || fail 'drain'
grep -F 'task=urgent priority=0 ' "$fixture/drained" >/dev/null || fail 'drain did not project commitment next work'
grep -F 'COMMITMENT NATIVE READ UNKNOWN:' "$fixture/drained" >/dev/null || fail 'drain hid the unknown native reads'
ack=$(grep 'WAKE_ACK_REQUIRED:' "$fixture/drain-errors" | tail -1)
seq=$(printf '%s\n' "$ack" | sed -n 's/.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p')
generation=${ack##*--recovery-generation }
[ -n "$seq" ] && [ -n "$generation" ] || fail 'missing current-generation ACK'
bash bin/fm-wake-drain.sh --ack-through "$seq" --recovery-generation "$generation" > "$fixture/ack" 2>&1 || fail 'ACK'
[ ! -s "$home/state/.wake-queue" ] || fail 'ACK left a pending row'
fm_touch_epoch "$(( $(date +%s) - 181 ))" "$home/state/.commitment-review"
expect_unknown_scan
[ ! -s "$home/state/.wake-queue" ] || fail 'unchanged unknown rows were re-queued'
grep -E '^notified=(unreadable|urgent):[a-f0-9]{32}:[0-9]+$' "$home/state/.commitment-review" > "$fixture/receipts" || fail 'notification receipts missing'
[ "$(wc -l < "$fixture/receipts")" -eq 2 ] || fail 'expected one receipt per notified commitment'
# --- owner path: a Pi- and an OMP-named primary session authenticates --------
# state/.lock line 1 is the owning harness pid and the extension marker names
# that same owner, so drive the real tool from a child of a harness-shaped
# process instead of asserting the marker parser in isolation.
owner_case() {  # <marker-name> <harness-name>
  local marker_name=$1 harness=$2 dir state
  dir="$fixture/owner-$harness"
  state="$dir/state"
  mkdir -p "$state" "$dir/data" "$dir/config" "$fixture/bin"
  ln -sf "$(command -v bash)" "$fixture/bin/$harness"
  cat > "$fixture/owner-$harness.sh" <<SH
#!/usr/bin/env bash
set -eu
printf '%s\n' "\$\$" > "$state/.lock"
generation=\$(sed -n '1p' "$state/.lock")
if [ "$marker_name" = .pi-watch-extension-loaded ]; then
  generation=owner-$harness
  printf 'sha256:fixture\n%s\ngeneration=%s phase=active\n' "\$\$" "\$generation" > "$state/$marker_name"
else
  printf 'sha256:fixture\n%s\n' "\$\$" > "$state/$marker_name"
fi
FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_COMMITMENT_OWNER_MARKER="$marker_name" \
  bash "$root/bin/fm-commitment-review.sh" validate-owner "\$generation"
# A different generation must be refused, so the passing case above cannot be
# vacuous.
if FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_COMMITMENT_OWNER_MARKER="$marker_name" \
    bash "$root/bin/fm-commitment-review.sh" validate-owner not-the-owner; then
  exit 1
fi
SH
  chmod +x "$fixture/owner-$harness.sh"
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID "$fixture/bin/$harness" "$fixture/owner-$harness.sh" \
    || fail "owner path failed for $harness"
}
owner_case .pi-watch-extension-loaded pi
owner_case .omp-watch-extension-loaded omp
printf 'ok - native settlement, uncertain reads, ordered readiness, and Pi/OMP ownership\n'
