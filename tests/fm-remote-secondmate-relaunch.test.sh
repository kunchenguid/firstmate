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

printf -- '- ios - iOS delivery (host: remote-mac; root: /srv/fm; home: /srv/fm-home; scope: iOS; projects: alpha; added 2026-08-01)\n' \
  > "$HOME_DIR/data/secondmates.md"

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
argv_b64=$4
args=()
while IFS= read -r -d '' arg; do args+=("$arg"); done < <(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$argv_b64")
printf '%s\n' "${args[*]}" >> "$FM_FAKE_SSH_LOG"
if [ "${args[0]}" = fm-remote-inherit.sh ]; then
  # The parent's inheritance push lands in a real receiver home.
  [ "${FM_FAKE_INHERIT_MODE:-}" != fail ] || { echo 'error: synthetic receiver failure' >&2; exit 1; }
  # fail-later: earlier items land, then the receiver fails on this one.
  if [ "${FM_FAKE_INHERIT_MODE:-}" = fail-later ]; then
    case " ${args[*]} " in *' config/crew-dispatch.json '*) echo 'error: synthetic receiver failure' >&2; exit 1 ;; esac
  fi
  exec env FM_HOME="$FM_FAKE_REMOTE_HOME" FM_INHERITABLE_CONFIG="crew-harness crew-dispatch.json" \
    bash "$FM_FAKE_ROOT/bin/fm-remote-inherit.sh" "${args[@]:1}"
fi
command_fields=$(perl -MMIME::Base64=decode_base64 -e '
  my $data=decode_base64($ARGV[0]);
  my @args=split(/\0/, $data);
  print join("\t", map { defined $_ ? $_ : "" } @args[0..5]);
' "$argv_b64")
IFS=$'\t' read -r cmd action id harness model effort <<EOF
$command_fields
EOF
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

REMOTE_HOME="$TMP/remote-home"
mkdir -p "$REMOTE_HOME/config" "$REMOTE_HOME/data"
SSH_LOG="$TMP/ssh.log"

run_relaunch() {  # <args...>
  : > "$SSH_LOG"
  env FM_HOME="$HOME_DIR" FM_SSH_BIN="$FAKEBIN/fake-ssh" \
    FM_INHERITABLE_CONFIG="crew-harness crew-dispatch.json" \
    FM_FAKE_SSH_LOG="$SSH_LOG" FM_FAKE_REMOTE_HOME="$REMOTE_HOME" FM_FAKE_ROOT="$ROOT" \
    FM_FAKE_INHERIT_MODE="${FM_FAKE_INHERIT_MODE:-}" \
    FM_FAKE_RELAUNCH_MODE="${FM_FAKE_RELAUNCH_MODE:-}" \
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

# --- a relaunch applies the parent's inheritance exclusions first -----------
# Adding an exclusion and relaunching must take effect: the parent pushes its
# inherited material, exclusions included, before the host stops the agent.
reset_meta
printf 'codex\n' > "$HOME_DIR/config/crew-harness"
printf '{"rules":[{"match":"work projects"}]}\n' > "$HOME_DIR/config/crew-dispatch.json"
printf '{"rules":[{"match":"work projects"}]}\n' > "$REMOTE_HOME/config/crew-dispatch.json"
mkdir -p "$HOME_DIR/config/secondmate-accounts/ios"
printf 'config/crew-dispatch.json\n' > "$HOME_DIR/config/secondmate-accounts/ios/inherit-exclude"
OUT=$(run_relaunch ios claude claude-opus-5-5 medium); RC=$?
expect_code 0 "$RC" "a relaunch with an exclusion should succeed"$'\n'"$OUT"
[ ! -e "$REMOTE_HOME/config/crew-dispatch.json" ] \
  || fail "the relaunch left the newly excluded inherited copy active"
[ -f "$REMOTE_HOME/config/.fm-inherit-crew-dispatch.json.excluded" ] \
  || fail "the relaunch did not record the exclusion in the remote home"
cmp -s "$HOME_DIR/config/crew-harness" "$REMOTE_HOME/config/crew-harness" \
  || fail "the relaunch did not converge a kept inherited item"
[ "$(grep -n '^fm-remote-inherit.sh exclude config/crew-dispatch.json' "$SSH_LOG" | cut -d: -f1)" \
  -lt "$(grep -n '^fm-remote-secondmate-control.sh relaunch' "$SSH_LOG" | cut -d: -f1)" ] \
  || fail "the exclusion was not applied before the host relaunch"$'\n'"$(cat "$SSH_LOG")"
pass "a remote relaunch applies the parent's inheritance exclusions before stopping the agent"

# --- a malformed exclusion file or a failed push refuses before any stop ----
for mode in malformed push-fail; do
  reset_meta
  cp "$HOME_DIR/state/ios.meta" "$TMP/ios-before-$mode.meta"
  if [ "$mode" = malformed ]; then
    printf 'config/not-inherited\n' > "$HOME_DIR/config/secondmate-accounts/ios/inherit-exclude"
    OUT=$(run_relaunch ios claude claude-opus-5-5 medium); RC=$?
  else
    printf 'config/crew-dispatch.json\n' > "$HOME_DIR/config/secondmate-accounts/ios/inherit-exclude"
    OUT=$(FM_FAKE_INHERIT_MODE=fail run_relaunch ios claude claude-opus-5-5 medium); RC=$?
  fi
  [ "$RC" -ne 0 ] || fail "$mode: the relaunch was not refused"$'\n'"$OUT"
  assert_contains "$OUT" "relaunch refused and the agent left running" "$mode refusal"
  [ "$mode" != malformed ] || assert_contains "$OUT" "not an inherited item" "malformed exclusion reason"
  assert_no_grep '^fm-remote-secondmate-control.sh' "$SSH_LOG" \
    "$mode: the host was asked to relaunch after a refused inheritance push"
  cmp -s "$TMP/ios-before-$mode.meta" "$HOME_DIR/state/ios.meta" \
    || fail "$mode: a refused relaunch touched the parent's record"
done
rm -f "$HOME_DIR/config/secondmate-accounts/ios/inherit-exclude"
pass "a malformed exclusion file or a failed inheritance push refuses the relaunch without stopping the agent"

# --- a push that changes the home and then fails keeps a reread owed ---------
# The receiver applies the kept crew-harness change, then fails on a later
# item. The running agent never saw the new crew-harness, and later pushes
# report it unchanged, so the parent must keep a reread owed (the record
# bin/fm-secondmate-nudge-lib.sh defines) until a relaunch succeeds.
reset_meta
NUDGE_MARKER="$HOME_DIR/state/.secondmate-nudge-pending/ios.pending"
rm -f "$NUDGE_MARKER"
printf 'claude\n' > "$HOME_DIR/config/crew-harness"
printf '{"rules":[{"match":"lab projects"}]}\n' > "$HOME_DIR/config/crew-dispatch.json"
cp "$HOME_DIR/state/ios.meta" "$TMP/ios-before-partial.meta"
OUT=$(FM_FAKE_INHERIT_MODE=fail-later run_relaunch ios claude claude-opus-5-5 medium); RC=$?
[ "$RC" -ne 0 ] || fail "a partially applied push did not refuse the relaunch"$'\n'"$OUT"
assert_contains "$OUT" "relaunch refused and the agent left running" "partial push refusal"
cmp -s "$HOME_DIR/config/crew-harness" "$REMOTE_HOME/config/crew-harness" \
  || fail "fixture: the receiver did not apply the earlier item before failing"
assert_no_grep '^fm-remote-secondmate-control.sh' "$SSH_LOG" \
  "the host was asked to relaunch after a failed inheritance push"
cmp -s "$TMP/ios-before-partial.meta" "$HOME_DIR/state/ios.meta" \
  || fail "a refused relaunch touched the parent's record"
assert_grep 'remote=1' "$NUDGE_MARKER" "the partial push left no remote reread record"
assert_grep 'owed=1' "$NUDGE_MARKER" "the partial push did not leave the reread owed"
OUT=$(run_relaunch ios claude claude-opus-5-5 medium); RC=$?
expect_code 0 "$RC" "a relaunch after the receiver recovers should succeed"$'\n'"$OUT"
[ ! -e "$NUDGE_MARKER" ] || fail "a successful relaunch left the reread owed"
pass "a partially applied relaunch push keeps a reread owed until a relaunch succeeds"

echo "ALL TESTS PASSED"
