#!/usr/bin/env bash
# Real, isolated Herdr restart regression for a lost task projection.
# No agent tokens or worktree-pool operations: relaunch reuses a fixture clone.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
command -v herdr >/dev/null 2>&1 || { echo "skip: herdr not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
# shellcheck source=tests/herdr-test-safety.sh
. "$ROOT/tests/herdr-test-safety.sh"
herdr_forget_inherited_pane
HERDR_LAB_HELPER=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}
SESSION=$("$HERDR_LAB_HELPER" name herdr-restart) || exit 1
SCRATCH=$(fm_test_tmproot fm-herdr-restart) || exit 1
LAB_ORIGINAL_PATH=$PATH
LAB_PREPARED=0
cleanup_all() {
  local status=$?
  trap - EXIT
  if [ "$LAB_PREPARED" = 1 ]; then
    PATH="$LAB_ORIGINAL_PATH" "$HERDR_LAB_HELPER" teardown "$SESSION" || status=1
  fi
  fm_test_cleanup
  exit "$status"
}
trap cleanup_all EXIT
HOME_DIR="$SCRATCH/home"
PROJ="$SCRATCH/proj"
WT="$SCRATCH/wt"
LAB_WRAPPER="$SCRATCH/lab-bin"
mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$PROJ" "$LAB_WRAPPER"
"$HERDR_LAB_HELPER" provision "$SESSION" || exit 1
LAB_PREPARED=1
cat > "$LAB_WRAPPER/herdr" <<'SH'
#!/usr/bin/env bash
set -eu
args=()
while [ "$#" -gt 0 ]; do
  if [ "$1" = --session ]; then
    [ "${2:-}" = "$LAB_SESSION" ] || exit 1
    shift 2
  else
    args+=("$1")
    shift
  fi
done
exec env PATH="$LAB_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$LAB_SESSION" "${args[@]}"
SH
chmod +x "$LAB_WRAPPER/herdr"
export LAB_SESSION="$SESSION" LAB_ORIGINAL_PATH HERDR_LAB_HELPER
export PATH="$LAB_WRAPPER:$PATH" HERDR_SESSION="$SESSION" FM_HOME="$HOME_DIR"
git -C "$PROJ" init -q
printf '# restart fixture\n' > "$PROJ/README.md"
git -C "$PROJ" add README.md
git -C "$PROJ" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
git clone -q "$PROJ" "$WT"
git -C "$WT" checkout -qb fm/restart
# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
fm_backend_source herdr || fail "could not source backend"
VERSION=$(herdr status --json --session "$SESSION" | jq -r .client.version)
printf 'Herdr %s restart lab %s\n' "$VERSION" "$SESSION"
run_relaunch() {
  env FM_HOME="$HOME_DIR" HERDR_SESSION="$SESSION" FM_SPAWN_NO_GUARD=1 \
    FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-spawn.sh" restart --relaunch --harness "sh -c true" 2>&1
}

# Restart with a missing projection: the saved records
# survive, while the live layout no longer matches them. No real harness or
# Treehouse allocation is needed: relaunch reuses the local copy above.
mkdir -p "$HOME_DIR/config" "$HOME_DIR/data/restart"
printf 'on\n' > "$HOME_DIR/config/herdr-presentation-spaces"
printf '# Task\n## Captain\x27s intent\nRecover the isolated worker.\n\n## Firstmate spec\nPreserve its task copy.\n' > "$HOME_DIR/data/restart/brief.md"
PARENT_RAW=$(fm_backend_herdr_container_ensure "$WT") || fail "could not resolve restart parent"
PARENT_ID=${PARENT_RAW%%$'\t'*}; PARENT_ID=${PARENT_ID#*:}
TOKEN=$(fm_backend_herdr_projection_journal_create "$HOME_DIR/state" restart) || fail "journal create"
JOURNAL="$HOME_DIR/state/restart.herdr-presentation"
PROJECTION_LABEL=$(fm_backend_herdr_projection_workspace_label restart "$TOKEN")
fm_backend_herdr_projection_create_task "$WT" "$PROJECTION_LABEL" fm-restart >/dev/null || fail "projection create"
OLD_WS=$FM_BACKEND_HERDR_PROJECTION_WORKSPACE_ID
OLD_TAB=$FM_BACKEND_HERDR_PROJECTION_TAB_ID
OLD_PANE=$FM_BACKEND_HERDR_PROJECTION_PANE_ID
fm_backend_herdr_projection_order_best_effort "$SESSION" "$OLD_WS" firstmate "$PARENT_ID"
fm_backend_herdr_projection_journal_bind "$JOURNAL" restart "$HOME_DIR" "$SESSION" \
  "$OLD_WS" "$OLD_TAB" "$OLD_PANE" "$PARENT_ID" firstmate "$PROJECTION_LABEL" fm-restart || fail "journal bind"
cat > "$HOME_DIR/state/restart.meta" <<EOF
window=$SESSION:$OLD_PANE
endpoint_task_id=restart
worktree=$WT
project=$PROJ
harness=codex
kind=ship
mode=local-only
yolo=off
model=default
effort=default
backend=herdr
herdr_session=$SESSION
herdr_workspace_id=$OLD_WS
herdr_tab_id=$OLD_TAB
herdr_pane_id=$OLD_PANE
EOF
# Keep a later native ID alive so creating a new home cannot reuse the missing
# projection ID. Reused projection IDs are deliberately a flat-fallback case.
herdr workspace create --cwd "$WT" --label lab-sentinel --no-focus --session "$SESSION" >/dev/null || fail "sentinel create"
# Explicitly remove only our own projection, then restart the actual server.
# Herdr versions that restore all workspaces need this controlled layout-loss
# condition to exercise the incident instead of the surviving-husk path.
herdr pane close "$OLD_PANE" --session "$SESSION" >/dev/null || fail "could not remove test projection"
PATH="$LAB_ORIGINAL_PATH" "$HERDR_LAB_HELPER" stop "$SESSION" >/dev/null || fail "lab stop"
[ "$(fm_backend_herdr_server_running_state "$SESSION")" = stopped ] \
  || fail "stopped lab session does not report .server.running=false"
[ "$(fm_backend_agent_state herdr "$SESSION:$OLD_PANE")" = missing ] \
  || fail "endpoint in the stopped lab session is not recoverable"

PATH="$LAB_ORIGINAL_PATH" "$HERDR_LAB_HELPER" provision "$SESSION" >/dev/null || fail "lab restart"
[ "$(fm_backend_herdr_pane_presence_state "$SESSION" "$OLD_PANE")" = dead ] || fail "old pane survived"
[ "$(fm_backend_herdr_workspace_presence_state "$SESSION" "$OLD_WS")" = dead ] || fail "old projection survived"

if OUT=$(run_relaunch); then
  NEW_WS=$(sed -n 's/^herdr_workspace_id=//p' "$HOME_DIR/state/restart.meta")
  NEW_PANE=$(sed -n 's/^herdr_pane_id=//p' "$HOME_DIR/state/restart.meta")
  LIST=$(herdr workspace list --session "$SESSION")
  if printf '%s' "$LIST" | jq -e --arg ws "$NEW_WS" '
    .result.workspaces[] | select(.workspace_id == $ws) | .label | startswith("└ restart · p:")
  ' >/dev/null; then
    fm_backend_herdr_projection_journal_snapshot "$JOURNAL" restart || fail "replacement journal malformed"
    [ "$FM_BACKEND_HERDR_JOURNAL_WORKSPACE_ID" = "$NEW_WS" ] || fail "journal still names old workspace"
    [ "$FM_BACKEND_HERDR_JOURNAL_PANE_ID" = "$NEW_PANE" ] || fail "journal still names old pane"
    [ "$FM_BACKEND_HERDR_JOURNAL_PARENT_WORKSPACE_ID" = "$PARENT_ID" ] || fail "journal still names old parent"
    [ "$NEW_WS" != "$OLD_WS" ] || fail "projection ID was reused"
    [ "$FM_BACKEND_HERDR_JOURNAL_PROJECTION_ID" != "$TOKEN" ] || fail "stale correlator reused"
    # A repeat reuses the live endpoint, leaving the replacement journal intact.
    JOURNAL_BEFORE=$(cat "$JOURNAL")
    for _ in $(seq 1 100); do
      [ "$(fm_backend_agent_state herdr "$SESSION:$NEW_PANE")" != dead ] || break
      sleep 0.1
    done
    REPEAT_OUT=$(run_relaunch) || fail "repeat relaunch failed: $REPEAT_OUT"
    [ "$(cat "$JOURNAL")" = "$JOURNAL_BEFORE" ] || fail "repeat relaunch changed projection"
    pass "real Herdr restart: missing projection gets a fresh sidebar row and convergent binding"
  else
    printf '%s\n' "$OUT" >&2
    printf 'not ok - real Herdr restart: missing projection relaunched flat in %s\n' "$NEW_WS" >&2
    exit 1
  fi
else
  fail "restart relaunch failed: $OUT"
fi

# Opt-out retains flat placement, and an endpoint already running flat stays
# in place if presentation is enabled later (including existing incident tabs).
herdr pane close "$NEW_PANE" --session "$SESSION" >/dev/null || fail "opt-out fixture close"
printf 'off\n' > "$HOME_DIR/config/herdr-presentation-spaces"
run_relaunch >/dev/null || fail "opt-out relaunch"
FLAT_PANE=$(sed -n 's/^herdr_pane_id=//p' "$HOME_DIR/state/restart.meta")
FLAT_WS=$(sed -n 's/^herdr_workspace_id=//p' "$HOME_DIR/state/restart.meta")
[ "$FLAT_WS" = "$PARENT_ID" ] || fail "opt-out created a projection"
[ "$(cat "$JOURNAL")" = "$JOURNAL_BEFORE" ] || fail "opt-out changed stale journal"
printf 'on\n' > "$HOME_DIR/config/herdr-presentation-spaces"
run_relaunch >/dev/null || fail "existing flat relaunch"
[ "$(sed -n 's/^herdr_pane_id=//p' "$HOME_DIR/state/restart.meta")" = "$FLAT_PANE" ] || fail "moved an existing flat endpoint"
[ "$(cat "$JOURNAL")" = "$JOURNAL_BEFORE" ] || fail "existing flat relaunch changed journal"
pass "real Herdr restart: opt-out and existing flat endpoints keep their placement"
