#!/usr/bin/env bash
# Run the native commitment review lifecycle independently of any watcher:
# an unavailable native read still publishes due rows and exits 2, a settled
# task retires its pending row while an unrelated queue row survives, and
# `ready` reports urgent work in priority order while naming unreadable
# enrollments as unknown and skipping vanished ones.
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
  body=$(printf 'Owner: Numa\nFinish line: Complete %s\nNext action: Work on %s' "$id" "$id")
  [ "$id" != urgent ] || body="$body"$'\nDeadline: 2030-01-01'
  TASKS_AXI_BACKEND=markdown tasks-axi add "$id" "Native $id work" --priority "$priority" \
    --body "$body" \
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
expect_scan() {  # <status>
  local expected=$1 scan_status=0
  bash bin/fm-commitment-review.sh scan >/dev/null || scan_status=$?
  [ "$scan_status" -eq "$expected" ] || fail "scan exited $scan_status, expected $expected"
}
expect_scan 0
grep -Fxq 'native_failure=0' "$home/state/.commitment-review" \
  || fail 'a vanished enrollment was recorded as a native read failure'
grep -F 'task=settled ' "$home/state/.wake-queue" >/dev/null || fail 'due row was not published'
bash -c '. bin/fm-wake-lib.sh; fm_wake_append check unrelated-key "unrelated row"' || fail 'unrelated queue row'
unrelated=$(grep -F $'\tcheck\tunrelated-key\t' "$home/state/.wake-queue")
touch "$home/state/settled.meta"
TASKS_AXI_BACKEND=markdown tasks-axi start settled --file "$backlog" >/dev/null || fail 'native start'
TASKS_AXI_BACKEND=markdown tasks-axi 'done' settled --file "$backlog" >/dev/null || fail 'native done'
bash bin/fm-commitment-review.sh ready > "$fixture/settled-ready" || fail 'ready'
! grep -F 'task=settled ' "$fixture/settled-ready" >/dev/null || fail 'ready selected a done task'
expect_scan 0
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
grep -F 'deadline=2030-01-01T00:00:00Z' "$fixture/selected" >/dev/null || fail 'ready did not render the deadline as readable UTC time'
grep -F 'task=unreadable native evidence unavailable' "$fixture/selected" >/dev/null || fail 'ready hid an unreadable enrollment'
! grep -F 'task=vanished ' "$fixture/selected" >/dev/null || fail 'ready reported a vanished enrollment as unknown'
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
expect_scan 0
[ ! -s "$home/state/.wake-queue" ] || fail 'unchanged unknown rows were re-queued'
grep -E '^notified=(unreadable|urgent):[a-f0-9]{32}:[0-9]+$' "$home/state/.commitment-review" > "$fixture/receipts" || fail 'notification receipts missing'
[ "$(wc -l < "$fixture/receipts")" -eq 2 ] || fail 'expected one receipt per notified commitment'
# A retired enrollment must not keep its notification receipt: the marker is
# rewritten from the current enrollment set, not from stale previous lines.
printf '<!-- fm-commitment-cancel:v1 id=urgent home=%s -->\n' "$digest" >> "$home/data/commitments.md"
fm_touch_epoch "$(( $(date +%s) - 181 ))" "$home/state/.commitment-review"
expect_scan 0
! grep -F 'notified=urgent:' "$home/state/.commitment-review" >/dev/null || fail 'a retired enrollment kept its notification receipt'
grep -F 'notified=unreadable:' "$home/state/.commitment-review" >/dev/null || fail 'pruning removed an active enrollment receipt'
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
FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
  bash "$root/bin/fm-commitment-review.sh" validate-owner "\$generation"
# A different generation must be refused, so the passing case above cannot be
# vacuous.
if FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
    bash "$root/bin/fm-commitment-review.sh" validate-owner not-the-owner; then
  exit 1
fi
SH
  chmod +x "$fixture/owner-$harness.sh"
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID -u FM_TASK_ID "$fixture/bin/$harness" "$fixture/owner-$harness.sh" \
    || fail "owner path failed for $harness"
}
owner_case .pi-watch-extension-loaded pi
owner_case .omp-watch-extension-loaded omp

claude_home="$fixture/owner-claude"
claude_state="$claude_home/state"
mkdir -p "$claude_state" "$claude_home/data" "$claude_home/config"
TASKS_AXI_BACKEND=markdown tasks-axi add claude-owned 'claude owned task' \
  --body $'Owner: Numa\nFinish line: Deliver with evidence\nNext action: Continue authorized work' \
  --file "$claude_home/data/backlog.md" >/dev/null || fail 'claude native add'
claude_hash=$(printf '%s' "$claude_home|$claude_state" | sha256_text)
claude_hash=${claude_hash:0:32}
printf '<!-- fm-commitment-intake:v2 id=claude-owned home=%s request=44444444-4444-4444-4444-444444444444 digest=%064d -->\n' \
  "$claude_hash" 0 > "$claude_home/data/commitments.md"
ln -sf "$(command -v bash)" "$fixture/bin/claude"
cat > "$fixture/owner-claude.sh" <<SH
#!/usr/bin/env bash
set -eu
printf '%s\n' "\$\$" > "$claude_state/.lock"
printf 'claude-session\n' > "$claude_state/.lock-session"
FM_HOME="$claude_home" FM_STATE_OVERRIDE="$claude_state" \\
  bash "$root/bin/fm-commitment-review.sh" validate-owner "\$\$"
FM_HOME="$claude_home" FM_STATE_OVERRIDE="$claude_state" \\
  bash "$root/bin/fm-commitment-review.sh" validate-intake claude-owned 44444444-4444-4444-4444-444444444444 $(printf '%064d' 0)
if FM_HOME="$claude_home" FM_STATE_OVERRIDE="$claude_state" \\
    bash "$root/bin/fm-commitment-review.sh" validate-intake claude-owned 44444444-4444-4444-4444-444444444444 $(printf '%064d' 1); then
  exit 1
fi
SH
chmod +x "$fixture/owner-claude.sh"
env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID -u FM_TASK_ID "$fixture/bin/claude" "$fixture/owner-claude.sh" \
  || fail 'Claude owner path failed'

# --- owner path: a Windows Claude session whose lock anchor is win:<pid> ---
# A tagged pid is valid only where the Windows boundary applies, so this case
# fakes that boundary (uname -s) and the ps -W table the bridge reads it
# through, while every other identity read still runs against the real
# processes: a claude-named shell holds the lock and the tool runs from its
# child, exactly as the Pi/OMP cases above.
win_home="$fixture/owner-win"
win_state="$win_home/state"
mkdir -p "$win_state" "$win_home/data" "$win_home/config" "$fixture/winbin"
TASKS_AXI_BACKEND=markdown tasks-axi add win-owned 'win owned task' \
  --body $'Owner: Numa\nFinish line: Deliver with evidence\nNext action: Continue authorized work' \
  --file "$win_home/data/backlog.md" >/dev/null || fail 'win native add'
real_ps=$(command -v ps) || fail 'ps unavailable'
real_uname=$(command -v uname) || fail 'uname unavailable'
cat > "$fixture/winbin/uname" <<'SH'
#!/usr/bin/env bash
if [ "$#" -eq 1 ] && [ "$1" = -s ]; then printf 'CYGWIN_NT-10.0\n'; exit 0; fi
exec "$FM_TEST_REAL_UNAME" "$@"
SH
cat > "$fixture/winbin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -W ]; then
  printf 'UID PID PPID WINPID STIME TTY TIME COMMAND\n'
  printf ' 1000 2000 1000 %s 0 ? 0 claude\n' "${FM_TEST_WIN_PID:-0}"
  exit 0
fi
exec "$FM_TEST_REAL_PS" "$@"
SH
chmod +x "$fixture/winbin/uname" "$fixture/winbin/ps"
win_digest=$(printf '%064d' 0)
win_request=66666666-6666-6666-6666-666666666666
cat > "$fixture/owner-win.sh" <<SH
#!/usr/bin/env bash
set -eu
printf 'win:%s\n' "\$\$" > "$win_state/.lock"
printf 'win-session\n' > "$win_state/.lock-session"
export CLAUDE_PID=\$\$
export CLAUDE_CODE_SESSION_ID=win-session
export FM_TEST_WIN_PID=\$\$
export FM_HOME="$win_home" FM_STATE_OVERRIDE="$win_state"
bash "$root/bin/fm-commitment-review.sh" validate-owner "win:\$\$"
if bash "$root/bin/fm-commitment-review.sh" validate-owner 'win:999999'; then
  exit 1
fi
printf 'v1\twin-owned\t$win_request\t$win_digest\twin-session\twin:%s\n' "\$\$" > "$win_state/.commitment-intake-acceptance"
bash "$root/bin/fm-commitment-review.sh" intake win-owned $win_request $win_digest
grep -Fq '<!-- fm-commitment-intake:v2 id=win-owned ' "$win_home/data/commitments.md" || exit 1
bash "$root/bin/fm-commitment-review.sh" validate-intake win-owned $win_request $win_digest
printf 'snapshot_hash=stale\nactive=1\nnative_failure=0\nnotified=win-owned:00000000000000000000000000000000:0\n' > "$win_state/.commitment-review"
bash "$root/bin/fm-commitment-review.sh" cancel win-owned win-session "win:\$\$" $win_request
grep -Fq '<!-- fm-commitment-cancel:v1 id=win-owned ' "$win_home/data/commitments.md" || exit 1
if grep -q '^notified=win-owned:' "$win_state/.commitment-review"; then exit 1; fi
SH
chmod +x "$fixture/owner-win.sh"
PATH="$fixture/winbin:$PATH" FM_TEST_REAL_PS="$real_ps" FM_TEST_REAL_UNAME="$real_uname" \
  "$fixture/bin/claude" "$fixture/owner-win.sh" \
  || fail 'Windows Claude owner path failed'

manual_home="$fixture/override-home"
manual_config="$fixture/override-config"
mkdir -p "$manual_home/state" "$manual_home/data" "$manual_home/config" "$manual_config"
printf 'manual\n' > "$manual_config/backlog-backend"
manual_hash=$(printf '%s' "$manual_home|$manual_home/state" | sha256_text)
manual_hash=${manual_hash:0:32}
printf '<!-- fm-commitment-intake:v2 id=manual-task home=%s request=55555555-5555-5555-5555-555555555555 digest=%064d -->\n' \
  "$manual_hash" 0 > "$manual_home/data/commitments.md"
cat > "$fixture/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
: > "$FM_TEST_MANUAL_AXI_CALLED"
exit 99
SH
chmod +x "$fixture/fakebin/tasks-axi"
run_manual() {
  PATH="$fixture/fakebin:$PATH" FM_TEST_MANUAL_AXI_CALLED="$fixture/manual-axi-called" \
    FM_HOME="$manual_home" FM_STATE_OVERRIDE="$manual_home/state" FM_CONFIG_OVERRIDE="$manual_config" \
    bash "$root/bin/fm-commitment-review.sh" "$@"
}
rm -f "$fixture/manual-axi-called"
manual_scan_rc=0
run_manual scan > "$fixture/manual-scan" 2>&1 || manual_scan_rc=$?
[ "$manual_scan_rc" -eq 0 ] && [ ! -s "$fixture/manual-scan" ] \
  || fail 'FM_CONFIG_OVERRIDE manual backend did not suppress scan'
run_manual ready > "$fixture/manual-ready" 2>&1 || fail 'FM_CONFIG_OVERRIDE manual ready failed'
[ ! -s "$fixture/manual-ready" ] || fail 'FM_CONFIG_OVERRIDE manual backend did not suppress ready'
manual_needed_rc=0
run_manual needed || manual_needed_rc=$?
[ "$manual_needed_rc" -eq 1 ] || fail 'FM_CONFIG_OVERRIDE manual backend did not suppress needed'
manual_show_rc=0
run_manual show-target manual-task > "$fixture/manual-show" 2>&1 || manual_show_rc=$?
[ "$manual_show_rc" -eq 3 ] || fail 'FM_CONFIG_OVERRIDE manual backend did not suppress show-target'
[ ! -e "$fixture/manual-axi-called" ] || fail 'FM_CONFIG_OVERRIDE manual backend still invoked tasks-axi'
printf '2\n' > "$manual_home/state/.commitment-review-failure"
rm -f "$fixture/manual-axi-called"
run_manual audit > "$fixture/manual-audit" 2>&1 || fail 'FM_CONFIG_OVERRIDE manual backend did not suppress audit'
[ ! -s "$fixture/manual-audit" ] || fail 'FM_CONFIG_OVERRIDE manual backend audit was not silent'
[ ! -e "$fixture/manual-axi-called" ] || fail 'FM_CONFIG_OVERRIDE manual backend audit still invoked tasks-axi'
# --- accept-intake: the owning session enrolls a native task end to end ------
# The supported enrollment command must prove lock ownership, hash the exact
# target row, record the acceptance tuple owner-only, and reuse intake's
# refusal semantics.
enroll_home="$fixture/enroll-home"
enroll_state="$enroll_home/state"
manual_config="$fixture/enroll-manual-config"
mkdir -p "$enroll_home/data" "$enroll_state" "$enroll_home/config" "$manual_config"
enroll_backlog="$enroll_home/data/backlog.md"
for id in enroll-task enroll-manual enroll-race enroll-flaky; do
  TASKS_AXI_BACKEND=markdown tasks-axi add "$id" "Native $id" --priority 2 \
    --body $'Owner: Numa\nFinish line: Enroll with evidence\nNext action: Continue authorized work' \
    --file "$enroll_backlog" >/dev/null || fail "enroll native add $id"
done
printf '# Commitment bindings\n\n' > "$enroll_home/data/commitments.md"
printf 'manual\n' > "$manual_config/backlog-backend"
enroll_request=22222222-2222-4222-8222-222222222222
enroll_hash=$(printf '%s' "$enroll_home|$enroll_state" | sha256_text)
enroll_hash=${enroll_hash:0:32}
race_dir="$fixture/enroll-race-bin"
mkdir -p "$race_dir"
cat > "$race_dir/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = show ] && [ "${2:-}" = enroll-race ]; then
  if [ -e "$FM_TEST_RACE_GONE" ]; then
    printf 'code: NOT_FOUND\n' >&2
    exit 1
  fi
  case " $* " in
    *" --full "*) ;;
    *) : > "$FM_TEST_RACE_GONE" ;;
  esac
fi
exec "$FM_TEST_REAL_AXI" "$@"
SH
chmod +x "$race_dir/tasks-axi"
flaky_dir="$fixture/enroll-flaky-bin"
mkdir -p "$flaky_dir"
cat > "$flaky_dir/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = show ] && [ "${2:-}" = enroll-flaky ] \
    && grep -q 'fm-commitment-intake:v2 id=enroll-flaky ' "$FM_TEST_FLAKY_LEDGER"; then
  printf 'backend temporarily unavailable\n' >&2
  exit 1
fi
exec "$FM_TEST_REAL_AXI" "$@"
SH
chmod +x "$flaky_dir/tasks-axi"
cat > "$fixture/owner-enroll.sh" <<SH
#!/usr/bin/env bash
set -eu
printf '%s\n' "\$\$" > "$enroll_state/.lock"
printf 'sha256:fixture\n%s\ngeneration=%s phase=active\n' "\$\$" "\$\$" > "$enroll_state/.pi-watch-extension-loaded"
export FM_HOME="$enroll_home" FM_STATE_OVERRIDE="$enroll_state" TASKS_AXI_BACKEND=markdown
unset FM_TASK_ID
worker_rc=0
FM_TASK_ID=worker bash "$root/bin/fm-commitment-review.sh" accept-intake enroll-task $enroll_request >/dev/null 2>&1 || worker_rc=\$?
[ "\$worker_rc" -eq 3 ] || exit 1
[ ! -e "$enroll_state/.commitment-intake-acceptance" ] || exit 1
touch "$enroll_home/.fm-secondmate-home"
mate_rc=0
bash "$root/bin/fm-commitment-review.sh" accept-intake enroll-task $enroll_request >/dev/null 2>&1 || mate_rc=\$?
[ "\$mate_rc" -eq 3 ] || exit 1
[ ! -e "$enroll_state/.commitment-intake-acceptance" ] || exit 1
rm -f "$enroll_home/.fm-secondmate-home"
ln -s "$enroll_home/absent-secondmate-target" "$enroll_home/.fm-secondmate-home"
link_rc=0
bash "$root/bin/fm-commitment-review.sh" accept-intake enroll-task $enroll_request >/dev/null 2>&1 || link_rc=\$?
[ "\$link_rc" -eq 3 ] || exit 1
[ ! -e "$enroll_state/.commitment-intake-acceptance" ] || exit 1
rm -f "$enroll_home/.fm-secondmate-home"
bash "$root/bin/fm-commitment-review.sh" accept-intake enroll-task $enroll_request
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; }
digest=\$(bash "$root/bin/fm-commitment-review.sh" show-target enroll-task | sha | cut -d' ' -f1)
bash "$root/bin/fm-commitment-review.sh" validate-intake enroll-task $enroll_request "\$digest"
flaky_request=55555555-5555-4555-8555-555555555555
flaky_rc=0
PATH="$flaky_dir:\$PATH" FM_TEST_FLAKY_LEDGER="$enroll_home/data/commitments.md" FM_TEST_REAL_AXI="$real_axi" \\
  bash "$root/bin/fm-commitment-review.sh" accept-intake enroll-flaky "\$flaky_request" >/dev/null 2>&1 || flaky_rc=\$?
[ "\$flaky_rc" -eq 2 ] || exit 1
[ -e "$enroll_state/.commitment-intake-acceptance" ] || exit 1
! grep -F 'fm-commitment-cancel:v1 id=enroll-flaky ' "$enroll_home/data/commitments.md" || exit 1
bash "$root/bin/fm-commitment-review.sh" accept-intake enroll-flaky "\$flaky_request"
[ ! -e "$enroll_state/.commitment-intake-acceptance" ] || exit 1
[ "\$(grep -Fc 'fm-commitment-intake:v2 id=enroll-flaky ' "$enroll_home/data/commitments.md")" -eq 1 ] || exit 1
gone_request=44444444-4444-4444-4444-444444444444
gone_digest=\$(printf '%064d' 0)
printf '<!-- fm-commitment-intake:v2 id=enroll-gone home=%s request=%s digest=%s -->\n' "$enroll_hash" "\$gone_request" "\$gone_digest" >> "$enroll_home/data/commitments.md"
gone_rc=0
bash "$root/bin/fm-commitment-review.sh" validate-intake enroll-gone "\$gone_request" "\$gone_digest" || gone_rc=\$?
[ "\$gone_rc" -eq 3 ] || exit 1
race_request=33333333-3333-4333-8333-333333333333
race_rc=0
PATH="$race_dir:\$PATH" FM_TEST_RACE_GONE="$fixture/race-gone" FM_TEST_REAL_AXI="$real_axi" \\
  bash "$root/bin/fm-commitment-review.sh" accept-intake enroll-race "\$race_request" >/dev/null 2>&1 || race_rc=\$?
[ "\$race_rc" -eq 3 ] || exit 1
[ ! -e "$enroll_state/.commitment-intake-acceptance" ] || exit 1
if FM_CONFIG_OVERRIDE="$manual_config" bash "$root/bin/fm-commitment-review.sh" accept-intake enroll-manual; then
  exit 1
fi
SH
chmod +x "$fixture/owner-enroll.sh"
ln -sf "$(command -v bash)" "$fixture/bin/pi"
env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID -u FM_TASK_ID "$fixture/bin/pi" "$fixture/owner-enroll.sh" \
  || fail 'owner enrollment path failed'
grep -F 'id=enroll-task' "$enroll_home/data/commitments.md" >/dev/null || fail 'accept-intake did not record the enrollment'
! grep -F 'id=enroll-manual' "$enroll_home/data/commitments.md" >/dev/null || fail 'manual-backend accept-intake still enrolled'
[ ! -e "$enroll_state/.commitment-intake-acceptance" ] || fail 'successful intake left the acceptance tuple'
refuse_rc=0
FM_HOME="$enroll_home" FM_STATE_OVERRIDE="$enroll_state" TASKS_AXI_BACKEND=markdown \
  bash "$root/bin/fm-commitment-review.sh" accept-intake enroll-manual > "$fixture/refuse.out" 2>&1 || refuse_rc=$?
[ "$refuse_rc" -eq 3 ] || fail "accept-intake did not refuse a non-owner (status $refuse_rc)"
[ ! -e "$enroll_state/.commitment-intake-acceptance" ] || fail 'a refused enrollment wrote the acceptance tuple'
printf 'ok - native settlement, uncertain reads, ordered readiness, harness ownership, and owner enrollment\n'
