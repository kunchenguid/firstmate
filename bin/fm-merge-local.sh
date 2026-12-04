#!/usr/bin/env bash
# Perform the approved local merge for a local-only ship task: fast-forward the
# project's default branch to local_done_head= in state/<task-id>.meta,
# recorded when the done report was accepted by bin/fm-dod-lib.sh, whose
# fm_dod_pin_local_done_head owns when a later report may move it. Missing or
# malformed heads refuse. Legacy tasks with no head must report readiness again
# before approval.
# The recorded ship branch must still point at that exact commit, and only that
# exact commit lands. With config/local-rebase-landing set, once the default
# branch has moved past the point the recorded head can
# fast-forward, the approval is held by content instead of by commit name: the
# recorded head's change is three-way merged onto the current default branch
# with git merge-tree (Git 2.38 or newer), and the ship branch's current tip
# lands when it is a linear (merge-free) fast-forward of the default branch
# whose tree equals that merge result. A conflicting merge, a missing recorded
# commit, a branch tree that differs, or merge commits above the default branch
# refuse; a resolved conflict is new content that needs a new readiness record.
# A merge result equal to the default branch's own tree means the change is
# already there, so it refuses rather than landing the same content twice.
#
# This is firstmate's merge gate-action (the captain's merge authority applied
# locally instead of via a GitHub PR). It is the one sanctioned exception to hard
# rule #1 "never run state-changing git in projects/", and it is narrow: it only
# runs for mode=local-only tasks, only after the captain approves (or yolo=on
# auto-approves), and only as a clean fast-forward. A diverged branch needs a
# rebase onto the default branch before landing. With config/local-rebase-landing,
# a fresh ready report may then re-record the head when it is the same change on
# a newer default branch (bin/fm-dod-lib.sh), and without a fresh report the
# content check above lands a rebase whose tree matches. Revised work needs a new task/approval
# record. See AGENTS.md prime directives,
# project management, and task lifecycle.
# The task's existing per-task control lock serializes the captain-hold check
# through that fast-forward. A still-held or unreadable row refuses before the
# merge, so a captain approval must be recorded as an `answer --release` before
# this entrypoint is invoked. The lock ends when the fast-forward returns;
# docs/captain-hold-lifecycle.md owns the accepted merge-to-cleanup residual.
# A per-checkout lock in the project's Git directory serializes different
# tasks across the checks, checkout update, ref transaction, and rollback.
# tests/fm-merge-local.test.sh covers pinned-head landing, content-equal
# landing after the default branch moved, and race refusals.
# Usage: fm-merge-local.sh <task-id>
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
if [ "$#" -ne 1 ] || ! fm_pr_task_id_valid "$1"; then
  echo "error: invalid local merge request" >&2
  exit 2
fi
ID=$1
fm_backlog_directory_present "$STATE" "state directory" || {
  echo "error: local merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}
META="$STATE/$ID.meta"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
"$FM_ROOT/bin/fm-guard.sh" || true
# Role partition: landing local-only work is MAIN-owned; the Pi supervision
# branch reports readiness and never lands (contract: bin/fm-lease-lib.sh;
# no-op in homes without a branch actor). This action is deliberately NOT
# relocated under the away-posture record: unlike the PR merge it has no
# record-side grant gate of its own, so a parked main keeps it held for the
# captain's return. This precedes reading the task record, because the wrong
# actor is refused for its role whatever it says.
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
fm_lease_forbid_branch "local-only landing (fm-merge-local)"

[ -f "$META" ] || { echo "error: no meta for task $ID at $META" >&2; exit 1; }
if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
  echo "error: local merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
fi
MERGE_EXPECTED_SPAWN_GEN=$FM_BACKLOG_META_SPAWN_GEN
MERGE_EXPECTED_HEAD=$(fm_dod_local_done_head "$META") || {
  echo "error: missing or malformed local done head for task $ID; report readiness before approval" >&2
  exit 1
}

MERGE_CONTROL_LOCK=
MERGE_META_LOCK=
MERGE_PROJECT_LOCK=
merge_control_cleanup() {
  [ -z "$MERGE_PROJECT_LOCK" ] || fm_lock_release "$MERGE_PROJECT_LOCK" || true
  [ -z "$MERGE_META_LOCK" ] || fm_lock_release "$MERGE_META_LOCK" || true
  [ -z "$MERGE_CONTROL_LOCK" ] || fm_lock_release "$MERGE_CONTROL_LOCK" || true
}
trap merge_control_cleanup EXIT
MERGE_CONTROL_LOCK="$STATE/.control-$ID.lock"
fm_lock_acquire_wait "$MERGE_CONTROL_LOCK"
MERGE_META_LOCK=$(fm_meta_lock_path "$META")
fm_lock_acquire_wait "$MERGE_META_LOCK"
if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
  echo "error: task $ID changed while waiting to merge; refusing: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
fi
if [ "$FM_BACKLOG_META_SPAWN_GEN" != "$MERGE_EXPECTED_SPAWN_GEN" ]; then
  echo "error: task $ID changed incarnation while waiting to merge; refusing" >&2
  exit 1
fi
MERGE_HEAD=$(fm_dod_local_done_head "$META") || {
  echo "error: missing or malformed local done head for task $ID" >&2
  exit 1
}
[ "$MERGE_HEAD" = "$MERGE_EXPECTED_HEAD" ] || {
  echo "error: task $ID local done head changed while waiting to merge; refusing" >&2
  exit 1
}

PROJ=$(grep '^project=' "$META" | cut -d= -f2-)
MODE=$(grep '^mode=' "$META" | cut -d= -f2- || true)
[ "$MODE" = local-only ] || { echo "error: task $ID is mode=$MODE, not local-only; merge PR tasks with bin/fm-pr-merge.sh <id> <PR url> after approval" >&2; exit 1; }

BRANCH=$(grep '^branch=' "$META" | cut -d= -f2- || true)
[ -n "$BRANCH" ] || BRANCH="fm/$ID"
if ! git check-ref-format --branch "$BRANCH" >/dev/null 2>&1; then
  echo "error: task $ID has an invalid recorded ship branch '$BRANCH'" >&2
  exit 1
fi
# MERGE_LAND is the commit that lands: the recorded head itself, or a
# content-equal branch tip chosen by content_equal_land_candidate below.
MERGE_LAND=
branch_tip() {
  git -C "$PROJ" rev-parse --verify --quiet "refs/heads/$BRANCH^{commit}"
}
local_head_matches() {
  [ -n "$MERGE_LAND" ] && [ "$(branch_tip)" = "$MERGE_LAND" ]
}
project_git_dir=$(git -C "$PROJ" rev-parse --absolute-git-dir) || {
  echo "error: cannot determine the project checkout's Git directory" >&2
  exit 1
}
MERGE_PROJECT_LOCK="$project_git_dir/fm-local-landing.lock"
fm_lock_acquire_wait "$MERGE_PROJECT_LOCK"
# Opt-in (config/local-rebase-landing, docs/configuration.md): without it the
# recorded head lands by commit name only, exactly as before.
REBASE_LANDING=0
[ ! -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/local-rebase-landing" ] || REBASE_LANDING=1
if [ "$REBASE_LANDING" = 1 ]; then
  git -C "$PROJ" cat-file -e "$MERGE_HEAD^{commit}" 2>/dev/null || {
    echo "error: the recorded local done head $MERGE_HEAD is not a commit in $PROJ; refusing" >&2
    exit 1
  }
else
  MERGE_LAND=$MERGE_HEAD
  local_head_matches || { echo "error: branch $BRANCH differs from the recorded local done head; refusing" >&2; exit 1; }
fi

DEFAULT=$(fm_dod_project_default_branch "$PROJ") || { echo "error: cannot determine default branch for $PROJ; expected origin/HEAD, main, or master" >&2; exit 1; }

# The project's main checkout must be on its default branch and clean, so the
# fast-forward lands predictably (firstmate never writes here otherwise).
cur=$(git -C "$PROJ" symbolic-ref --short HEAD 2>/dev/null || echo "")
[ "$cur" = "$DEFAULT" ] || { echo "error: $PROJ is on '$cur', expected default branch '$DEFAULT'; cannot merge safely" >&2; exit 1; }
if [ -n "$(git -C "$PROJ" status --porcelain 2>/dev/null | head -1)" ]; then
  echo "error: $PROJ has a dirty working tree; refusing to merge into it" >&2
  exit 1
fi

refuse_diverged() {
  echo "REFUSED: $BRANCH is not a fast-forward of $DEFAULT (it has diverged)." >&2
  echo "Have the crewmate rebase $BRANCH onto $DEFAULT and report ready again, then retry." >&2
  exit 1
}

# The default branch moved past the recorded head, so the head cannot land as
# recorded. Accept the branch tip only when it carries exactly the recorded
# change applied to the current default branch (see the header).
content_equal_land_candidate() {
  local merged merge_status default_tree tip
  merged=$(git -C "$PROJ" merge-tree --write-tree "$before" "$MERGE_HEAD" 2>/dev/null) || {
    merge_status=$?
    if [ "$merge_status" -eq 1 ]; then
      echo "REFUSED: the recorded local done head conflicts with the current $DEFAULT; a resolved rebase is new content that needs a new readiness record and approval." >&2
    else
      echo "error: could not merge the recorded local done head onto $DEFAULT (git merge-tree --write-tree exit $merge_status; Git 2.38 or newer required); refusing" >&2
    fi
    exit 1
  }
  merged=$(printf '%s\n' "$merged" | head -1)
  default_tree=$(git -C "$PROJ" rev-parse --verify "$before^{tree}") || exit 1
  if [ "$merged" = "$default_tree" ]; then
    echo "REFUSED: the recorded change for task $ID is already on $DEFAULT; nothing to land." >&2
    exit 1
  fi
  tip=$(branch_tip) || {
    echo "error: branch $BRANCH is missing; refusing" >&2
    exit 1
  }
  git -C "$PROJ" merge-base --is-ancestor "$before" "$tip" || refuse_diverged
  if [ -n "$(git -C "$PROJ" rev-list --min-parents=2 "$before..$tip")" ]; then
    echo "REFUSED: $BRANCH has merge commits above $DEFAULT; only a linear rebase of the recorded change can land in its place." >&2
    exit 1
  fi
  if [ "$(git -C "$PROJ" rev-parse --verify "$tip^{tree}")" != "$merged" ]; then
    echo "error: branch $BRANCH content differs from the recorded local done head applied to $DEFAULT; refusing" >&2
    exit 1
  fi
  MERGE_LAND=$tip
}

# Clean fast-forward only: DEFAULT must be an ancestor of the landed commit.
before=$(git -C "$PROJ" rev-parse "$DEFAULT")
if [ "$REBASE_LANDING" = 1 ]; then
  ancestor_status=0
  git -C "$PROJ" merge-base --is-ancestor "$before" "$MERGE_HEAD" || ancestor_status=$?
  case "$ancestor_status" in
    0)
      MERGE_LAND=$MERGE_HEAD
      local_head_matches || { echo "error: branch $BRANCH differs from the recorded local done head; refusing" >&2; exit 1; }
      ;;
    1) content_equal_land_candidate ;;
    *)
      echo "error: could not compare $DEFAULT with the recorded local done head; refusing" >&2
      exit 1
      ;;
  esac
elif ! git -C "$PROJ" merge-base --is-ancestor "$before" "$MERGE_HEAD"; then
  echo "REFUSED: $BRANCH is not a fast-forward of $DEFAULT (it has diverged)." >&2
  echo "Have the crewmate rebase $BRANCH onto $DEFAULT, then retry." >&2
  exit 1
fi

hold_status=0
FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
  "$SCRIPT_DIR/fm-captain-hold.sh" open "$ID" --distinguish-absent || hold_status=$?
case "$hold_status" in
  0)
    echo "error: task $ID is still held for the captain; release it before merging" >&2
    exit 1
    ;;
  1|3) ;;
  *)
    echo "error: could not determine whether task $ID is still held for the captain; refusing to merge" >&2
    exit 1
    ;;
esac
# Recheck after the approval read. Git's ref transaction below verifies and
# locks the worker head together with the default-branch update.
if [ "$(fm_dod_local_done_head "$META")" != "$MERGE_HEAD" ] || ! local_head_matches; then
  echo "error: local done head or branch changed during approval check; refusing" >&2
  exit 1
fi
merge_status=0
# Stage the fast-forward with Git's two-tree checkout, which preserves local
# changes made since the clean-tree check and refuses obstructing files.
git -C "$PROJ" read-tree -m -u "$before" "$MERGE_LAND" || exit $?
git -C "$PROJ" update-ref -m "merge $BRANCH: Fast-forward" --stdin >/dev/null <<EOF || merge_status=$?
start
verify refs/heads/$BRANCH $MERGE_LAND
update refs/heads/$DEFAULT $MERGE_LAND $before
prepare
commit
EOF
if [ "$merge_status" -ne 0 ]; then
  # The transaction left main untouched. Undo only the staged fast-forward;
  # the two-tree checkout also protects any intervening local edits here.
  git -C "$PROJ" read-tree -m -u "$MERGE_LAND" "$before" || {
    echo "error: local merge refused and checkout restoration failed in $PROJ" >&2
    exit 1
  }
fi
fm_lock_release "$MERGE_META_LOCK" || true
MERGE_META_LOCK=
fm_lock_release "$MERGE_CONTROL_LOCK" || true
MERGE_CONTROL_LOCK=
[ "$merge_status" -eq 0 ] || exit "$merge_status"
after=$(git -C "$PROJ" rev-parse --short "$DEFAULT")
fm_lock_release "$MERGE_PROJECT_LOCK" || true
MERGE_PROJECT_LOCK=
# Opt-in fleet activity ledger (docs/fleet-ledger.md); off costs one file test.
[ ! -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/fleet-ledger" ] || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE "$SCRIPT_DIR/fm-fleet-ledger.sh" merged "$ID" local || true
[ "$MERGE_LAND" = "$MERGE_HEAD" ] \
  || echo "note: landed $BRANCH at $MERGE_LAND, whose tree equals recorded done head $MERGE_HEAD applied to $DEFAULT" >&2
echo "merged $BRANCH into local $DEFAULT ($before -> $after) in $PROJ"
