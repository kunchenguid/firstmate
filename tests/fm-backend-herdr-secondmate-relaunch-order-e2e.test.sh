#!/usr/bin/env bash
# Isolated real-Herdr E2E coverage for a secondmate respawn that has to
# re-create its home workspace: the new 2ndmate-<id> workspace must return to
# the top of the projected worker block that home still owns, instead of being
# appended to the end of the list and leaving those workers under whichever
# parent precedes them.
# Each relaunch replays the two steps bin/fm-secondmate-liveness-lib.sh's
# fm_secondmate_liveness_relaunch takes after a confirmed-dead verdict: kill
# the recorded endpoint (which empties and so removes its workspace), then the
# guarded `fm-spawn.sh <id> --secondmate` respawn.
# The respawn passes an explicit raw launch command, because the liveness
# library's own respawn would resolve and start a real harness.
# The test drives the real spawn script, a real Treehouse pool, and the
# guarded named-session lab helper.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HERDR_LAB_HELPER=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}

fail() { printf 'not ok - %s\n' "$1" >&2; cleanup_all; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

command -v herdr >/dev/null 2>&1 || { echo "skip: herdr not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found (required for workspace.move)"; exit 0; }
command -v treehouse >/dev/null 2>&1 || { echo "skip: treehouse not found"; exit 0; }
[ -x "$HERDR_LAB_HELPER" ] || { echo "skip: Herdr lab helper not executable at $HERDR_LAB_HELPER"; exit 0; }

REAL_HERDR=$(command -v herdr)
REAL_TREEHOUSE=$(command -v treehouse)
HERDR_ORIGINAL_PATH=$PATH
TMP_ROOT=$(mktemp -d "$(cd "${TMPDIR:-/tmp}" && pwd -P)/fm-herdr-sm-relaunch.XXXXXX")
FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$FAKEBIN"
export REAL_HERDR HERDR_ORIGINAL_PATH HERDR_LAB_HELPER

# Remove the production adapter's already-validated trailing session flag and
# send the call through the lab helper, so that helper stays the sole process
# appending the real session flag. The session-independent version read cannot
# pass the helper's leading-option guard, so only that read goes straight to
# the real binary with the same explicit lab session.
cat > "$FAKEBIN/herdr" <<'SH'
#!/usr/bin/env bash
set -u
args=("$@")
n=${#args[@]}
if [ "$n" -ge 2 ] && [ "${args[$((n - 2))]}" = --session ] \
   && [ "${args[$((n - 1))]}" = "${HERDR_LAB_SESSION:?}" ]; then
  unset "args[$((n - 1))]" "args[$((n - 2))]"
fi
set -- "${args[@]}"
for arg in "$@"; do
  case "$arg" in
    --session|--session=*)
      echo "test wrapper: unexpected caller-supplied session flag" >&2
      exit 1
      ;;
  esac
done
if [ "${1:-}" = --version ]; then
  exec env PATH="$HERDR_ORIGINAL_PATH" "$REAL_HERDR" "$@" --session "$HERDR_LAB_SESSION"
fi
exec env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "$@"
SH
chmod +x "$FAKEBIN/herdr"

# shellcheck source=tests/herdr-test-safety.sh
. "$ROOT/tests/herdr-test-safety.sh"
# Every placement below is anchored on the parents this suite creates, never on
# the developer's own Herdr pane.
herdr_forget_inherited_pane

HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name fm-herdr-sm-relaunch)
export HERDR_LAB_SESSION
LAB_READY=0
TEARDOWN_FAILED=0
RECORDED_WORKTREES=""
cleanup_all() {
  local wt
  while IFS= read -r wt; do
    [ -n "$wt" ] && [ -d "$wt" ] || continue
    "$REAL_TREEHOUSE" return --force "$wt" >/dev/null 2>&1 || true
  done <<EOF
$RECORDED_WORKTREES
EOF
  if [ "$LAB_READY" -eq 1 ]; then
    if ! env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION"; then
      printf 'not ok - Herdr lab teardown or its fleet-state tripwire failed\n' >&2
      TEARDOWN_FAILED=1
    fi
    LAB_READY=0
  fi
  # Spawn leaves each state/<id>.git-hooks strip dir read-only.
  find "$TMP_ROOT" -type d -exec chmod u+rwx {} + 2>/dev/null
  rm -rf "$TMP_ROOT"
  [ "$TEARDOWN_FAILED" -eq 0 ] || exit 1
}
trap cleanup_all EXIT

"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION" || fail "could not provision the isolated Herdr lab"
LAB_READY=1
export PATH="$FAKEBIN:$PATH" HERDR_SESSION="$HERDR_LAB_SESSION"

lab() {
  env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "$@"
}

# The ordered labels of every Firstmate parent and projected child.
fleet_labels() {
  lab workspace list | jq -r '
    .result.workspaces[]
    | select(.label == "firstmate" or (.label | startswith("2ndmate-")) or (.label | startswith("└ ")))
    | .label
  '
}

focused_workspace() {
  lab workspace list | jq -r '[.result.workspaces[] | select(.focused == true) | .workspace_id] | join(",")'
}

meta_value() {  # <meta> <key>
  grep "^$2=" "$1" | tail -1 | cut -d= -f2-
}

workspace_label() {  # <workspace-id>
  lab workspace get "$1" | jq -r '.result.workspace.label'
}

make_secondmate_home() {  # <id>
  local home="$TMP_ROOT/home-2ndmate-$1"
  mkdir -p "$home/state" "$home/config" "$home/data" "$home/projects" "$home/bin"
  printf '%s\n' "$1" > "$home/.fm-secondmate-home"
  printf '# Firstmate secondmate fixture\n' > "$home/AGENTS.md"
  printf 'Secondmate %s charter.\n' "$1" > "$home/data/charter.md"
  printf '%s\n' projects/ state/ data/ config/ .no-mistakes/ > "$home/.gitignore"
  git -C "$home" init -q -b main
  touch "$home/state/.last-watcher-beat"
  printf '%s' "$home"
}

write_ship_brief() {  # <home> <id>
  mkdir -p "$1/data/$2"
  cat > "$1/data/$2/brief.md" <<EOF
# Task
## Captain's intent
Secondmate relaunch ordering fixture $2.

## Firstmate spec
Verify projected workspace grouping for $2.
EOF
}

LAUNCH="sh -c 'while :; do sleep 60; done'"

spawn_secondmate() {  # <id> <home>
  FM_GATE_REFUSE_BYPASS=1 FM_SPAWN_NO_GUARD=1 FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-spawn.sh" "$1" "$2" "$LAUNCH" --secondmate --backend herdr
}

spawn_worker() {  # <id> <home>
  FM_GATE_REFUSE_BYPASS=1 FM_SPAWN_NO_GUARD=1 FM_HOME="$2" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-spawn.sh" "$1" "$PROJECT_DIR" "$LAUNCH" --mode no-mistakes --yolo off --backend herdr \
    || return 1
  RECORDED_WORKTREES="${RECORDED_WORKTREES}$(meta_value "$2/state/$1.meta" worktree)"$'\n'
}

# The two steps the liveness relaunch takes after a confirmed-dead verdict.
relaunch_secondmate() {  # <id> <home>
  local target
  target=$(meta_value "$HOME_DIR/state/$1.meta" window)
  [ -n "$target" ] || return 1
  FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$ROOT" bash -c '
    . "$0/bin/fm-backend.sh"
    fm_backend_source herdr || exit 1
    fm_backend_kill herdr "$1"
  ' "$ROOT" "$target" || return 1
  [ "$(lab workspace list | jq --arg l "2ndmate-$1" '[.result.workspaces[] | select(.label == $l)] | length')" = 0 ] \
    || fail "killing secondmate $1's lone endpoint did not remove its workspace, so this run cannot exercise re-creation"
  spawn_secondmate "$1" "$2"
}

HOME_DIR="$TMP_ROOT/home"
PROJECT_DIR="$TMP_ROOT/project"
mkdir -p "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/data" "$PROJECT_DIR"
touch "$HOME_DIR/state/.last-watcher-beat"
# Herdr releases below 0.8.0 project only an explicit opt-in, and a
# secondmate spawn converges its home setting from this primary home.
printf 'on\n' > "$HOME_DIR/config/herdr-presentation-spaces"
git -C "$PROJECT_DIR" init -q
printf '# Herdr secondmate relaunch E2E fixture\n' > "$PROJECT_DIR/README.md"
git -C "$PROJECT_DIR" add README.md
git -C "$PROJECT_DIR" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
git clone --quiet --bare "$PROJECT_DIR" "$PROJECT_DIR.origin.git"
git -C "$PROJECT_DIR" remote add origin "file://$PROJECT_DIR.origin.git"
SM_A=$(make_secondmate_home alpha)
SM_B=$(make_secondmate_home bravo)
write_ship_brief "$SM_A" a1
write_ship_brief "$SM_A" a2
write_ship_brief "$SM_B" b1

lab workspace create --label firstmate --no-focus >/dev/null || fail "could not create the primary parent fixture"
spawn_secondmate alpha "$SM_A" > "$TMP_ROOT/alpha.out" 2>&1 || fail "secondmate alpha spawn failed: $(cat "$TMP_ROOT/alpha.out")"
spawn_worker a1 "$SM_A" > "$TMP_ROOT/a1.out" 2>&1 || fail "worker a1 spawn failed: $(cat "$TMP_ROOT/a1.out")"
spawn_secondmate bravo "$SM_B" > "$TMP_ROOT/bravo.out" 2>&1 || fail "secondmate bravo spawn failed: $(cat "$TMP_ROOT/bravo.out")"
spawn_worker b1 "$SM_B" > "$TMP_ROOT/b1.out" 2>&1 || fail "worker b1 spawn failed: $(cat "$TMP_ROOT/b1.out")"

A1_LABEL=$(workspace_label "$(meta_value "$SM_A/state/a1.meta" herdr_workspace_id)")
B1_LABEL=$(workspace_label "$(meta_value "$SM_B/state/b1.meta" herdr_workspace_id)")
case "$A1_LABEL" in $'└ a1 · p:'*) ;; *) fail "worker a1 was not projected: $A1_LABEL" ;; esac
case "$B1_LABEL" in $'└ b1 · p:'*) ;; *) fail "worker b1 was not projected: $B1_LABEL" ;; esac
GROUPED=$(printf '%s\n' firstmate 2ndmate-alpha "$A1_LABEL" 2ndmate-bravo "$B1_LABEL")
[ "$(fleet_labels)" = "$GROUPED" ] || fail "fixture was not grouped before any relaunch: $(fleet_labels)"
pass "real Herdr lab: each secondmate's projected worker starts directly beneath it"

FOCUS_BEFORE=$(focused_workspace)
OLD_ALPHA_WSID=$(meta_value "$HOME_DIR/state/alpha.meta" herdr_workspace_id)
relaunch_secondmate alpha "$SM_A" > "$TMP_ROOT/alpha-relaunch.out" 2>&1 \
  || fail "secondmate alpha relaunch failed: $(cat "$TMP_ROOT/alpha-relaunch.out")"
NEW_ALPHA_WSID=$(meta_value "$HOME_DIR/state/alpha.meta" herdr_workspace_id)
[ -n "$NEW_ALPHA_WSID" ] && [ "$NEW_ALPHA_WSID" != "$OLD_ALPHA_WSID" ] \
  || fail "secondmate alpha relaunch did not re-create its home workspace"
[ "$(workspace_label "$NEW_ALPHA_WSID")" = 2ndmate-alpha ] || fail "re-created alpha workspace has the wrong label"
[ "$(fleet_labels)" = "$GROUPED" ] \
  || fail "re-created alpha workspace did not return above its worker: $(fleet_labels)"
if grep -E 're-created (secondmate )?workspace' "$TMP_ROOT/alpha-relaunch.out" >/dev/null; then
  fail "alpha relaunch regroup warned: $(cat "$TMP_ROOT/alpha-relaunch.out")"
fi
[ "$(focused_workspace)" = "$FOCUS_BEFORE" ] || fail "alpha relaunch changed the active workspace"
pass "real Herdr lab: a re-created secondmate workspace returns above its own worker with focus unchanged"

relaunch_secondmate bravo "$SM_B" > "$TMP_ROOT/bravo-relaunch.out" 2>&1 \
  || fail "secondmate bravo relaunch failed: $(cat "$TMP_ROOT/bravo-relaunch.out")"
[ "$(fleet_labels)" = "$GROUPED" ] \
  || fail "re-created bravo workspace did not return above its worker: $(fleet_labels)"
[ "$(focused_workspace)" = "$FOCUS_BEFORE" ] || fail "bravo relaunch changed the active workspace"
pass "real Herdr lab: consecutive secondmate relaunches keep every worker under its own secondmate and keep worker labels"

spawn_worker a2 "$SM_A" > "$TMP_ROOT/a2.out" 2>&1 || fail "worker a2 spawn failed: $(cat "$TMP_ROOT/a2.out")"
A2_LABEL=$(workspace_label "$(meta_value "$SM_A/state/a2.meta" herdr_workspace_id)")
[ "$(fleet_labels)" = "$(printf '%s\n' firstmate 2ndmate-alpha "$A1_LABEL" "$A2_LABEL" 2ndmate-bravo "$B1_LABEL")" ] \
  || fail "a worker spawned after the relaunch did not join its secondmate's block: $(fleet_labels)"
pass "real Herdr lab: a worker spawned after the relaunch appends to its secondmate's restored block"

cleanup_all
trap - EXIT
