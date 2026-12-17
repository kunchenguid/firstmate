#!/usr/bin/env bash
# tests/fm-remote-secondmate-relaunch.test.sh - regression coverage for
# bin/fm-remote-secondmate-relaunch.sh: the parent-side tool an operator runs
# to move a remote secondmate onto a new harness, model, or effort.
#
# Reproduces the observed defect: running
# bin/fm-on.sh <id> fm-remote-secondmate-control.sh relaunch <id> <harness>
# <model> <effort> relaunches the agent on its host, but that host-local verb
# can only rewrite its own endpoint record. The parent's own state/<id>.meta
# kept naming the runtime the mate used to run. The wrapper drives the same
# host-local relaunch and then republishes this home's own record from the
# identity the host confirmed.
#
# The remote transport is faked at the SSH boundary, exactly as the other
# remote-secondmate suites fake it, rather than exercising a real host.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$ROOT/bin/fm-pr-lib.sh"

command -v perl >/dev/null 2>&1 || { echo "skip: perl not found"; exit 0; }

TMP=$(fm_test_tmproot fm-remote-secondmate-relaunch)
HOME_DIR="$TMP/home"
FAKEBIN=$(fm_fakebin "$TMP/fake")
mkdir -p "$HOME_DIR/data" "$HOME_DIR/state" "$HOME_DIR/config"

REMOTE_HOME="$TMP/remote-home"
mkdir -p "$REMOTE_HOME/config" "$REMOTE_HOME/data"
CALLS="$TMP/remote-calls.log"
printf -- '- ios - iOS delivery (host: remote-mac; root: %s; home: %s; scope: iOS; projects: alpha; added 2026-08-01)\n' \
  "$ROOT" "$REMOTE_HOME" > "$HOME_DIR/data/secondmates.md"

reset_meta() {
  fm_write_meta "$HOME_DIR/state/ios.meta" \
    "window=remote:ios" \
    "endpoint_task_id=ios" \
    "worktree=/srv/fm-home" \
    "project=/srv/fm" \
    "harness=pi" \
    "kind=secondmate" \
    "mode=secondmate" \
    "yolo=off" \
    "model=openai-codex/gpt-5.6-sol" \
    "effort=medium" \
    "home=/srv/fm-home" \
    "projects=alpha" \
    "remote_host=remote-mac" \
    "remote_root=/srv/fm" \
    "remote_backend=herdr" \
    "remote_herdr_session=fm-remote" \
    "remote_target=fm-remote:w1:p1"
}

cat > "$FAKEBIN/fake-ssh" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
host=$1
entry=$2
shift 2
[ "$host" = remote-mac ] || exit 91
[ "$entry" = fm-remote-entrypoint.sh ] || exit 92
decode() { perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$1"; }
args=()
while IFS= read -r -d '' arg; do args+=("$arg"); done < <(decode "$4")
printf '%s\n' "${args[*]:0:3}" >> "$FM_FAKE_CALLS"
# Inheritance commands run the real receiver inside the synthetic remote home,
# so the test reads exactly what a relaunch delivered there.
if [ "${args[0]}" = fm-remote-inherit.sh ]; then
  [ "${FM_FAKE_INHERIT_MODE:-}" != refuse ] || { echo 'error: receiver refused the transfer' >&2; exit 1; }
  [ "${FM_FAKE_INHERIT_MODE:-}" != unreachable ] || exit 255
  exec env FM_HOME="$(decode "$3")" bash "$(decode "$2")/bin/${args[0]}" "${args[@]:1}"
fi
cmd=${args[0]} action=${args[1]} id=${args[2]} harness=${args[3]} model=${args[4]} effort=${args[5]}
[ "$cmd" = fm-remote-secondmate-control.sh ] || exit 93
[ "$action" = relaunch ] || exit 94
case "$FM_FAKE_RELAUNCH_MODE" in
  refuse)
    printf 'error: unverified remote secondmate harness: %s\n' "$harness" >&2
    exit 1
    ;;
  confirm-other)
    harness=claude
    model=claude-opus-5-5
    effort=medium
    ;;
esac
printf 'relaunched %s harness=%s from=pi model=%s effort=%s backend=herdr endpoint=fm-remote:w1:p1 worktree=/srv/fm-home\n' \
  "$id" "$harness" "$model" "$effort"
printf 'schema=fm-remote-secondmate-control.v1\n'
printf 'backend=herdr\n'
printf 'target=fm-remote:w1:p1\n'
printf 'herdr_session=fm-remote\n'
printf 'harness=%s\n' "$harness"
printf 'model=%s\n' "$model"
printf 'effort=%s\n' "$effort"
SH
chmod +x "$FAKEBIN/fake-ssh"

run_relaunch() {  # <args...>
  env FM_HOME="$HOME_DIR" FM_SSH_BIN="$FAKEBIN/fake-ssh" FM_FAKE_CALLS="$CALLS" \
    FM_FAKE_RELAUNCH_MODE="${FM_FAKE_RELAUNCH_MODE:-}" \
    FM_FAKE_INHERIT_MODE="${FM_FAKE_INHERIT_MODE:-}" \
    "$ROOT/bin/fm-remote-secondmate-relaunch.sh" "$@" 2>&1
}

# --- a successful relaunch republishes the parent's own route record --------
reset_meta
OUT=$(run_relaunch ios claude claude-opus-5-5 medium); RC=$?
expect_code 0 "$RC" "a confirmed remote relaunch should succeed"$'\n'"$OUT"
assert_contains "$OUT" "relaunched ios harness=claude" \
  "the wrapper should still print the host's own confirmation line"
assert_grep 'harness=claude' "$HOME_DIR/state/ios.meta" \
  "the parent record did not pick up the confirmed harness"
assert_grep 'model=claude-opus-5-5' "$HOME_DIR/state/ios.meta" \
  "the parent record did not pick up the confirmed model"
assert_grep 'effort=medium' "$HOME_DIR/state/ios.meta" \
  "the parent record did not pick up the confirmed effort"
assert_no_grep 'harness=pi' "$HOME_DIR/state/ios.meta" \
  "the stale runtime should not still be recorded"
assert_no_grep 'model=openai-codex/gpt-5.6-sol' "$HOME_DIR/state/ios.meta" \
  "the stale model should not still be recorded"
assert_grep 'remote_host=remote-mac' "$HOME_DIR/state/ios.meta" \
  "unrelated route fields must survive the update"
assert_grep 'window=remote:ios' "$HOME_DIR/state/ios.meta" \
  "unrelated identity fields must survive the update"
pass "a successful remote relaunch republishes the parent's harness, model, and effort"

# --- the parent records what the host confirmed, not what it was asked ------
reset_meta
FM_FAKE_RELAUNCH_MODE=confirm-other
OUT=$(run_relaunch ios default default default); RC=$?
unset FM_FAKE_RELAUNCH_MODE
expect_code 0 "$RC" "a relaunch whose host resolves a different identity should succeed"$'\n'"$OUT"
assert_grep 'harness=claude' "$HOME_DIR/state/ios.meta" \
  "the parent record should follow the host's confirmed harness"
assert_grep 'model=claude-opus-5-5' "$HOME_DIR/state/ios.meta" \
  "the parent record should follow the host's confirmed model"
assert_no_grep 'harness=default' "$HOME_DIR/state/ios.meta" \
  "the parent record must not keep the unresolved request"
pass "a remote relaunch records the identity the host confirmed"

# --- a refused relaunch leaves the parent's record untouched -----------------
reset_meta
cp "$HOME_DIR/state/ios.meta" "$TMP/ios-before-refusal.meta"
FM_FAKE_RELAUNCH_MODE=refuse
OUT=$(run_relaunch ios notaharness - -); RC=$?
unset FM_FAKE_RELAUNCH_MODE
[ "$RC" -ne 0 ] || fail "a refused host relaunch must not be reported as successful"
assert_contains "$OUT" "unverified remote secondmate harness" \
  "the refusal reason should reach the caller"
cmp -s "$TMP/ios-before-refusal.meta" "$HOME_DIR/state/ios.meta" \
  || fail "a refused relaunch must not touch the parent's record"
pass "a refused remote relaunch leaves the parent's record untouched"

# --- a local (non-remote) secondmate is refused, not silently mishandled ----
fm_write_meta "$HOME_DIR/state/local1.meta" \
  "window=firstmate:fm-local1" "endpoint_task_id=local1" \
  "worktree=/srv/local1" "project=/srv/local1" "harness=codex" \
  "kind=secondmate" "mode=secondmate" "yolo=off" "home=/srv/local1"
OUT=$(run_relaunch local1 claude - -); RC=$?
[ "$RC" -ne 0 ] || fail "a local secondmate must not be accepted by the remote relaunch tool"
assert_contains "$OUT" "not a remotely placed secondmate" \
  "the refusal should explain the tool this task needs instead"
pass "a local secondmate is refused by the remote relaunch tool"

# --- a relaunch keeps an already-armed PR poll authenticating ---------------
# fm-pr-check.sh now refuses to arm a poll on a kind=secondmate record, but a
# record armed before that refusal can still carry the block until the
# watcher retires it. fm-pr-check.sh wrote pr= (and, when a forge head was
# readable, pr_head=) as the LAST lines of the record, and
# fm_pr_metadata_identity_parse treats any other key appearing after pr= as
# invalid, so this wrapper must not append its harness=/model=/effort= lines
# after that identity block. The fixture is seeded the way such a record was
# really written: pr= appended last to the meta, then the poll artifacts
# published through the same fm_pr_poll_prepare/fm_pr_poll_publish_prepared
# pair fm-pr-check.sh uses, since the refused entry point cannot arm it.
reset_meta
printf 'pr=https://github.com/example/repo/pull/1\n' >> "$HOME_DIR/state/ios.meta" \
  || fail "could not write the pr= identity for the relaunch-ordering test"
fm_pr_poll_prepare "$HOME_DIR/state" ios github \
  https://github.com/example/repo/pull/1 github.com example/repo 1 \
  "$ROOT/bin/fm-pr-poll.sh" \
  || fail "could not prepare the PR poll fixture for the relaunch-ordering test"
fm_pr_poll_publish_prepared \
  || fail "could not publish the PR poll fixture for the relaunch-ordering test"
fm_pr_poll_artifacts_valid "$HOME_DIR/state" ios "$ROOT/bin/fm-pr-poll.sh" \
  || fail "PR poll fixture did not authenticate before the relaunch"
OUT=$(run_relaunch ios claude claude-opus-5-5 medium); RC=$?
expect_code 0 "$RC" "a confirmed remote relaunch should succeed with an armed PR poll"$'\n'"$OUT"
fm_pr_poll_artifacts_valid "$HOME_DIR/state" ios "$ROOT/bin/fm-pr-poll.sh" \
  || fail "a remote relaunch broke PR poll authentication by writing harness/model/effort after pr="
pass "a remote relaunch keeps an already-armed PR poll authenticating"

# --- a relaunch delivers current inherited material before the host relaunch -
# The host-side relaunch skips its own inheritance leg because the parent owns
# it, so the parent must push its current material first (issue #8689).
reset_meta
cat > "$HOME_DIR/data/captain-shared.md" <<'EOF'
# Shared captain preferences
main-authoritative; read-only in secondmate homes and must not be edited there.
Ask the main firstmate through marked status or a document pointer.
- prefer the changed shared line
EOF
printf '{"profiles":{"changed":{}}}\n' > "$HOME_DIR/config/crew-dispatch.json"
# Credentials and machine-local items the push policy must keep on this machine.
printf 'SECRET_TOKEN=do-not-send\n' > "$HOME_DIR/.env"
printf 'personal\n' > "$HOME_DIR/config/claude-account"
printf 'codex\n' > "$HOME_DIR/config/secondmate-harness"
printf '2\n' > "$HOME_DIR/config/project-capacity"
: > "$CALLS"
OUT=$(run_relaunch ios claude claude-opus-5-5 medium); RC=$?
expect_code 0 "$RC" "a relaunch with current inherited material should succeed"$'\n'"$OUT"
cmp -s "$HOME_DIR/data/captain-shared.md" "$REMOTE_HOME/data/captain-shared.md" \
  || fail "the relaunch did not deliver the parent's current data/captain-shared.md"
cmp -s "$HOME_DIR/config/crew-dispatch.json" "$REMOTE_HOME/config/crew-dispatch.json" \
  || fail "the relaunch did not deliver the parent's current config/crew-dispatch.json"
last_push=$(grep -n '^fm-remote-inherit.sh put' "$CALLS" | tail -1 | cut -d: -f1)
relaunch_line=$(grep -n '^fm-remote-secondmate-control.sh relaunch' "$CALLS" | cut -d: -f1)
[ -n "$last_push" ] && [ -n "$relaunch_line" ] && [ "$last_push" -lt "$relaunch_line" ] \
  || fail "inherited material must reach the host before the host relaunch"$'\n'"$(cat "$CALLS")"
pass "a remote relaunch pushes current inherited material before the host relaunch"

for item in .env config/claude-account config/secondmate-harness config/project-capacity; do
  assert_no_regex " ${item//./[.]}\$" "$CALLS" "the relaunch push sent machine-local or credential item $item"
  [ ! -e "$REMOTE_HOME/$item" ] || fail "machine-local or credential item $item reached the remote home"
done
pass "a remote relaunch push still keeps credentials and machine-local items on this machine"

# --- a failed delivery is reported and the relaunch still runs ---------------
# A mate left with no agent is worse than one on stale material, so the push
# failure is a warning and the exit status follows the relaunch alone.
for mode in refuse:1 unreachable:255; do
  push_rc=${mode#*:}
  mode=${mode%%:*}
  reset_meta
  : > "$CALLS"
  FM_FAKE_INHERIT_MODE=$mode
  OUT=$(run_relaunch ios claude claude-opus-5-5 medium); RC=$?
  unset FM_FAKE_INHERIT_MODE
  expect_code 0 "$RC" "a successful relaunch after a failed push ($mode) should still succeed"$'\n'"$OUT"
  assert_contains "$OUT" "warning: remote secondmate ios inheritance push failed (exit $push_rc)" \
    "the failed delivery ($mode) should be reported with its exit status"
  grep -Eq '^fm-remote-secondmate-control[.]sh relaunch ' "$CALLS" \
    || fail "the host relaunch should still run after a failed inheritance push ($mode)"$'\n'"$(cat "$CALLS")"
  assert_grep 'harness=claude' "$HOME_DIR/state/ios.meta" \
    "the parent record should follow the relaunch after a failed push ($mode)"
done
pass "a failed inheritance push is reported and the relaunch still runs"

# --- a push that changed the home owes the still-running agent a reread ------
# Contract: the write-ahead reread record in bin/fm-secondmate-nudge-lib.sh.
# A refused relaunch leaves the old agent running on files the push changed.
MARKER="$HOME_DIR/state/.secondmate-nudge-pending/ios.pending"
reset_meta
printf -- '- a line the running agent has not read\n' >> "$HOME_DIR/data/captain-shared.md"
FM_FAKE_RELAUNCH_MODE=refuse
OUT=$(run_relaunch ios notaharness - -); RC=$?
unset FM_FAKE_RELAUNCH_MODE
[ "$RC" -ne 0 ] || fail "a refused host relaunch must not be reported as successful"
cmp -s "$HOME_DIR/data/captain-shared.md" "$REMOTE_HOME/data/captain-shared.md" \
  || fail "the push before the refused relaunch should have changed the remote home"
( . "$ROOT/bin/fm-secondmate-nudge-lib.sh"; fm_secondmate_remote_nudge_owed "$HOME_DIR/state" ios ) \
  || fail "a refused relaunch after a changing push must leave a reread owed"$'\n'"$OUT"
pass "a refused relaunch after a changing push leaves the reread owed"

# An unchanged retry that is refused again must not forget the owed reread.
FM_FAKE_RELAUNCH_MODE=refuse
OUT=$(run_relaunch ios notaharness - -); RC=$?
unset FM_FAKE_RELAUNCH_MODE
( . "$ROOT/bin/fm-secondmate-nudge-lib.sh"; fm_secondmate_remote_nudge_owed "$HOME_DIR/state" ios ) \
  || fail "an owed reread must survive an unchanged push and a second refused relaunch"$'\n'"$OUT"
pass "an owed reread survives an unchanged retry"

OUT=$(run_relaunch ios claude claude-opus-5-5 medium); RC=$?
expect_code 0 "$RC" "a confirmed relaunch should succeed with a reread owed"$'\n'"$OUT"
assert_absent "$MARKER" "a successful relaunch replaces the agent, so no reread stays pending"
pass "a successful relaunch clears the pending reread"

# A refused relaunch after a push that changed nothing owes no reread.
FM_FAKE_RELAUNCH_MODE=refuse
OUT=$(run_relaunch ios notaharness - -); RC=$?
unset FM_FAKE_RELAUNCH_MODE
( . "$ROOT/bin/fm-secondmate-nudge-lib.sh"; ! fm_secondmate_remote_nudge_owed "$HOME_DIR/state" ios ) \
  || fail "a refused relaunch after an unchanged push must not owe a reread"$'\n'"$OUT"
pass "a refused relaunch after an unchanged push owes no reread"

echo "ALL TESTS PASSED"
