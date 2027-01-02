#!/usr/bin/env bash
# Promote a scout task to a ship task in place: the crewmate keeps its window,
# worktree, and loaded context; only the contract changes. Flips kind= to ship in
# state/<task-id>.meta so fm-teardown.sh applies the full ship-task teardown protection
# again. Promotion also writes the crewmate's ship instructions to
# data/<task-id>/ship-instructions.md, appends that same superseding contract to
# data/<task-id>/brief.md for future relaunches, and prints the fm-send.sh command
# that delivers it to the current worker. Those instructions carry the
# scratch-state inventory, the clean
# default-branch base, the immutable ship branch, and - rendered from
# bin/fm-dod-lib.sh, the single owner an ordinary ship brief also uses - the
# mode-specific Definition of done, so a promoted worker receives exactly the same
# delivery contract as a briefed one, including the no-mistakes mode's ask-user
# escalation rule and --yes ban. The instructions also carry `# Task` with
# `## Captain's intent` preserved from the scout brief and promotion's ship-time
# instructions under `## Firstmate spec`; the scout-time spec remains context but
# is not relabeled as the ship spec. Promotion refuses leftover `{TASK}` /
# `{FIRSTMATE_SPEC}` placeholders and a `## Captain's intent` line opening with
# a Captain label or address (bin/fm-dod-lib.sh). A pre-subsection scout
# brief contributes only Task lines explicitly marked as captain words to intent,
# read outside fenced blocks and indented examples so a quoted `Captain:` sample
# never passes the provenance gate as the ask (bin/fm-dod-lib.sh).
# A scout records no delivery posture, so promotion is where this task's delivery
# contract is decided: --mode, --yolo, and the ship branch resolved from
# --branch-prefix are written into the meta alongside the kind= flip. Firstmate resolves all three at promotion time, having just
# read the scout's report (AGENTS.md section 7); data/projects.md holds the
# captain's standing posture as context, and this script never looks that posture
# up. Promotion reads the project's forge and PR-text bindings and jj opt-in
# from the registry rather than treating those project facts as per-task decisions.
# The jj opt-in requires jj and jjhouse on both host and worker.
# no-mistakes-prod-only is a registry policy rather than a task mode and is refused.
# A scout spawned on a named base records base_branch= in its meta; promotion
# keeps that base as the ship's starting point and landing target (the pull
# request's base, or the branch a local-only landing fast-forwards), and refuses
# a forge that cannot carry one (bin/fm-dod-lib.sh fm_base_branch_valid).
# In a home with config/spawn-base-primary-checkout, which can start a scout from
# the primary checkout's default branch, a publishing mode without a named base
# on a project with an origin remote is told to return to origin's default
# branch instead, so commits origin has never received cannot ride along in
# what it publishes.
# There is no --forge flag here: the binding comes from the registry, and for a
# task record naming no project it is none. bin/fm-brief.sh takes --forge instead,
# because its forge binding is an explicit per-task input; bin/fm-spawn.sh checks
# that value against the registry; bin/fm-project-mode.sh's header owns the
# binding and bin/fm-dod-lib.sh owns what it changes for the worker, including
# the refusal of a forge on local-only. A forge=external project is refused
# outright, because its push guard is installed only by a ship spawn.
# The project's pr=manual binding is read the same way and applies to a promoted
# no-mistakes mode only (bin/fm-project-mode.sh --pr; bin/fm-dod-lib.sh's
# fm_pr_text_valid owns where it is accepted); the ship's Definition of done then
# carries it.
# Usage: fm-promote.sh <task-id> --mode <no-mistakes|direct-PR|local-only> --yolo <on|off> [--branch-prefix <prefix>] [--upstream-consent <host>/<owner>/<repo>] [--closes <issue>] [--opt-in-tools <list>]
# --upstream-consent records the captain's one-off approval for this task to
# publish to firstmate's own upstream repository; promotion applies the same
# self-repository publication gate as bin/fm-spawn.sh (bin/fm-role-lib.sh), so
# a promoted scout cannot gain authority a fresh ship spawn would be refused.
# --closes names the one issue the promoted ship fixes, explicitly and never
# inferred; it renders into the Definition of done and the task record exactly as
# bin/fm-brief.sh --closes does (bin/fm-dod-lib.sh's fm_closes_valid owns where
# it is accepted).
# --opt-in-tools names the entries of config/crew-opt-in-tools the promoted ship
# needs, validated exactly as bin/fm-spawn.sh --opt-in-tools validates them, and
# replaces the task record's opt_in_tools= (docs/configuration.md "Lean worker
# tools"); without it the scout's recorded opt-in stays. The running worker
# keeps the tools it launched with, so a changed opt-in prints the relaunch
# that adopts it.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-role-lib.sh
. "$SCRIPT_DIR/fm-role-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-public-followup-lib.sh
. "$SCRIPT_DIR/fm-public-followup-lib.sh"
# shellcheck source=bin/fm-secondmate-parent-lib.sh
. "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-exclude-tools-lib.sh
. "$SCRIPT_DIR/fm-exclude-tools-lib.sh"

MODE=
YOLO=
BRANCH_PREFIX=fm/
MODE_SET=0
YOLO_SET=0
FORGE=none
PR_TEXT=auto
UPSTREAM_CONSENT=
UPSTREAM_CONSENT_SET=0
CLOSES=
CLOSES_SET=0
OPT_IN_TOOLS=
OPT_IN_TOOLS_SET=0
POS=()
want_value=
for a in "$@"; do
  if [ -n "$want_value" ]; then
    case "$a" in
      --*) echo "error: --$want_value requires a value" >&2; exit 1 ;;
    esac
    case "$want_value" in
      mode) MODE=$a; MODE_SET=1 ;;
      yolo) YOLO=$a; YOLO_SET=1 ;;
      branch-prefix) BRANCH_PREFIX=$a ;;
      upstream-consent) UPSTREAM_CONSENT=$a; UPSTREAM_CONSENT_SET=1 ;;
      closes) CLOSES=$a; CLOSES_SET=1 ;;
      opt-in-tools) OPT_IN_TOOLS=$a; OPT_IN_TOOLS_SET=1 ;;
    esac
    want_value=
    continue
  fi
  case "$a" in
    --mode) want_value=mode ;;
    --mode=*) MODE=${a#--mode=}; MODE_SET=1 ;;
    --yolo) want_value=yolo ;;
    --yolo=*) YOLO=${a#--yolo=}; YOLO_SET=1 ;;
    --branch-prefix) want_value="branch-prefix" ;;
    --branch-prefix=*) BRANCH_PREFIX=${a#--branch-prefix=} ;;
    --closes) want_value="closes" ;;
    --closes=*) CLOSES=${a#--closes=}; CLOSES_SET=1 ;;
    --upstream-consent) want_value="upstream-consent" ;;
    --upstream-consent=*) UPSTREAM_CONSENT=${a#--upstream-consent=}; UPSTREAM_CONSENT_SET=1 ;;
    --opt-in-tools) want_value="opt-in-tools" ;;
    --opt-in-tools=*) OPT_IN_TOOLS=${a#--opt-in-tools=}; OPT_IN_TOOLS_SET=1 ;;
    *) POS+=("$a") ;;
  esac
done
[ -z "$want_value" ] || { echo "error: --$want_value requires a value" >&2; exit 1; }
[ "${#POS[@]}" -ge 1 ] || { echo "usage: fm-promote.sh <task-id> --mode <no-mistakes|direct-PR|local-only> --yolo <on|off>" >&2; exit 1; }
[ "$MODE_SET" -eq 1 ] || {
  echo "error: promotion requires --mode <no-mistakes|direct-PR|local-only>; decide it now from the scout's findings and the project's registered posture in data/projects.md" >&2
  exit 1
}
[ "$YOLO_SET" -eq 1 ] || {
  echo "error: promotion requires --yolo <on|off>; it is this task's merge authority, not a project lookup" >&2
  exit 1
}
case "$MODE" in
  no-mistakes|direct-PR|local-only) ;;
  no-mistakes-prod-only)
    echo "error: no-mistakes-prod-only is a registry policy, not a task mode; classify this task's surface and resolve it to no-mistakes or direct-PR" >&2
    exit 1 ;;
  *) echo "error: --mode must be one of no-mistakes, direct-PR, local-only (got '$MODE')" >&2; exit 1 ;;
esac
case "$YOLO" in
  on|off) ;;
  *) echo "error: --yolo must be on or off (got '$YOLO')" >&2; exit 1 ;;
esac
if [ "$OPT_IN_TOOLS_SET" -eq 1 ]; then
  [ -n "$OPT_IN_TOOLS" ] || { echo "error: --opt-in-tools requires a non-empty comma-separated list" >&2; exit 1; }
  OPT_IN_TOOLS=$(fm_opt_in_tools_request "$CONFIG" "$OPT_IN_TOOLS") || exit 1
fi
if [ "$UPSTREAM_CONSENT_SET" -eq 1 ]; then
  [ -n "$UPSTREAM_CONSENT" ] || { echo "error: --upstream-consent requires a non-empty <host>/<owner>/<repo> value" >&2; exit 1; }
  if [ "$MODE" = local-only ]; then
    echo "error: --upstream-consent is meaningless on local-only, which publishes nothing; drop it" >&2
    exit 1
  fi
  fm_role_scope_valid "$UPSTREAM_CONSENT" || {
    echo "error: --upstream-consent must be <host>/<owner>/<repo> (got '$UPSTREAM_CONSENT')" >&2
    exit 1
  }
  UPSTREAM_CONSENT=$(fm_role_scope_norm "$UPSTREAM_CONSENT")
fi
# A posture this forge cannot carry is refused once the registry binding has been
# read. Merge authority on a Gerrit forge is refused rather than quietly dropped,
# on the captain's decision of 2026-09-15 (bin/fm-project-mode.sh's header carries
# it). The call right below the definition is kept deliberately as a guard on the
# mode and yolo posture; it cannot refuse on the forge, which stays none until the
# registry supplies it after the lock, so the post-registry call is the one that
# fires.
refuse_impossible_forge_posture() {
  fm_forge_valid_for_mode "$FORGE" "$MODE" fm-promote.sh || return 1
  if [ "$FORGE" = gerrit ] && [ "$YOLO" = on ]; then
    echo "error: --yolo on is refused for forge=gerrit: a Code-Review+2 is a positive attributed claim that a named human approved and firstmate must not manufacture one (captain's decision 2026-09-15); promote with --yolo off and take any landing on a current explicit captain instruction naming that concrete change" >&2
    return 1
  fi
  # A scout launches without the per-task push guard a forge=external ship
  # carries (bin/fm-spawn.sh), and its task record has no forge=external line
  # for the ready-report gate, so promotion cannot hand it that contract safely.
  if [ "$FORGE" = external ]; then
    echo "error: promotion is refused for forge=external: a scout launches without the push guard and the task record that keep task branches off the shared origin; spawn a fresh ship task with bin/fm-brief.sh --forge external instead" >&2
    return 1
  fi
  return 0
}
refuse_impossible_forge_posture || exit 1

ID=${POS[0]}
fm_task_id_creation_valid "$ID" || { echo "error: invalid task id" >&2; exit 2; }
BRANCH="$BRANCH_PREFIX$ID"
if ! git check-ref-format --branch "$BRANCH" >/dev/null 2>&1; then
  echo "error: --branch-prefix and task id must form a valid git branch (got '$BRANCH')" >&2
  exit 1
fi
printf -v BRANCH_Q '%q' "$BRANCH"
CONTROL_LOCK="$STATE/.control-$ID.lock"
CONTROL_LOCK_HELD=0
META_LOCK=
META_LOCK_HELD=0
TMP=
META=
SCOUT_BRIEF=
BRIEF_ORIGINAL=
BRIEF_REPLACEMENT=
promote_cleanup() {
  local status=$?
  [ -z "$TMP" ] || rm -f -- "$TMP" 2>/dev/null || true
  [ -z "$BRIEF_REPLACEMENT" ] || rm -f -- "$BRIEF_REPLACEMENT" 2>/dev/null || true
  if [ -n "$BRIEF_ORIGINAL" ] && [ -e "$BRIEF_ORIGINAL" ]; then
    mv -f -- "$BRIEF_ORIGINAL" "$SCOUT_BRIEF" 2>/dev/null || true
  fi
  if [ "$META_LOCK_HELD" = 1 ]; then
    META_LOCK_HELD=0
    fm_lock_release "$META_LOCK" || true
  fi
  if [ "$CONTROL_LOCK_HELD" = 1 ]; then
    CONTROL_LOCK_HELD=0
    fm_lock_release "$CONTROL_LOCK" || true
  fi
  return "$status"
}
trap promote_cleanup EXIT
fm_lock_try_acquire "$CONTROL_LOCK" || {
  echo "error: another lifecycle action is already running for task $ID; nothing was changed" >&2
  exit 1
}
CONTROL_LOCK_HELD=1
"$FM_ROOT/bin/fm-guard.sh" || true
META="$STATE/$ID.meta"
[ -d "$STATE" ] || { echo "error: state dir not found: $STATE" >&2; exit 1; }
META_LOCK=$(fm_meta_lock_path "$META") || exit 1
fm_lock_acquire_wait "$META_LOCK"
META_LOCK_HELD=1
if ! fm_backlog_record_present "$META" "task record" "$STATE"; then
  echo "error: task record for $ID is unsafe or missing ($FM_BACKLOG_TRANSITION_ERROR)" >&2
  exit 1
fi
grep -qx 'kind=scout' "$META" || { echo "error: task $ID is not a scout task (kind=scout not in meta)" >&2; exit 1; }

# Unlike the mode and yolo above, the forge is not a per-task decision: it is the
# captain's project binding, so promotion takes it from the registry rather than
# from a flag firstmate must remember.
PROMOTE_PROJECT=$(sed -n 's/^project=//p' "$META" | head -n 1)
PROMOTE_JJ_MANAGED=no
if [ -n "$PROMOTE_PROJECT" ]; then
  PROMOTE_PROJECT_NAME=$(basename "$PROMOTE_PROJECT")
  if ! PROMOTE_STANDING_FORGE=$("$FM_ROOT/bin/fm-project-mode.sh" --forge "$PROMOTE_PROJECT_NAME"); then
    echo "error: $ID cannot promote: the registry entry for $PROMOTE_PROJECT_NAME does not resolve to a delivery posture (see the refusal above); correct data/projects.md and promote again" >&2
    exit 1
  fi
  FORGE=${PROMOTE_STANDING_FORGE:-none}
  refuse_impossible_forge_posture || exit 1
  if ! PROMOTE_STANDING_PR=$("$FM_ROOT/bin/fm-project-mode.sh" --pr "$PROMOTE_PROJECT_NAME"); then
    echo "error: $ID cannot promote: the registry entry for $PROMOTE_PROJECT_NAME does not resolve to a delivery posture (see the refusal above); correct data/projects.md and promote again" >&2
    exit 1
  fi
  [ "$MODE" != no-mistakes ] || PR_TEXT=${PROMOTE_STANDING_PR:-auto}
  PROMOTE_JJ_MANAGED=$(FM_DATA_OVERRIDE="$DATA" "$FM_ROOT/bin/fm-project-mode.sh" --jj-managed "$PROMOTE_PROJECT_NAME") || exit 1
  if [ "$PROMOTE_JJ_MANAGED" = yes ] && { ! command -v jj >/dev/null 2>&1 || ! command -v jjhouse >/dev/null 2>&1; }; then
    echo "error: $PROMOTE_PROJECT_NAME is registered jj-managed in data/projects.md but jj/jjhouse is not on PATH; a jj-managed project forbids raw git writes, so there is no branch step this host can run - provision jjhouse here or remove the jj token, then promote again" >&2
    exit 1
  fi
fi
BASE_BRANCH=$(sed -n 's/^base_branch=//p' "$META" | head -n 1)
fm_base_branch_valid "$BASE_BRANCH" "$MODE" "$FORGE" "fm-promote.sh $ID" || exit 1
if [ "$CLOSES_SET" -eq 1 ]; then
  [ -n "$CLOSES" ] || { echo "error: --closes requires a positive issue number" >&2; exit 1; }
  fm_closes_valid "$CLOSES" "$MODE" "$FORGE" "fm-promote.sh $ID --closes" || exit 1
fi
# The same self-repository publication gate bin/fm-spawn.sh applies to a fresh
# ship spawn runs here on the recorded project: a promoted scout reaches no
# greater upstream authority than the spawn path would grant.
if [ "$MODE" != local-only ] && [ -n "$PROMOTE_PROJECT" ]; then
  gate_rc=0
  fm_role_gate_self_publish "$FM_HOME" "$CONFIG" "$PROMOTE_PROJECT" "$FM_ROOT" "$UPSTREAM_CONSENT" || gate_rc=$?
  case $gate_rc in
  0 | 2) ;;
  *)
    echo "error: promotion refused for $ID: $FM_ROLE_PUB_DENIAL" >&2
    echo "error: to let this home publish to ${FM_ROLE_PUB_TARGET:-that repository}, write 'maintainer ${FM_ROLE_PUB_TARGET:-<host>/<owner>/<repo>}' into $CONFIG/firstmate-role (docs/configuration.md \"Firstmate role\"), or pass --upstream-consent ${FM_ROLE_PUB_TARGET:-<host>/<owner>/<repo>} for this one task with the captain's explicit approval" >&2
    exit 1
    ;;
  esac
fi
PROMOTE_BASE_WORDS='default-branch base'
[ -z "$BASE_BRANCH" ] || PROMOTE_BASE_WORDS="copy of the base branch \`$BASE_BRANCH\`"
# A home with config/spawn-base-primary-checkout may have started this scout from
# the primary checkout's default branch (bin/fm-spawn.sh's header owns that
# rule), so a publishing mode is told which default branch to return to. Spawn
# applies that rule only to a project with an origin remote, so a project
# without one keeps the wording above.
if [ -z "$BASE_BRANCH" ] && fm_mode_publishes "$MODE" && [ -e "$CONFIG/spawn-base-primary-checkout" ] \
  && [ -n "$PROMOTE_PROJECT" ] && git -C "$PROMOTE_PROJECT" remote get-url origin >/dev/null 2>&1; then
  PROMOTE_BASE_WORDS="copy of origin's default branch rather than the primary checkout's, which can carry commits origin has never received"
fi
# An unbound project keeps the exact wording it always had.
PROMOTE_FORGE_WORDS=
[ "$FORGE" = none ] || PROMOTE_FORGE_WORDS=" forge=$FORGE"
PROMOTE_PR_WORDS=
[ "$PR_TEXT" = auto ] || PROMOTE_PR_WORDS=" pr=$PR_TEXT"
PROMOTE_CONSENT_WORDS=
[ -z "$UPSTREAM_CONSENT" ] || PROMOTE_CONSENT_WORDS=" upstream-consent=$UPSTREAM_CONSENT"
[ -z "$CLOSES" ] || PROMOTE_CONSENT_WORDS="$PROMOTE_CONSENT_WORDS closes=$CLOSES"

SCOUT_BRIEF="$DATA/$ID/brief.md"
if fm_brief_task_placeholders_present "$SCOUT_BRIEF"; then
  echo "error: $SCOUT_BRIEF still contains {TASK} or {FIRSTMATE_SPEC}; preserve the original ask in ## Captain's intent and fill the scout-time ## Firstmate spec; promotion generates a separate ship-time spec" >&2
  exit 1
fi
if ! fm_brief_task_content_valid "$SCOUT_BRIEF"; then
  echo "error: $SCOUT_BRIEF must contain nonempty ## Captain's intent and ## Firstmate spec subsections (or a nonempty legacy # Task body) before promotion" >&2
  exit 1
fi
if ADDRESS_LINE=$(fm_brief_intent_address_line "$SCOUT_BRIEF"); then
  echo "error: $SCOUT_BRIEF ## Captain's intent has an operator-address line: $ADDRESS_LINE; write the captain's actual words without a Captain label or address before promotion, since the heading already records provenance" >&2
  exit 1
fi
if fm_brief_task_heading_present "$SCOUT_BRIEF" "## Captain's intent"; then
  INTENT_BODY=$(fm_brief_task_heading_body "$SCOUT_BRIEF" "## Captain's intent")
else
  TASK_BODY=$(fm_brief_heading_body "$SCOUT_BRIEF" "# Task")
  INTENT_BODY=$(fm_brief_marked_captain_words "$TASK_BODY")
fi
if [ -z "$(printf '%s' "$INTENT_BODY" | tr -d '[:space:]')" ]; then
  echo "error: $SCOUT_BRIEF has no provenance-marked Captain's intent; add the captain's actual words before promotion" >&2
  exit 1
fi

# The promoted worker must receive the same delivery contract an ordinary ship
# brief carries, so the mode-specific Definition of done is rendered from its
# single owner (bin/fm-dod-lib.sh) rather than summarised into a hint line. A
# promoted no-mistakes worker that never received the ask-user escalation rule or
# the --yes ban is the delivery hole this file used to leave open.
INSTRUCTIONS="$DATA/$ID/ship-instructions.md"
PROMOTION_ASK_USER_BLOCK=
if [ "$MODE" = no-mistakes ]; then
  PROMOTION_ASK_USER_BLOCK=$(fm_ask_user_escalation_block "$DATA" "$ID")
fi
if [ "$PROMOTE_JJ_MANAGED" = yes ]; then
  printf -v JJ_BOOKMARK_Q '%q' "\"${BRANCH//\"/\\\"}\""
  PROMOTE_BRANCH_STEP="This repo is jj-managed (its AGENTS.md forbids raw git write commands): run \`command -v jj && command -v jjhouse\` in your environment; if either is missing, append \`blocked [at=<epoch>]: jj tooling missing in worker environment\` to the status file and stop; if both are present, run \`jj bookmark create $JJ_BOOKMARK_Q\`."
else
  PROMOTE_BRANCH_STEP="\`git checkout -b $BRANCH_Q --\`."
fi
IFS= read -r -d '' PROMOTION_SHIP_SPEC <<EOF || true
If these promotion steps were already completed before a relaunch, preserve the existing \`$BRANCH_Q\` branch and continue from its current state; do not repeat them destructively.
1. **Verify isolation before anything else.** Run \`pwd -P\` and \`git rev-parse --show-toplevel\`; both must resolve to the disposable task worktree you were launched in, such as a treehouse pool path or an Orca-managed worktree, not the primary checkout firstmate operates from. If either does not resolve to the worktree you were launched in, stop and escalate to firstmate.
2. Inventory this worktree's scratch state with \`git status\` and \`git log\` before changing anything.
3. Return to a clean $PROMOTE_BASE_WORDS, then create your branch: $PROMOTE_BRANCH_STEP
4. Carry over only the intended fix changes. Leave scratch commits, debug edits, and experiment files behind.
5. If you reproduced a bug, turn that reproduction into a regression test.
6. Treat the scout-time Firstmate spec and any unmarked legacy \`# Task\` text as investigation context, not captain intent or current ship-time instructions.
7. Everything else in your original instructions carries over unchanged: the status protocol; the instruction inbox and its acknowledgement; the escalation rules, including ask-user; and every safety rule, except where the current delivery contract below explicitly replaces scout-only delivery rules.
EOF
promote_delivery_contract() {
  cat <<EOF
# Current delivery mode contract
This task is now kind=ship with mode=$MODE$PROMOTE_FORGE_WORDS$PROMOTE_PR_WORDS$PROMOTE_CONSENT_WORDS.
This section supersedes every earlier brief instruction about delivery mode.
These current ship instructions supersede the scout delivery rules and report-based Definition of done.
Any earlier "Never push" or scout-only delivery language in this file is superseded.
This replaces the scout rule limiting outside-worktree writes to the report and status file.
Keep project edits inside this worktree; keep proof and scratch output outside it, under \`$DATA/$ID/\` or a temporary directory.
Outside the worktree, write only that task material and the status and steering-inbox records authorized below.
Leave the worktree clean before reporting done.
The mode-specific Definition of done below is the current delivery contract.

# Current ship safety rule
EOF
  fm_ship_rule_one "$MODE" "$ID" "$BRANCH" "$FORGE" "$BASE_BRANCH"
  if [ -n "$PROMOTION_ASK_USER_BLOCK" ]; then
    printf '\nThe no-mistakes ask-user escalation below supersedes the scout rule 6 escalation shape.\n'
    printf '%s\n' "$PROMOTION_ASK_USER_BLOCK"
  fi
  printf '\n'
  fm_dod_block "$MODE" "$ID" "$BRANCH" "$FORGE" "$BASE_BRANCH" "$UPSTREAM_CONSENT" "$PR_TEXT" "$CLOSES"
}
mkdir -p "$DATA/$ID"
[ ! -d "$INSTRUCTIONS" ] || { echo "error: ship instructions path is a directory: $INSTRUCTIONS" >&2; exit 1; }
TMP="$DATA/$ID/.ship-instructions.md.${BASHPID:-$$}"
{
  cat <<EOF
Your scout task has been promoted to a ship task, mode=$MODE. Your window, worktree, and context stay as they are; only the contract below changes.

# Task
## Captain's intent
EOF
  printf '%s\n' "$INTENT_BODY"
  cat <<EOF

## Firstmate spec
$PROMOTION_SHIP_SPEC

EOF
  promote_delivery_contract
} > "$TMP" || { echo "error: could not render ship instructions for mode=$MODE" >&2; exit 1; }
mv "$TMP" "$INSTRUCTIONS"
TMP=
[ -f "$INSTRUCTIONS" ] && [ -r "$INSTRUCTIONS" ] || { echo "error: ship instructions were not published as a readable file: $INSTRUCTIONS" >&2; exit 1; }

# The current worker receives the instructions through fm-send, but a replacement
# worker is launched from brief.md. Publish the same explicit precedence contract
# there so a later relaunch cannot revive the original scout delivery rules.
BRIEF_REPLACEMENT="$DATA/$ID/.brief.md.promote.${BASHPID:-$$}"
{
  cat "$SCOUT_BRIEF"
  printf '\n\n'
  printf '# Current ship Firstmate spec\n%s\n\n' "$PROMOTION_SHIP_SPEC"
  promote_delivery_contract
} > "$BRIEF_REPLACEMENT" || {
  echo "error: could not render the promoted brief for mode=$MODE" >&2
  exit 1
}
BRIEF_ORIGINAL="$DATA/$ID/.brief.md.scout.${BASHPID:-$$}"
mv "$SCOUT_BRIEF" "$BRIEF_ORIGINAL" || {
  echo "error: could not stage the scout brief for promotion: $SCOUT_BRIEF" >&2
  exit 1
}
if ! mv "$BRIEF_REPLACEMENT" "$SCOUT_BRIEF"; then
  if mv "$BRIEF_ORIGINAL" "$SCOUT_BRIEF" 2>/dev/null; then
    BRIEF_ORIGINAL=
  fi
  echo "error: could not publish the promoted brief: $SCOUT_BRIEF" >&2
  exit 1
fi
BRIEF_REPLACEMENT=

TMP="$STATE/.$ID.meta.promote.${BASHPID:-$$}"
PROMOTE_PRIOR_OPT_IN_TOOLS=$(sed -n 's/^opt_in_tools=//p' "$META" | head -n 1)
[ "$OPT_IN_TOOLS_SET" -eq 1 ] || OPT_IN_TOOLS=$PROMOTE_PRIOR_OPT_IN_TOOLS
grep -v -e '^kind=' -e '^mode=' -e '^yolo=' -e '^branch=' -e '^upstream_consent=' -e '^closes=' -e '^opt_in_tools=' "$META" > "$TMP"
{
  echo "kind=ship"
  echo "mode=$MODE"
  echo "yolo=$YOLO"
  echo "branch=$BRANCH"
  [ -z "$UPSTREAM_CONSENT" ] || echo "upstream_consent=$UPSTREAM_CONSENT"
  [ -z "$CLOSES" ] || echo "closes=$CLOSES"
  [ -z "$OPT_IN_TOOLS" ] || echo "opt_in_tools=$OPT_IN_TOOLS"
} >> "$TMP"
if ! fm_backlog_atomic_transition publish "$TMP" "$META" "task record" "$STATE"; then
  rm -f -- "$TMP"
  TMP=
  echo "error: task record for $ID could not be published ($FM_BACKLOG_TRANSITION_ERROR)" >&2
  exit 1
fi
TMP=
rm -f -- "$BRIEF_ORIGINAL" 2>/dev/null || true
BRIEF_ORIGINAL=
fm_lock_release "$META_LOCK"
META_LOCK_HELD=0

HOME_Q=$(printf '%q' "$FM_HOME")
INSTRUCTIONS_Q=$(printf '%q' "$INSTRUCTIONS")
echo "promoted $ID to ship mode=$MODE yolo=$YOLO$PROMOTE_FORGE_WORDS$PROMOTE_PR_WORDS (teardown protection restored)"
echo "wrote ship instructions for mode=$MODE$PROMOTE_FORGE_WORDS$PROMOTE_PR_WORDS: $INSTRUCTIONS"
echo "next: FM_HOME=$HOME_Q bin/fm-send.sh fm-$ID \"\$(cat $INSTRUCTIONS_Q)\""
if [ "$OPT_IN_TOOLS" != "$PROMOTE_PRIOR_OPT_IN_TOOLS" ]; then
  echo "opt-in tools recorded: ${OPT_IN_TOOLS:-none}; the running worker keeps the tools it launched with, so adopt them with: FM_HOME=$HOME_Q bin/fm-control.sh $ID relaunch --note <progress note>"
fi

promote_print_rechain_hint() {
  local consent_home=$1 work_home=$2 task_id=$3 id prefix
  prefix=
  [ "$consent_home" = "$FM_HOME" ] || prefix="FM_HOME=$(printf '%q' "$consent_home") "
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    [ "$(fm_pf_registry_get "$consent_home/state" "$id" state)" = delivered ] || continue
    echo "next: ${prefix}bin/fm-public-followup.sh rechain <new-obligation-id> --from $id --work-home $work_home --work-id $task_id --expected pr-merged"
  done <<EOF
$(fm_pf_registry_ids_for_work "$consent_home/state" "$work_home" "$task_id")
EOF
}

promote_canonical_home() {
  local home=$1
  case "$home" in /*) ;; *) return 1 ;; esac
  CDPATH='' cd -- "$home" 2>/dev/null && pwd -P
}

promote_resolve_primary_home() {
  local parent=$1 child=$2 mate_id=$3 parent_meta registry meta_home
  fm_pf_home_id_valid "secondmate:$mate_id" || return 1
  parent=$(promote_canonical_home "$parent") || return 1
  child=$(promote_canonical_home "$child") || return 1
  [ "$parent" != "$child" ] || return 1
  parent_meta="$parent/state/$mate_id.meta"
  [ -f "$parent_meta" ] && [ ! -L "$parent_meta" ] || return 1
  [ "$(fmx_meta_get "$parent_meta" kind)" = secondmate ] || return 1
  meta_home=$(fmx_meta_get "$parent_meta" home)
  meta_home=$(CDPATH='' cd -- "$meta_home" 2>/dev/null && pwd -P) || return 1
  [ "$meta_home" = "$child" ] || return 1
  registry="$parent/data/secondmates.md"
  secondmate_registry_validate_bindings "$registry" secondmate_registry_path_key \
    "$mate_id" "$child" || return 1
  printf '%s\n' "$parent"
}

promote_warn_parent_unresolved() {
  echo "warning: could not resolve the consent-holding parent home for secondmate $1; promotion succeeded, but any open public loop must be inspected and rechained from the parent." >&2
}

if [ -f "$FM_HOME/.fm-secondmate-home" ]; then
  PROMOTE_MATE_ID=$(sed -n '1p' "$FM_HOME/.fm-secondmate-home" 2>/dev/null || true)
  PROMOTE_PARENT_RECORD=absent
  PROMOTE_PARENT_ROUTE=
  PROMOTE_DURABLE_PARENT=
  if [ -e "$FM_HOME/.fm-secondmate-parent" ] || [ -L "$FM_HOME/.fm-secondmate-parent" ]; then
    PROMOTE_PARENT_RECORD=invalid
    if fm_secondmate_parent_record_parse "$FM_HOME/.fm-secondmate-parent"; then
      PROMOTE_PARENT_RECORD=valid
      PROMOTE_PARENT_ROUTE=$FM_SECONDMATE_PARENT_ROUTE
      PROMOTE_DURABLE_PARENT=$FM_SECONDMATE_PARENT_HOME
    fi
  fi
  if [ "$PROMOTE_PARENT_RECORD" = invalid ]; then
    promote_warn_parent_unresolved "$PROMOTE_MATE_ID"
  elif [ "$PROMOTE_PARENT_ROUTE" = local ]; then
    PROMOTE_PARENT_CANDIDATE=${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-$PROMOTE_DURABLE_PARENT}
    PROMOTE_PARENT_BINDINGS_MATCH=1
    if [ -n "${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-}" ]; then
      PROMOTE_LIVE_PARENT=$(promote_canonical_home "$FM_PUBLIC_FOLLOWUP_PRIMARY_HOME") \
        || PROMOTE_PARENT_BINDINGS_MATCH=0
      PROMOTE_RECORDED_PARENT=$(promote_canonical_home "$PROMOTE_DURABLE_PARENT") \
        || PROMOTE_PARENT_BINDINGS_MATCH=0
      if [ "$PROMOTE_PARENT_BINDINGS_MATCH" = 1 ] \
          && [ "$PROMOTE_LIVE_PARENT" != "$PROMOTE_RECORDED_PARENT" ]; then
        PROMOTE_PARENT_BINDINGS_MATCH=0
      fi
    fi
    if [ "$PROMOTE_PARENT_BINDINGS_MATCH" = 1 ] \
        && PROMOTE_PARENT=$(promote_resolve_primary_home \
          "$PROMOTE_PARENT_CANDIDATE" "$FM_HOME" "$PROMOTE_MATE_ID"); then
      if fm_pf_relay_active "$PROMOTE_PARENT"; then
        promote_print_rechain_hint "$PROMOTE_PARENT" "secondmate:$PROMOTE_MATE_ID" "$ID"
      fi
    else
      promote_warn_parent_unresolved "$PROMOTE_MATE_ID"
    fi
  elif [ "$PROMOTE_PARENT_ROUTE" = remote ]; then
    PROMOTE_HOME_ENV_TOKEN=
    if [ -f "$FM_HOME/.env" ]; then
      PROMOTE_HOME_ENV_TOKEN=$(fmx_env_get FMX_PAIRING_TOKEN "$FM_HOME/.env")
    fi
    if [ -n "$PROMOTE_HOME_ENV_TOKEN" ]; then
      promote_warn_parent_unresolved "$PROMOTE_MATE_ID"
    fi
  elif [ -n "${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-}" ]; then
    if fm_pf_relay_active "$FM_PUBLIC_FOLLOWUP_PRIMARY_HOME"; then
      if PROMOTE_PARENT=$(promote_resolve_primary_home \
          "$FM_PUBLIC_FOLLOWUP_PRIMARY_HOME" "$FM_HOME" "$PROMOTE_MATE_ID"); then
        promote_print_rechain_hint "$PROMOTE_PARENT" "secondmate:$PROMOTE_MATE_ID" "$ID"
      else
        promote_warn_parent_unresolved "$PROMOTE_MATE_ID"
      fi
    fi
  elif fm_pf_relay_active "$FM_HOME"; then
    promote_warn_parent_unresolved "$PROMOTE_MATE_ID"
  fi
elif fm_pf_relay_active "$FM_HOME"; then
  promote_print_rechain_hint "$FM_HOME" main "$ID"
fi
