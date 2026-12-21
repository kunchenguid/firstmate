#!/usr/bin/env bash
# Perform the approved local merge for a local-only ship task: fast-forward the
# project's landing branch to the approved head read by bin/fm-dod-lib.sh.
# Missing or malformed heads refuse. Legacy tasks with no head must report
# readiness again before approval. The ship branch must still point at that commit.
# The landing branch is the task's recorded base_branch= (bin/fm-spawn.sh writes
# it from --base-branch) when there is one, read from the task record and never
# from the clone's origin/HEAD record, so a task based on a named feature or
# release branch lands on that branch without anyone re-pointing the clone's
# default-branch record by hand; a task with no recorded base lands on the
# default branch exactly as before. The project's main checkout must be on that
# landing branch and clean; a checkout on any other branch, including the
# default branch when the task recorded a base, is refused by name rather than
# landed somewhere else.
#
# This is firstmate's merge gate-action (the captain's merge authority applied
# locally instead of via a GitHub PR). It is the one sanctioned exception to hard
# rule #1 "never run state-changing git in projects/", and it is narrow: it only
# runs for mode=local-only tasks, only after the captain approves (or yolo=on
# auto-approves), and only as a clean fast-forward. A diverged branch needs a
# rebase and new approval before landing. If the rebase rewrites the approved
# history, use a new task. See AGENTS.md prime directives,
# project management, and task lifecycle.
# The task's existing per-task control lock serializes the captain-hold check
# through that fast-forward. A still-held or unreadable row refuses before the
# merge, so a captain approval must be recorded as an `answer --release` before
# this entrypoint is invoked. The lock ends when the fast-forward returns;
# docs/captain-hold-lifecycle.md owns the accepted merge-to-cleanup residual.
# A per-checkout lock in the project's Git directory serializes different
# tasks across the checks, checkout update, ref transaction, and rollback.
#
# --approve-revision is an attended, record-only operation. Supply the full
# commit ID and a regular text file containing the approval words with that
# exact ID. The commit must strictly descend from the current approved head
# and match both the recorded ship branch and the clean worker checkout.
# An already-landed task or a contended lock refuses. The first done head
# stays immutable. A later revision needs its own approval. Use the ordinary
# invocation to land the resulting approved head, after releasing any hold.
# tests/fm-merge-local.test.sh covers pinned-head landing and race refusals.
# Usage: fm-merge-local.sh <task-id>
#        fm-merge-local.sh --approve-revision <task-id> <full-commit-id> <approval-file>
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
REVISION=
if [ "${1:-}" = --approve-revision ] && [ "$#" -eq 4 ]; then
  REVISION=$3
  APPROVAL_FILE=$4
  fm_dod_full_commit_id "$REVISION" || { echo "error: revision approval requires a full commit ID" >&2; exit 2; }
  set -- "$2"
fi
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

revision_refuse() {
  echo "error: local revision approval refused: $1" >&2
  exit 1
}

[ -f "$META" ] || { echo "error: no meta for task $ID at $META" >&2; exit 1; }
if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
  echo "error: local merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
fi
MERGE_EXPECTED_SPAWN_GEN=$FM_BACKLOG_META_SPAWN_GEN
[ -z "$REVISION" ] || [ "$(fm_dod_meta_value "$META" mode)" = local-only ] \
  || revision_refuse "task $ID is not local-only"
MERGE_EXPECTED_HEAD=$(fm_dod_local_landing_head "$META") || {
  [ -z "$REVISION" ] || revision_refuse "missing original done head or malformed approval record for $ID"
  echo "error: missing or malformed local done head for task $ID; report readiness before approval" >&2
  exit 1
}

MERGE_CONTROL_LOCK=
MERGE_META_LOCK=
MERGE_PROJECT_LOCK=
REVISION_POSTURE_LOCK=
REVISION_TMP=
merge_control_cleanup() {
  [ -z "$REVISION_TMP" ] || rm -f -- "$REVISION_TMP"
  [ -z "$REVISION_POSTURE_LOCK" ] || fm_lock_release "$REVISION_POSTURE_LOCK" || true
  [ -z "$MERGE_PROJECT_LOCK" ] || fm_lock_release "$MERGE_PROJECT_LOCK" || true
  [ -z "$MERGE_META_LOCK" ] || fm_lock_release "$MERGE_META_LOCK" || true
  [ -z "$MERGE_CONTROL_LOCK" ] || fm_lock_release "$MERGE_CONTROL_LOCK" || true
}
trap merge_control_cleanup EXIT
local_landing_lock() {
  if [ -n "$REVISION" ]; then
    fm_lock_try_acquire "$1" || revision_refuse "could not acquire lock $1"
  else
    fm_lock_acquire_wait "$1"
  fi
}
MERGE_CONTROL_LOCK="$STATE/.control-$ID.lock"
local_landing_lock "$MERGE_CONTROL_LOCK"
MERGE_META_LOCK=$(fm_meta_lock_path "$META")
local_landing_lock "$MERGE_META_LOCK"
if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
  echo "error: task $ID changed while waiting to merge; refusing: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
fi
if [ "$FM_BACKLOG_META_SPAWN_GEN" != "$MERGE_EXPECTED_SPAWN_GEN" ]; then
  echo "error: task $ID changed incarnation while waiting to merge; refusing" >&2
  exit 1
fi
MERGE_HEAD=$(fm_dod_local_landing_head "$META") || {
  [ -z "$REVISION" ] || revision_refuse "missing original done head or malformed approval record for $ID"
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

default_branch() {
  local ref branch
  ref=$(git -C "$PROJ" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -n "$ref" ]; then
    echo "${ref#origin/}"
    return 0
  fi
  for branch in main master; do
    if git -C "$PROJ" show-ref --verify --quiet "refs/heads/$branch"; then
      echo "$branch"
      return 0
    fi
  done
  return 1
}

BASE_BRANCH=$(grep '^base_branch=' "$META" | cut -d= -f2- || true)
BRANCH=$(grep '^branch=' "$META" | cut -d= -f2- || true)
if [ -z "$BRANCH" ]; then
  [ -z "$REVISION" ] || revision_refuse "task $ID has no recorded ship branch"
  BRANCH="fm/$ID"
fi
if ! git check-ref-format --branch "$BRANCH" >/dev/null 2>&1; then
  echo "error: task $ID has an invalid recorded ship branch '$BRANCH'" >&2
  exit 1
fi
local_head_matches() {
  [ "$(git -C "$PROJ" rev-parse --verify --quiet "refs/heads/$BRANCH^{commit}")" = "$1" ]
}
project_git_dir=$(git -C "$PROJ" rev-parse --absolute-git-dir) || {
  echo "error: cannot determine the project checkout's Git directory" >&2
  exit 1
}
MERGE_PROJECT_LOCK="$project_git_dir/fm-local-landing.lock"
local_landing_lock "$MERGE_PROJECT_LOCK"
if [ -z "$REVISION" ]; then
  local_head_matches "$MERGE_HEAD" || { echo "error: branch $BRANCH differs from the recorded local done head; refusing" >&2; exit 1; }
fi

# The landing branch: the task's recorded base when it has one, else the
# project's default branch. A recorded base is read from the task record only.
if [ -n "$BASE_BRANCH" ]; then
  fm_base_branch_valid "$BASE_BRANCH" local-only none "fm-merge-local.sh $ID" || exit 1
  git -C "$PROJ" rev-parse --verify --quiet "refs/heads/$BASE_BRANCH" >/dev/null || {
    echo "error: task $ID lands on its recorded base branch '$BASE_BRANCH', but $PROJ has no local branch of that name; create or check it out there, then retry" >&2
    exit 1
  }
  DEFAULT=$BASE_BRANCH
else
  DEFAULT=$(default_branch) || { echo "error: cannot determine default branch for $PROJ; expected origin/HEAD, main, or master" >&2; exit 1; }
fi

if [ -n "$REVISION" ]; then
  # Same attended posture as releasing a captain hold. Serialize the
  # posture read through publication without changing the hold itself.
  # shellcheck source=bin/fm-afk-contract.sh
  . "$SCRIPT_DIR/fm-afk-contract.sh"
  REVISION_POSTURE_LOCK=$(fm_afk_contract_lock_path "$STATE")
  local_landing_lock "$REVISION_POSTURE_LOCK"
  if { [ -e "$STATE/.afk" ] && [ "$(fm_afk_mode "$STATE")" = away ]; } \
    || fm_afk_contract_away_present "$STATE"; then
    revision_refuse "record the approval in an attended session"
  fi
  landed=0
  initial_head=$(fm_dod_local_done_head "$META") || revision_refuse "could not read the original done head"
  git --no-replace-objects -C "$PROJ" merge-base --is-ancestor "$initial_head" "refs/heads/$DEFAULT" || landed=$?
  case "$landed" in
    0) revision_refuse "task $ID already landed on $DEFAULT" ;;
    1) ;;
    *) revision_refuse "could not verify whether task $ID landed on $DEFAULT" ;;
  esac
  local_head_matches "$REVISION" || revision_refuse "branch $BRANCH does not point at $REVISION"
  fm_dod_strict_descendant "$PROJ" "$MERGE_HEAD" "$REVISION" \
    || revision_refuse "$REVISION is not a strict descendant of $MERGE_HEAD"
  [ -f "$APPROVAL_FILE" ] && [ -r "$APPROVAL_FILE" ] || revision_refuse "approval file must be readable text"
  approved_at=$(date +%s)
  record=$(jq -cn --rawfile approval "$APPROVAL_FILE" --arg previous "$MERGE_HEAD" \
    --arg head "$REVISION" --arg at "$approved_at" '{previous: $previous, head: $head, at: $at, approval: $approval}') \
    || revision_refuse "could not read approval file"
  [ "$(fm_dod_revision_head "$record" "$MERGE_HEAD")" = "$REVISION" ] \
    || revision_refuse "approval file must contain the full commit ID $REVISION"
  worktree=$(fm_dod_meta_value "$META" worktree)
  REVISION_TMP=$(mktemp "$STATE/.local-revision-$ID.XXXXXX")
  { cat "$META" && printf '\nlocal_revision_approval=%s\n' "$record"; } > "$REVISION_TMP" \
    || revision_refuse "could not stage task metadata"
  # Recheck mutable Git state directly before publishing. Landing still
  # verifies the exact ref inside its own ref transaction.
  [ -n "$worktree" ] && [ "$(git -C "$worktree" rev-parse --verify HEAD)" = "$REVISION" ] \
    || revision_refuse "worker checkout does not point at $REVISION"
  dirt=$(GIT_OPTIONAL_LOCKS=0 git -C "$worktree" status --porcelain --untracked-files=all --ignore-submodules=none) \
    || revision_refuse "could not inspect worker checkout"
  [ -z "$dirt" ] || revision_refuse "worker checkout has uncommitted changes"
  local_head_matches "$REVISION" || revision_refuse "branch $BRANCH changed during approval"
  fm_backlog_record_publish "$REVISION_TMP" "$META" "local revision approval" "$STATE" \
    || revision_refuse "$FM_BACKLOG_TRANSITION_ERROR"
  printf 'recorded local revision approval for %s at %s\n' "$ID" "$REVISION"
  exit 0
fi

# The project's main checkout must be on the landing branch and clean, so the
# fast-forward lands predictably (firstmate never writes here otherwise).
cur=$(git -C "$PROJ" symbolic-ref HEAD 2>/dev/null || echo "")
cur=${cur#refs/heads/}
if [ "$cur" != "$DEFAULT" ]; then
  if [ -n "$BASE_BRANCH" ]; then
    echo "error: $PROJ is on '$cur', but task $ID lands on its recorded base branch '$BASE_BRANCH'; check out $BASE_BRANCH in $PROJ before retrying, because the base named at intake is the landing branch and is not re-pointed here" >&2
  else
    echo "error: $PROJ is on '$cur', expected default branch '$DEFAULT'; cannot merge safely" >&2
  fi
  exit 1
fi
if [ -n "$(git -C "$PROJ" status --porcelain 2>/dev/null | head -1)" ]; then
  echo "error: $PROJ has a dirty working tree; refusing to merge into it" >&2
  exit 1
fi

# Clean fast-forward only: DEFAULT must be an ancestor of BRANCH.
before=$(git -C "$PROJ" rev-parse --verify "refs/heads/$DEFAULT^{commit}")
if ! git -C "$PROJ" merge-base --is-ancestor "$before" "$MERGE_HEAD"; then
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
# locks the worker head together with the landing-branch update.
if [ "$(fm_dod_local_landing_head "$META")" != "$MERGE_HEAD" ] || ! local_head_matches "$MERGE_HEAD"; then
  echo "error: local done head or branch changed during approval check; refusing" >&2
  exit 1
fi
merge_status=0
# Stage the fast-forward with Git's two-tree checkout, which preserves local
# changes made since the clean-tree check and refuses obstructing files.
git -C "$PROJ" read-tree -m -u "$before" "$MERGE_HEAD" || exit $?
git -C "$PROJ" update-ref -m "merge $BRANCH: Fast-forward" --stdin >/dev/null <<EOF || merge_status=$?
start
verify refs/heads/$BRANCH $MERGE_HEAD
update refs/heads/$DEFAULT $MERGE_HEAD $before
prepare
commit
EOF
if [ "$merge_status" -ne 0 ]; then
  # The transaction left the landing branch untouched. Undo only the staged fast-forward;
  # the two-tree checkout also protects any intervening local edits here.
  git -C "$PROJ" read-tree -m -u "$MERGE_HEAD" "$before" || {
    echo "error: local merge refused and checkout restoration failed in $PROJ" >&2
    exit 1
  }
fi
fm_lock_release "$MERGE_META_LOCK" || true
MERGE_META_LOCK=
fm_lock_release "$MERGE_CONTROL_LOCK" || true
MERGE_CONTROL_LOCK=
[ "$merge_status" -eq 0 ] || exit "$merge_status"
after=$(git -C "$PROJ" rev-parse --short "refs/heads/$DEFAULT")
fm_lock_release "$MERGE_PROJECT_LOCK" || true
MERGE_PROJECT_LOCK=
# Opt-in fleet activity ledger (docs/fleet-ledger.md); off costs one file test.
[ ! -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/fleet-ledger" ] || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE "$SCRIPT_DIR/fm-fleet-ledger.sh" merged "$ID" local || true
echo "merged $BRANCH into local $DEFAULT ($before -> $after) in $PROJ"
