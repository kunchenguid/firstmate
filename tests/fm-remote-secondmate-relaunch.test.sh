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
# shellcheck source=tests/remote-herdr-fixture.sh
. "$(dirname "${BASH_SOURCE[0]}")/remote-herdr-fixture.sh"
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

run_relaunch() {  # <args...>
  env FM_HOME="$HOME_DIR" FM_SSH_BIN="$FAKEBIN/fake-ssh" \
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

# --- agy remote secondmate launch, effort validation, relaunch, spawn, retire -

reset_meta
OUT=$(run_relaunch ios agy gemini-4-neon-medium low); RC=$?
expect_code 0 "$RC" "a confirmed remote relaunch onto agy should succeed"$'\n'"$OUT"
assert_grep 'harness=agy' "$HOME_DIR/state/ios.meta" \
  "the parent record did not pick up the confirmed agy harness"
assert_grep 'model=gemini-4-neon-medium' "$HOME_DIR/state/ios.meta" \
  "the parent record did not pick up the confirmed agy model"
assert_grep 'effort=low' "$HOME_DIR/state/ios.meta" \
  "the parent record did not pick up the confirmed agy effort"
pass "a remote relaunch onto agy republishes the parent's harness, model, and effort"

if command -v jq >/dev/null 2>&1 && command -v node >/dev/null 2>&1; then
  AGY_TMP="$TMP/agy-remote"
  AGY_FAKEBIN="$AGY_TMP/fakebin"
  AGY_ACCOUNT_HOME="$AGY_TMP/account-home"
  AGY_ID=sm-agy
  AGY_HOME_DIR="$AGY_TMP/home-$AGY_ID"
  mkdir -p "$AGY_FAKEBIN" "$AGY_ACCOUNT_HOME" "$AGY_HOME_DIR/bin" "$AGY_HOME_DIR/data"
  install_remote_herdr_fixture "$AGY_FAKEBIN-root" "$AGY_TMP/herdr.state" "$AGY_TMP/herdr.log" \
    "$AGY_TMP/herdr-send-fail" "$AGY_TMP/herdr.sock"
  mv "$AGY_FAKEBIN-root/bin/herdr" "$AGY_FAKEBIN/herdr"
  rmdir "$AGY_FAKEBIN-root/bin" "$AGY_FAKEBIN-root"
  ln -sf "$(command -v git)" "$AGY_FAKEBIN/git"
  ln -sf "$(command -v jq)" "$AGY_FAKEBIN/jq"
  ln -sf "$(command -v node)" "$AGY_FAKEBIN/node"
  cat > "$AGY_FAKEBIN/agy" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = models ]; then
  printf 'Fetching available models...\n'
  printf 'gemini-4-neon-medium\tGemini 4 Neon (Medium)\n'
fi
exit 0
SH
  chmod +x "$AGY_FAKEBIN/agy"
  AGY_SSH_LOG="$AGY_TMP/ssh-hops.log"
  cat > "$AGY_FAKEBIN/fake-ssh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$AGY_SSH_LOG"
exit 255
SH
  chmod +x "$AGY_FAKEBIN/fake-ssh"

  printf '# Firstmate\n' > "$AGY_HOME_DIR/AGENTS.md"
  printf '%s\n' "$AGY_ID" > "$AGY_HOME_DIR/.fm-secondmate-home"
  printf '# Charter\n\nStand by until steering arrives.\n' > "$AGY_HOME_DIR/data/charter.md"
  git -C "$AGY_HOME_DIR" init -q

  agy_ctl() {
    PATH="$AGY_FAKEBIN:/usr/bin:/bin:/usr/sbin:/sbin" TMUX='' FM_GATE_REFUSE_BYPASS=1 FM_SPAWN_NO_GUARD=1 \
      HOME="$AGY_ACCOUNT_HOME" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$AGY_HOME_DIR" \
      "$ROOT/bin/fm-remote-secondmate-control.sh" "$@"
  }

  # Ultra effort is rejected before launch touches any endpoint.
  if agy_ctl launch "$AGY_ID" agy gemini-4-neon-medium ultra herdr > "$AGY_TMP/ultra-launch.out" 2>&1; then
    fail "remote agy launch should reject ultra effort"
  fi
  assert_grep 'ultra effort requires pi or pi-signed' "$AGY_TMP/ultra-launch.out" \
    "remote agy launch did not report the native-effort refusal"

  # Rex has no agy composer identity, so host-local launch refuses agy on rex.
  if agy_ctl launch "$AGY_ID" agy gemini-4-neon-medium low rex > "$AGY_TMP/rex-launch.out" 2>&1; then
    fail "remote agy launch on rex should be refused"
  fi
  assert_grep 'a remote agy secondmate requires the herdr backend, not rex' "$AGY_TMP/rex-launch.out" \
    "remote agy launch on rex did not report the herdr requirement"
  [ ! -e "$AGY_HOME_DIR/state/parent-route/$AGY_ID.meta" ] \
    || fail "a refused agy launch on rex must not record an endpoint"
  pass "host-local remote launch refuses agy on the rex backend"

  # Host-local launch accepts agy, pre-registers workspace trust, and records fm-remote metadata.
  agy_ctl launch "$AGY_ID" agy gemini-4-neon-medium low herdr > "$AGY_TMP/launch.out" 2> "$AGY_TMP/launch.err"
  expect_code 0 "$?" "host-local remote secondmate launch on agy failed"$'\n'"$(cat "$AGY_TMP/launch.err")"
  assert_grep 'harness=agy' "$AGY_TMP/launch.out" "the printed route lost the agy harness"
  assert_grep 'target=fm-remote:' "$AGY_TMP/launch.out" "the agy endpoint target is outside fm-remote"
  AGY_META="$AGY_HOME_DIR/state/parent-route/$AGY_ID.meta"
  assert_grep 'harness=agy' "$AGY_META" "endpoint metadata did not record the agy harness"
  assert_grep 'model=gemini-4-neon-medium' "$AGY_META" "endpoint metadata lost the pinned agy model"
  assert_grep 'effort=low' "$AGY_META" "endpoint metadata lost the pinned agy effort"
  assert_grep 'herdr_session=fm-remote' "$AGY_META" "endpoint metadata did not record the fm-remote session"
  AGY_HOME_REAL=$(cd "$AGY_HOME_DIR" && pwd -P)
  jq -e --arg p "$AGY_HOME_REAL" '(.trustedWorkspaces // []) | index($p) != null' \
    "$AGY_ACCOUNT_HOME/.gemini/antigravity-cli/settings.json" >/dev/null \
    || fail "remote agy launch did not pre-register the secondmate home in agy's trust store"
  [ "$(agy_ctl state "$AGY_ID")" = alive ] || fail "the agy endpoint did not read alive from its host-local route"
  pass "host-local remote launch accepts agy, pre-registers workspace trust, and records the fm-remote endpoint"

  # Host-local relaunch validates effort and passes the harness gate into fm-control.
  if agy_ctl relaunch "$AGY_ID" agy gemini-4-neon-medium ultra > "$AGY_TMP/ultra-relaunch.out" 2>&1; then
    fail "remote agy relaunch should reject ultra effort"
  fi
  assert_grep 'ultra effort requires pi or pi-signed' "$AGY_TMP/ultra-relaunch.out" \
    "remote agy relaunch did not report the native-effort refusal"
  cp "$AGY_META" "$AGY_TMP/meta-before-relaunch"
  mkdir -p "$AGY_TMP/not-a-checkout"
  sed "s|^worktree=.*|worktree=$AGY_TMP/not-a-checkout|" "$AGY_TMP/meta-before-relaunch" > "$AGY_META"
  if agy_ctl relaunch "$AGY_ID" agy - - > "$AGY_TMP/relaunch.out" 2>&1; then
    fail "relaunch with an unaccountable checkout should refuse in the control plane"
  fi
  assert_grep 'refusing to relaunch without a checkout whose unlanded work can be accounted for' \
    "$AGY_TMP/relaunch.out" "an agy relaunch did not reach the control plane's own pre-stop checkpoint"
  cp "$AGY_TMP/meta-before-relaunch" "$AGY_META"
  fm_write_meta "$AGY_META" \
    "window=01a161f8-ca97-7d13-9f71-de705f5dc343:01a161fb-16e2-7124-835e-e6c8a35bbf9e" \
    "endpoint_task_id=$AGY_ID" "worktree=$AGY_HOME_DIR" "project=$AGY_HOME_DIR" "harness=claude" \
    "backend=rex" "rex_server=unix:///tmp/rex.sock" \
    "rex_session_id=session:01a161f8-ca97-7d13-9f71-de705f5dc343" \
    "rex_window_id=window:01a161fb-16ed-782d-a616-6a21af27ebe8" \
    "rex_block_id=block:01a161fb-16e2-7124-835e-e6c8a35bbf9e"
  if agy_ctl relaunch "$AGY_ID" agy - - > "$AGY_TMP/rex-relaunch.out" 2>&1; then
    fail "remote agy relaunch onto a rex endpoint should be refused"
  fi
  assert_grep 'a remote agy secondmate requires the herdr backend, not rex' "$AGY_TMP/rex-relaunch.out" \
    "remote agy relaunch onto a rex endpoint did not report the herdr requirement"$'\n'"$(cat "$AGY_TMP/rex-relaunch.out")"
  cp "$AGY_TMP/meta-before-relaunch" "$AGY_META"
  pass "host-local remote relaunch validates agy effort, refuses agy on rex, and passes the harness gate into fm-control"

  # Parent-side remote spawn accepts agy and proceeds to the remote transport hop.
  AGY_PARENT="$AGY_TMP/parent"
  mkdir -p "$AGY_PARENT/data" "$AGY_PARENT/state" "$AGY_PARENT/config" "$AGY_PARENT/projects"
  cat > "$AGY_PARENT/data/secondmates.md" <<EOF
- $AGY_ID - Remote agy mate (host: remote-host; root: $ROOT; home: $AGY_HOME_DIR; scope: remote agy verification; projects: none; added 2026-11-30)
EOF
  if PATH="$AGY_FAKEBIN:/usr/bin:/bin:/usr/sbin:/sbin" TMUX='' FM_GATE_REFUSE_BYPASS=1 FM_SPAWN_NO_GUARD=1 \
    FM_HOME="$AGY_PARENT" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$AGY_PARENT/state" FM_DATA_OVERRIDE="$AGY_PARENT/data" \
    FM_PROJECTS_OVERRIDE="$AGY_PARENT/projects" FM_CONFIG_OVERRIDE="$AGY_PARENT/config" \
    FM_SSH_BIN="$AGY_FAKEBIN/fake-ssh" HOME="$AGY_TMP/parent-user-home" \
    "$ROOT/bin/fm-spawn.sh" "$AGY_ID" --secondmate --harness agy --model gemini-4-neon-medium --effort ultra \
    > "$AGY_TMP/spawn-ultra.out" 2> "$AGY_TMP/spawn-ultra.err"; then
    fail "parent-side remote agy spawn should reject ultra effort"
  fi
  assert_grep 'ultra effort requires pi or pi-signed' "$AGY_TMP/spawn-ultra.err" \
    "parent-side remote agy spawn did not report the native-effort refusal"
  [ ! -s "$AGY_SSH_LOG" ] || fail "parent-side remote agy spawn with ultra effort should refuse before SSH"

  if PATH="$AGY_FAKEBIN:/usr/bin:/bin:/usr/sbin:/sbin" TMUX='' FM_GATE_REFUSE_BYPASS=1 FM_SPAWN_NO_GUARD=1 \
    FM_HOME="$AGY_PARENT" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$AGY_PARENT/state" FM_DATA_OVERRIDE="$AGY_PARENT/data" \
    FM_PROJECTS_OVERRIDE="$AGY_PARENT/projects" FM_CONFIG_OVERRIDE="$AGY_PARENT/config" \
    FM_SSH_BIN="$AGY_FAKEBIN/fake-ssh" HOME="$AGY_TMP/parent-user-home" \
    "$ROOT/bin/fm-spawn.sh" "$AGY_ID" --secondmate --harness agy --model gemini-4-neon-medium --effort low --backend rex \
    > "$AGY_TMP/spawn-rex.out" 2> "$AGY_TMP/spawn-rex.err"; then
    fail "parent-side remote agy spawn on rex should be refused"
  fi
  assert_grep 'a remote agy secondmate requires the herdr backend, not rex' "$AGY_TMP/spawn-rex.err" \
    "parent-side remote agy spawn on rex did not report the herdr requirement"$'\n'"$(cat "$AGY_TMP/spawn-rex.err")"
  [ ! -s "$AGY_SSH_LOG" ] || fail "parent-side remote agy spawn on rex should refuse before SSH"

  PATH="$AGY_FAKEBIN:/usr/bin:/bin:/usr/sbin:/sbin" TMUX='' FM_GATE_REFUSE_BYPASS=1 FM_SPAWN_NO_GUARD=1 \
    FM_HOME="$AGY_PARENT" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$AGY_PARENT/state" FM_DATA_OVERRIDE="$AGY_PARENT/data" \
    FM_PROJECTS_OVERRIDE="$AGY_PARENT/projects" FM_CONFIG_OVERRIDE="$AGY_PARENT/config" \
    FM_SSH_BIN="$AGY_FAKEBIN/fake-ssh" HOME="$AGY_TMP/parent-user-home" \
    "$ROOT/bin/fm-spawn.sh" "$AGY_ID" --secondmate --harness agy --model gemini-4-neon-medium --effort low \
    > "$AGY_TMP/spawn.out" 2> "$AGY_TMP/spawn.err" \
    && fail "the parent-side agy spawn should surface the unreachable remote transport"
  assert_grep 'readiness could not be confirmed; preserved route' "$AGY_TMP/spawn.err" \
    "the agy remote spawn did not pass the harness gate to the transport hop"$'\n'"$(cat "$AGY_TMP/spawn.err")"
  [ -s "$AGY_SSH_LOG" ] || fail "the agy remote spawn never reached the remote transport hop"
  pass "parent-side remote spawn gate accepts agy on herdr, refuses it on rex, and validates its effort"

  # Host-local retirement cleans up the remote agy home cleanly.
  agy_ctl retire "$AGY_ID" > "$AGY_TMP/retire.out" 2>&1
  expect_code 0 "$?" "host-local retirement of an agy mate failed"$'\n'"$(cat "$AGY_TMP/retire.out")"
  assert_absent "$AGY_HOME_DIR" "retirement left the agy mate's home behind"
  pass "host-local retirement removes an agy mate's home cleanly"
fi

echo "ALL TESTS PASSED"
