#!/usr/bin/env bash
# Behavior tests for the lane preflight (bin/fm-lane-preflight-lib.sh owns the
# contract; bin/fm-spawn.sh runs it). A project declared in
# config/lane-preflight launches a lane only after its supervisor-issued
# agent-kit grant and its declared repo and tool access check out; anything
# missing becomes a held backlog item naming the check and the resume action,
# and nothing launches.
#
# Every spawn case drives the real bin/fm-spawn.sh against a real project clone
# with an origin, a real markdown backlog through tasks-axi, a fake tmux pane,
# a pool-layout treehouse fake whose leased copies are real linked worktrees, a
# fake gh, and a stub ak-gate that checks the grant's task, worktree and the
# directory it runs from the way the real gate does, pinned in the declaration
# by its fixture digest and adapter identity. The real gate is not used here:
# its grant ledger lives in the account's real home directory.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$ROOT/bin/fm-classify-lib.sh"

# The runner may itself be a Firstmate launch carrying these names.
unset TASKS_AXI_BACKEND AK_LIFECYCLE_POLICY AK_LIFECYCLE_SUPERVISOR \
  AK_LIFECYCLE_SUPERVISOR_DECLARATION XDG_STATE_HOME NODE_OPTIONS || :

command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }
NODE_EXECUTABLE=$(node -p 'process.execPath')

TMP_ROOT=$(fm_test_tmproot fm-lane-preflight)
HELD_EXIT=4

# --- fixture ----------------------------------------------------------------

write_pool_treehouse() {  # <fakebin>
  cat > "$1/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'treehouse %s\n' "$*" >> "${FM_FAKE_TREEHOUSE_LOG:-/dev/null}"
case "${1:-}" in
  get)
    case " $* " in *" --lease "*) ;; *) exit 0 ;; esac
    [ -n "${FM_FAKE_POOL:-}" ] || exit 1
    n=$(( $(find "$FM_FAKE_POOL" -mindepth 1 -maxdepth 1 -type d | wc -l) + 1 ))
    mkdir -p "$FM_FAKE_POOL/$n"
    git -C "$PWD" worktree add --quiet --detach "$FM_FAKE_POOL/$n/project" >/dev/null 2>&1 || exit 1
    [ -z "${FM_FAKE_CLAIM_BLOCK_ON_GET:-}" ] || mkdir "$FM_FAKE_POOL/$n/.fm-slot-owner"
    [ -z "${FM_FAKE_GATE_REPLACE_ON_GET:-}" ] || printf '\n// changed during reservation\n' >> "$FM_FAKE_GATE_REPLACE_ON_GET"
    printf '%s\n' "$FM_FAKE_POOL/$n/project"
    ;;
esac
exit 0
SH
  chmod +x "$1/treehouse"
}

write_fake_gh() {  # <fakebin>
  cat > "$1/gh" <<'SH'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >> "${FM_FAKE_GH_LOG:-/dev/null}"
case "${1:-} ${2:-}" in
  "api repos/"*)
    printf '%s\n' "${FM_FAKE_GH_PUSH:-true}"
    exit "${FM_FAKE_GH_RC:-0}"
    ;;
esac
exit 0
SH
  chmod +x "$1/gh"
}

# A stand-in for agent-kit's `bypass check`: refuses a policy in the
# environment, a grant for another task, and a run from any directory other
# than the grant's worktree, as the real gate does.
write_stub_gate() {  # <path>
  cat > "$1" <<'JS'
import { appendFileSync, readFileSync, realpathSync } from "node:fs";
import { spawnSync } from "node:child_process";
const args = process.argv.slice(2);
const get = (k) => { const i = args.indexOf(k); return i < 0 ? undefined : args[i + 1]; };
if (process.env.FM_FAKE_GATE_LOG) appendFileSync(process.env.FM_FAKE_GATE_LOG, `${args.join(" ")} cwd=${process.cwd()}\n`);
const refuse = (why) => { console.error(`ak lifecycle bypass check: refused: ${why}`); process.exit(1); };
if (args[0] !== "bypass" || args[1] !== "check") { console.error("stub gate: unsupported"); process.exit(2); }
if ((process.env.AK_LIFECYCLE_POLICY ?? "") !== "") refuse("a bypass grant does not apply under the unattended policy");
if (process.env.NODE_OPTIONS !== undefined) refuse("NODE_OPTIONS must be scrubbed before running pinned gate");
if (process.env.AK_LIFECYCLE_SUPERVISOR !== undefined || process.env.AK_LIFECYCLE_SUPERVISOR_DECLARATION !== undefined) {
  console.error("stub gate: ambient supervisor env must be unset");
  process.exit(2);
}
if (process.env.FM_FAKE_GATE_EXIT2) { console.error("stub gate: usage error"); process.exit(2); }
if (!get("--run") && spawnSync("git", ["symbolic-ref", "--quiet", "HEAD"]).status !== 0) refuse("detached HEAD requires --run");
if (process.env.FM_FAKE_GATE_REFUSE) refuse("stub refusal");
const grant = JSON.parse(readFileSync(get("--grant"), "utf8"));
if (grant.task_id !== get("--task")) refuse(`bypass grant is for task ${grant.task_id}, not ${get("--task")}`);
if (realpathSync(process.cwd()) !== realpathSync(grant.worktree)) refuse("not the worktree the grant names");
process.stdout.write(JSON.stringify({ mode: "bypass", task_id: grant.task_id }) + "\n");
JS
}

# make_case <name> [task-id...]: one home with a markdown backlog and a brief
# and queued item per task, a project clone with an origin, an empty pool and
# every fake. Sets CASE_DIR HOME_DIR PROJ_DIR POOL_DIR FAKEBIN_DIR.
make_case() {
  local name=$1 id
  shift
  CASE_DIR="$TMP_ROOT/$name"
  HOME_DIR="$CASE_DIR/home"
  PROJ_DIR="$CASE_DIR/project"
  POOL_DIR="$CASE_DIR/pool"
  mkdir -p "$CASE_DIR/grants" "$POOL_DIR"
  FAKEBIN_DIR=$(fm_test_make_spawn_fakebin "$CASE_DIR/fake" gh-axi no-mistakes)
  # tasks-axi uses /usr/bin/env node. Pin the resolved executable so a test
  # HOME cannot make a version-manager shim reject the operator's config.
  ln -s "$NODE_EXECUTABLE" "$FAKEBIN_DIR/node"
  write_pool_treehouse "$FAKEBIN_DIR"
  write_fake_gh "$FAKEBIN_DIR"
  write_stub_gate "$CASE_DIR/ak-gate.mjs"
  printf '{"version":4,"worktrees":[]}\n' > "$POOL_DIR/treehouse-state.json"
  : > "$CASE_DIR/treehouse.log"
  : > "$CASE_DIR/gh.log"
  : > "$CASE_DIR/gate.log"
  fm_test_spawn_home "$HOME_DIR" codex
  fm_test_tasks_toml "$HOME_DIR/.tasks.toml"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$HOME_DIR/data/backlog.md"
  fm_git_init_commit "$PROJ_DIR"
  fm_git_add_origin "$PROJ_DIR" "$CASE_DIR/project.origin.git"
  git -C "$PROJ_DIR" fetch --quiet origin main
  for id in "$@"; do
    add_task "$id"
  done
}

add_task() {  # <id>
  fm_test_spawn_brief "$HOME_DIR" "$1"
  tasks-axi add "$1" "item for $1" --kind ship --file "$HOME_DIR/data/backlog.md" >/dev/null
}

declare_preflight() {  # <line>...
  printf '%s\n' "$@" > "$HOME_DIR/config/lane-preflight"
}

FIXTURE_ADAPTER=fixture-fork@0000000/cursor

gate_sha256() {  # <file>
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

# ak_line <project> [extra options...]: an ak-grant line pinning this case's
# fixture gate by its digest and adapter identity.
ak_line() {
  local project=$1
  shift
  printf '%s ak-grant gate=%s sha256=%s adapter=%s%s' "$project" "$CASE_DIR/ak-gate.mjs" \
    "$(gate_sha256 "$CASE_DIR/ak-gate.mjs")" "$FIXTURE_ADAPTER" "${*:+ $*}"
}

# run_spawn <pane-path> <fm-spawn args...>
run_spawn() {
  local pane=$1
  shift
  : > "$CASE_DIR/launch.log"
  : > "$CASE_DIR/pane.log"
  FM_FAKE_POOL="$POOL_DIR" \
    FM_FAKE_TREEHOUSE_LOG="$CASE_DIR/treehouse.log" FM_FAKE_GH_LOG="$CASE_DIR/gh.log" \
    FM_FAKE_GATE_LOG="$CASE_DIR/gate.log" \
    FM_FAKE_LAUNCH_LOG="$CASE_DIR/launch.log" FM_FAKE_PANE_LOG="$CASE_DIR/pane.log" \
    fm_test_run_spawn "$HOME_DIR" "$pane" "$FAKEBIN_DIR" "$@"
}

spawn_ship() {  # <pane-path> <id> [extra args...]
  local pane=$1 id=$2
  shift 2
  run_spawn "$pane" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off "$@"
}

# A plain isolated copy for a lane the preflight does not reserve for.
new_worktree() {  # <name>
  git -C "$PROJ_DIR" worktree add --quiet -b "wt-$1" "$CASE_DIR/wt-$1"
  printf '%s\n' "$CASE_DIR/wt-$1"
}

row_field() {  # <id> <field>
  FM_HOME="$HOME_DIR" "$ROOT/bin/fm-tasks-axi.sh" show "$1" 2>/dev/null |
    sed -n "s/^  $2: *//p" | head -1 | jq -Rr '. as $raw | try fromjson catch $raw'
}

release_hold() {  # <id>
  tasks-axi unhold "$1" --file "$HOME_DIR/data/backlog.md" >/dev/null
}

reserved_copy() {  # <id>
  sed -n 's/^worktree=//p' "$HOME_DIR/state/$1.lane-reserve" 2>/dev/null | head -1
}

pool_slots() { find "$POOL_DIR" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' '; }

# write_grant <file> <task> <worktree> <expires-iso> [covers-json]
write_grant() {
  jq -n --arg task "$2" --arg wt "$3" --arg exp "$4" --argjson covers "${5:-[\"super-align\",\"super-bound\",\"super-ship\"]}" \
    '{schema:"bypass-grant",schema_version:1,task_id:$task,worktree:$wt,covers:$covers,
      authorized_by:"firstmate",approvals:"supervisor",expires_at:$exp}' > "$1"
}

iso_in() {  # <seconds from now, may be negative>
  local epoch=$(( $(date +%s) + $1 ))
  date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null ||
    date -u -r "$epoch" +%Y-%m-%dT%H:%M:%S.000Z
}

assert_not_launched() {  # <id> <context>
  assert_absent "$HOME_DIR/state/$1.meta" "$2: a refused lane published a task record"
  assert_absent "$HOME_DIR/data/$1/launch-brief.md" "$2: a refused lane rendered a launch brief"
  [ "$(row_field "$1" state)" = queued ] || fail "$2: the backlog item moved to $(row_field "$1" state)"
}

assert_held_naming() {  # <id> <context> <text>...
  local id=$1 context=$2 reason status summary
  shift 2
  [ "$(row_field "$id" held)" = yes ] || fail "$context: the backlog item was not held"
  [ "$(row_field "$id" hold_kind)" = external ] || fail "$context: hold kind was $(row_field "$id" hold_kind)"
  reason=$(row_field "$id" hold_reason)
  assert_contains "$reason" "task $id" "$context: the hold names the task"
  assert_contains "$reason" "owner=" "$context: the hold names its owner"
  assert_contains "$reason" "missing=" "$context: the hold names the missing check"
  assert_contains "$reason" "fm-tasks-axi.sh unhold $id" "$context: the hold gives the unhold command"
  assert_contains "$reason" "fm-spawn.sh $id" "$context: the hold gives the spawn command"
  status=$(tail -1 "$HOME_DIR/state/$id.status")
  [[ "$status" =~ ^blocked\ \[key=lane-preflight\]\ \[at=[0-9]+\]:\  ]] || fail "$context: missing keyed blocked event: $status"
  summary=${status#*: }
  assert_equals "$reason" "$summary" "$context: the supervisor receives the same named summary as the backlog"
  for text in "$@"; do
    assert_contains "$reason" "$text" "$context: the hold reason must name '$text'"
  done
}

# Run the emitted launch with a pane environment that carries contrary values
# and a probe in place of codex that reports the policy and -c overrides it started with.
emitted_policy() {
  cat > "$FAKEBIN_DIR/codex" <<'SH'
#!/bin/sh
printf 'policy=%s\n' "${AK_LIFECYCLE_POLICY-unset}"
for a in "$@"; do
  case "$a" in
    shell_environment_policy.set.AK_LIFECYCLE_POLICY=*) printf 'codex-set=%s\n' "$a" ;;
  esac
done
SH
  chmod +x "$FAKEBIN_DIR/codex"
  env -i HOME="$TMP_ROOT/pane-home" PATH="$FAKEBIN_DIR:$PATH" TERM=xterm TMUX=synthetic-pane \
    AK_LIFECYCLE_POLICY=pane-value FM_CODEX_BIN='' \
    /bin/sh -c "$(grep '^export ' "$CASE_DIR/pane.log")
$(cat "$CASE_DIR/launch.log")" 2>/dev/null | grep '^policy=' | head -1
}

emitted_codex_policy_override() {
  emitted_policy >/dev/null
  env -i HOME="$TMP_ROOT/pane-home" PATH="$FAKEBIN_DIR:$PATH" TERM=xterm TMUX=synthetic-pane \
    AK_LIFECYCLE_POLICY=pane-value FM_CODEX_BIN='' \
    /bin/sh -c "$(grep '^export ' "$CASE_DIR/pane.log")
$(cat "$CASE_DIR/launch.log")" 2>/dev/null | grep '^codex-set=' | head -1
}

# Reserve a copy for <id> by spawning it without a grant, then release the
# hold the refusal left so the next spawn is dispatchable.
reserve_and_release() {  # <id>
  local out rc=0
  out=$(spawn_ship "$CASE_DIR/unused" "$1") || rc=$?
  expect_code "$HELD_EXIT" "$rc" "reserving a copy for $1 should hold it: $out"
  release_hold "$1"
}

# --- cases ------------------------------------------------------------------

test_undeclared_project_launches_unchanged() {
  local out rc=0
  make_case undeclared lane-a lane-b
  out=$(spawn_ship "$(new_worktree lane-a)" lane-a) || rc=$?
  expect_code 0 "$rc" "an undeclared project should launch: $out"
  assert_present "$HOME_DIR/state/lane-a.meta" "an undeclared lane should publish its record"
  assert_absent "$HOME_DIR/state/lane-a.lane-reserve" "an undeclared lane must reserve nothing"
  assert_equals 0 "$(pool_slots)" "an undeclared lane must lease no pool copy"
  assert_no_grep "agent-kit grant" "$HOME_DIR/data/lane-a/launch-brief.md" "an undeclared lane's launch brief names no grant"
  assert_equals policy=unattended "$(emitted_policy)" "an undeclared lane keeps the unattended policy"

  declare_preflight "$(ak_line other-project)"
  rc=0
  out=$(spawn_ship "$(new_worktree lane-b)" lane-b) || rc=$?
  expect_code 0 "$rc" "a declaration for another project must not gate this one: $out"
  assert_equals 0 "$(pool_slots)" "another project's declaration must lease nothing here"
  pass "a project with no declaration line launches exactly as before"
}

test_missing_grant_reserves_one_copy_and_holds() {
  local out rc=0 copy claim
  make_case missing-grant lane-g
  declare_preflight "$(ak_line project)"
  out=$(spawn_ship "$CASE_DIR/unused" lane-g) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "a lane without its grant must be held: $out"
  assert_contains "$out" "blocked:" "the refusal prints one blocked line"
  assert_not_launched lane-g "missing grant"
  copy=$(reserved_copy lane-g)
  [ -n "$copy" ] || fail "the refusal must record the reserved copy"
  assert_equals "$POOL_DIR/1/project" "$copy" "the reservation is the one leased pool copy"
  assert_equals 1 "$(pool_slots)" "exactly one copy is leased"
  [ -z "$(git -C "$copy" status --porcelain --untracked-files=all)" ] || fail "the reserved copy must be clean"
  claim=$(cat "$POOL_DIR/1/.fm-slot-owner")
  assert_contains "$claim" "task=lane-g" "the reserved copy is claimed for the task"
  assert_held_naming lane-g "missing grant" "owner=supervisor" "missing=agent-kit grant" "$copy" "node $CASE_DIR/ak-gate.mjs bypass grant" "--out" "$HOME_DIR/data/lane-g/" "--mode no-mistakes --yolo off" "--ak-grant $HOME_DIR/data/lane-g/ak-grant.json" "fm-teardown.sh lane-g"

  rc=0
  out=$(spawn_ship "$CASE_DIR/unused" lane-g) || rc=$?
  expect_code 1 "$rc" "a spawn while the hold stands is not dispatchable: $out"
  assert_equals 1 "$(pool_slots)" "a refused held spawn leases nothing"

  release_hold lane-g
  rc=0
  out=$(spawn_ship "$CASE_DIR/unused" lane-g) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "a released lane still without a grant is held again: $out"
  assert_equals 1 "$(pool_slots)" "the second refusal reuses the reserved copy"
  assert_equals "$copy" "$(reserved_copy lane-g)" "the reservation names the same copy"
  pass "a missing grant reserves one clean claimed copy, holds the item with the grant command, and is reused"
}

test_valid_grant_launches_in_reserved_copy() {
  local out rc=0 copy grant
  make_case valid-grant lane-v
  declare_preflight "$(ak_line project)"
  reserve_and_release lane-v
  copy=$(reserved_copy lane-v)
  grant="$CASE_DIR/grants/lane-v.json"
  write_grant "$grant" lane-v "$copy" "$(iso_in 7200)"
  rc=0
  out=$(cd "$copy" && env -u NODE_OPTIONS node "$CASE_DIR/ak-gate.mjs" bypass check --grant "$grant" --task lane-v --project "$copy" 2>&1) || rc=$?
  expect_code 1 "$rc" "the gate fixture must refuse a detached copy without --run: $out"
  assert_contains "$out" "detached HEAD requires --run" "the fixture models the real gate's run resolution"
  rc=0
  # A launch that adopts the copy and then fails before its record exists (the
  # pane never reaches the copy) must keep the lease, claim and reservation the
  # grant depends on.
  printf '#!/bin/sh\nexit 127\n' > "$FAKEBIN_DIR/wt"
  chmod +x "$FAKEBIN_DIR/wt"
  out=$(FM_WORKTREE_ALLOCATOR=worktrunk spawn_ship "$CASE_DIR/unused" lane-v --ak-grant "$grant") || rc=$?
  [ "$rc" -ne 0 ] || fail "a launch whose pane never reaches the copy must fail: $out"
  assert_not_contains "$out" "Worktrunk" "the granted checkout is authoritative even during early failure"
  assert_absent "$HOME_DIR/state/lane-v.meta" "the failed launch published no record"
  assert_contains "$(status_own_open_decisions "$HOME_DIR/state/lane-v.status")" $'lane-preflight\tblocked\t' "a failed launch keeps its preflight blocker open"
  printf 'blocked [key=separate-check]: still pending\n' >> "$HOME_DIR/state/lane-v.status"
  assert_equals "$copy" "$(reserved_copy lane-v)" "a failed adopted launch keeps the reservation"
  assert_contains "$(cat "$POOL_DIR/1/.fm-slot-owner")" "task=lane-v" "a failed adopted launch keeps the claim"
  assert_not_contains "$(cat "$CASE_DIR/treehouse.log")" "return" "a failed adopted launch returns nothing to the pool"
  # The refused launch leaves its window for inspection; the operator closes it.
  : > "$FAKEBIN_DIR/.spawn-window"
  rc=0
  # The supervisor itself may carry unattended policy, ambient supervisor vars,
  # or NODE_OPTIONS; the pinned gate check must scrub all of them. Use a valid
  # NODE_OPTIONS flag so Node-based tasks-axi runs normally while write_stub_gate
  # verifies NODE_OPTIONS is unset before executing the pinned gate bundle.
  out=$(AK_LIFECYCLE_POLICY=unattended AK_LIFECYCLE_SUPERVISOR='' AK_LIFECYCLE_SUPERVISOR_DECLARATION='/stale' \
    FM_WORKTREE_ALLOCATOR=worktrunk NODE_OPTIONS='--no-deprecation' \
    spawn_ship "$copy" lane-v --ak-grant "$grant") || rc=$?
  expect_code 0 "$rc" "a lane with a valid grant must launch from a supervisor under the unattended policy: $out"
  assert_not_contains "$(status_own_open_decisions "$HOME_DIR/state/lane-v.status")" $'lane-preflight\t' "successful dispatch closes its preflight blocker"
  assert_contains "$(status_own_open_decisions "$HOME_DIR/state/lane-v.status")" $'separate-check\tblocked\t' "successful dispatch preserves unrelated blockers"
  assert_contains "$(tail -1 "$HOME_DIR/state/lane-v.status")" 'resolved [key=lane-preflight]' "successful dispatch appends the matching resolution event"
  assert_equals "worktree=$copy" "$(grep '^worktree=' "$HOME_DIR/state/lane-v.meta")" \
    "the lane launches in the reserved copy"
  assert_grep "$grant" "$HOME_DIR/data/lane-v/launch-brief.md" "a granted lane's launch brief names its grant file"
  assert_absent "$HOME_DIR/state/lane-v.lane-reserve" "a launched lane consumes its reservation"
  assert_equals "ak_grant=$grant" "$(grep '^ak_grant=' "$HOME_DIR/state/lane-v.meta")" \
    "the task record keeps the grant so a relaunch stays under it"
  assert_equals "ak_gate_sha256=$(gate_sha256 "$CASE_DIR/ak-gate.mjs")" "$(grep '^ak_gate_sha256=' "$HOME_DIR/state/lane-v.meta")" \
    "the task record keeps the verified gate digest"
  assert_equals "ak_adapter=$FIXTURE_ADAPTER" "$(grep '^ak_adapter=' "$HOME_DIR/state/lane-v.meta")" \
    "the task record keeps the pinned adapter identity"
  assert_absent "$HOME_DIR/projects/.firstmate-worktrunk" "adopting a granted copy creates no Worktrunk reservation"
  assert_not_contains "$(cat "$HOME_DIR/state/lane-v.meta")" "worktree_allocator=worktrunk" "the grant stays Treehouse-owned"
  assert_equals 1 "$(pool_slots)" "adopting the reserved copy leases no other"
  assert_not_contains "$(cat "$CASE_DIR/gate.log")" "--phase" "the preflight must not record a phase use for the worker"
  assert_contains "$(cat "$CASE_DIR/gate.log")" "--run lane-preflight-lane-v" "the preflight supplies an explicit run identifier"
  assert_contains "$(cat "$CASE_DIR/gate.log")" "cwd=$copy" "the gate check runs from the reserved copy"
  assert_equals policy= "$(emitted_policy)" "a granted lane starts with the lifecycle policy exported empty, so the grant is its authority"
  assert_equals 'codex-set=shell_environment_policy.set.AK_LIFECYCLE_POLICY=""' "$(emitted_codex_policy_override)" \
    "a granted Codex lane pins empty AK_LIFECYCLE_POLICY in tool-shell overrides"
  pass "a valid grant launches the lane in its reserved copy with the grant named and no unattended policy"
}

test_grant_failures_hold_and_launch_nothing() {
  local variant id copy grant out rc reason_text
  make_case grant-failures
  declare_preflight "$(ak_line project)"
  for variant in unreadable bad-expiry other-task other-worktree no-worktree no-phase expired margin gate-refuses dirty claimed control-chars not-a-slot; do
    id="lane-$variant"
    add_task "$id"
    reserve_and_release "$id"
    copy=$(reserved_copy "$id")
    grant="$CASE_DIR/grants/$id.json"
    write_grant "$grant" "$id" "$copy" "$(iso_in 7200)"
    unset FM_FAKE_GATE_REFUSE
    case "$variant" in
      unreadable) rm "$grant"; reason_text="readable agent-kit grant" ;;
      bad-expiry) write_grant "$grant" "$id" "$copy" invalid; reason_text="grant expiry" ;;
      other-task) write_grant "$grant" someone-else "$copy" "$(iso_in 7200)"; reason_text="grant task binding" ;;
      other-worktree) write_grant "$grant" "$id" "$CASE_DIR/elsewhere" "$(iso_in 7200)"; reason_text="grant worktree binding" ;;
      no-worktree) write_grant "$grant" "$id" "" "$(iso_in 7200)"; reason_text="grant worktree binding" ;;
      no-phase) write_grant "$grant" "$id" "$copy" "$(iso_in 7200)" '["super-bound"]'; reason_text="grant super-align coverage" ;;
      expired) write_grant "$grant" "$id" "$copy" "$(iso_in -60)"; reason_text="grant expiry margin" ;;
      margin) write_grant "$grant" "$id" "$copy" "$(iso_in 600)"; reason_text="grant expiry margin" ;;
      gate-refuses) export FM_FAKE_GATE_REFUSE=1; reason_text="agent-kit bypass check" ;;
      dirty) : > "$copy/stray.txt"; reason_text="clean reservation" ;;
      claimed) printf 'task=intruder\nhome=%s\n' "$HOME_DIR" > "$(dirname "$copy")/.fm-slot-owner"; reason_text="reservation ownership" ;;
      control-chars) grant="$CASE_DIR/grants/bad"$'\n'"name.json"; reason_text="plain agent-kit grant path" ;;
      not-a-slot) rm -f "$POOL_DIR/treehouse-state.json"; reason_text="pool slot membership" ;;
    esac
    rc=0
    out=$(spawn_ship "$copy" "$id" --ak-grant "$grant") || rc=$?
    unset FM_FAKE_GATE_REFUSE
    expect_code "$HELD_EXIT" "$rc" "$variant: the lane must be held: $out"
    assert_not_launched "$id" "$variant"
    assert_held_naming "$id" "$variant" "owner=supervisor" "$reason_text" "--ak-grant $HOME_DIR/data/$id/ak-grant.json"
    assert_present "$HOME_DIR/state/$id.lane-reserve" "$variant: an ak-grant lane keeps its reservation"
  done
  pass "every unmet grant condition holds the lane, names the check, and keeps the reservation"
}

test_access_probe_failures() {
  local out rc=0 reason
  make_case probes lane-p lane-r lane-k lane-ok
  declare_preflight \
    "project tool creds sh -c 'echo SECRET-TOKEN-123 >&2; exit 3'" \
    'project tool slow sleep 5'
  out=$(FM_LANE_PROBE_TIMEOUT=1 spawn_ship "$CASE_DIR/unused" lane-p) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "failing probes must hold the lane: $out"
  assert_not_launched lane-p "failing probes"
  assert_held_naming lane-p "failing probes" "owner=captain" "tool creds failed" "tool slow timed out"
  reason=$(row_field lane-p hold_reason)
  assert_not_contains "$reason$out$(cat "$HOME_DIR/state/lane-p.status")" "SECRET-TOKEN-123" "probe output must never reach the hold reason or the blocked line"
  assert_not_contains "$reason$(cat "$HOME_DIR/state/lane-p.status")" "echo" "probe command text must never reach the hold reason"
  assert_equals 0 "$(pool_slots)" "a project without ak-grant never reserves a copy"

  git -C "$PROJ_DIR" config "url.$(git -C "$PROJ_DIR" config --get remote.origin.url).insteadOf" https://github.com/acme/widget.git
  git -C "$PROJ_DIR" remote set-url origin https://github.com/acme/widget.git
  declare_preflight 'project tool ok true'
  rc=0
  out=$(GH_HOST=git.example.com FM_FAKE_GH_PUSH=false spawn_ship "$CASE_DIR/unused" lane-r) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "a GitHub ship without push permission must be held: $out"
  assert_held_naming lane-r "push denied" "owner=captain" "repository push permission"
  assert_contains "$(cat "$CASE_DIR/gh.log")" "api repos/acme/widget" "the permission read names the origin repository"
  assert_contains "$(cat "$CASE_DIR/gh.log")" "--hostname github.com" "no-mistakes permission reads override the ambient Enterprise host"
  add_task lane-r2
  rc=0
  out=$(FM_FAKE_GH_RC=1 spawn_ship "$CASE_DIR/unused" lane-r2) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "a GitHub permission read that fails must hold the lane: $out"
  assert_held_naming lane-r2 "push read fails" "owner=captain" "repository push permission"
  rc=0
  out=$(GH_HOST=git.example.com spawn_ship "$(new_worktree lane-ok)" lane-ok) || rc=$?
  expect_code 0 "$rc" "a GitHub ship with push permission and passing probes launches: $out"

  : > "$CASE_DIR/gh.log"
  add_task lane-local
  rc=0
  out=$(FM_FAKE_GH_PUSH=false run_spawn "$(new_worktree lane-local)" lane-local "$PROJ_DIR" --mode local-only --yolo off) || rc=$?
  expect_code 0 "$rc" "a local-only ship needs no push permission: $out"
  assert_present "$HOME_DIR/state/lane-local.meta" "a local-only ship launches"
  assert_not_contains "$(cat "$CASE_DIR/gh.log")" "api repos/" "local-only performs no push read"

  : > "$CASE_DIR/gh.log"
  add_task lane-direct
  rc=0
  out=$(GH_HOST=git.example.com FM_FAKE_GH_PUSH=false run_spawn "$CASE_DIR/unused" lane-direct "$PROJ_DIR" --mode direct-PR --yolo off) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "a direct-PR ship still requires push permission: $out"
  assert_held_naming lane-direct "direct-PR push denied" "owner=captain" "repository push permission" "--mode direct-PR"
  assert_contains "$(cat "$CASE_DIR/gh.log")" "--hostname github.com" "direct-PR permission reads override the ambient Enterprise host"

  : > "$CASE_DIR/gh.log"
  add_task lane-s
  rc=0
  out=$(FM_FAKE_GH_PUSH=false run_spawn "$(new_worktree lane-s)" lane-s "$PROJ_DIR" --scout) || rc=$?
  expect_code 0 "$rc" "a scout needs no push permission: $out"
  assert_not_contains "$(cat "$CASE_DIR/gh.log")" "api repos/" "a scout reads no push permission"

  add_task lane-x
  rc=0
  out=$(spawn_ship "$CASE_DIR/unused" lane-x --ak-grant "$CASE_DIR/grants/none.json") || rc=$?
  expect_code 1 "$rc" "--ak-grant for a project that declares no ak-grant must refuse: $out"
  assert_contains "$out" "declares no ak-grant" "the refusal says the grant has nothing to gate"
  [ "$(row_field lane-x held)" = no ] || fail "a refused --ak-grant must hold nothing"
  rc=0
  out=$(run_spawn "$CASE_DIR/unused" "lane-x=$PROJ_DIR" --mode no-mistakes --yolo off --ak-grant "$CASE_DIR/grants/none.json") || rc=$?
  expect_code 1 "$rc" "a batch spawn must refuse --ak-grant rather than drop it: $out"
  assert_contains "$out" "single task" "the batch refusal names the single-task rule"

  declare_preflight "$(ak_line project)" 'project tool creds false'
  rc=0
  out=$(spawn_ship "$CASE_DIR/unused" lane-k) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "a grant-requiring lane with a failing probe is held: $out"
  assert_held_naming lane-k "grant and probe" "agent-kit grant" "tool creds"
  assert_present "$HOME_DIR/state/lane-k.lane-reserve" "an ak-grant project keeps its reservation when a probe fails"
  pass "failing access checks report owners and resume commands; local-only and scouts skip push reads"
}

test_declared_margin_applies() {
  local out rc=0 copy grant
  make_case margin lane-pm
  declare_preflight "$(ak_line project margin=5)"
  reserve_and_release lane-pm
  copy=$(reserved_copy lane-pm)
  grant="$CASE_DIR/grants/lane-pm.json"
  write_grant "$grant" lane-pm "$copy" "$(iso_in 600)" '["super-align"]'
  out=$(spawn_ship "$copy" lane-pm --ak-grant "$grant") || rc=$?
  expect_code 0 "$rc" "a grant covering super-align beyond the declared margin launches: $out"
  pass "a declared expiry margin applies to the fixed entry phase"
}

test_hold_write_failure_still_notifies() {
  local out rc=0 real_tasks summary status
  make_case hold-write lane-h
  declare_preflight 'project tool creds false'
  real_tasks=$(command -v tasks-axi)
  # shellcheck disable=SC2016 # Expand the positional parameters in the generated script.
  printf '#!/usr/bin/env bash\n[ "${1:-}" != hold ] || exit 1\nexec %q "$@"\n' "$real_tasks" > "$FAKEBIN_DIR/tasks-axi"
  chmod +x "$FAKEBIN_DIR/tasks-axi"
  out=$(spawn_ship "$CASE_DIR/unused" lane-h) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "a failed hold must still refuse dispatch: $out"
  assert_not_launched lane-h "failed hold"
  assert_equals no "$(row_field lane-h held)" "the item cannot falsely be reported held"
  status=$(tail -1 "$HOME_DIR/state/lane-h.status")
  [[ "$status" =~ ^blocked\ \[key=lane-preflight\]\ \[at=[0-9]+\]:\  ]] || fail "failed hold: missing keyed blocked event: $status"
  summary=${status#*: }
  assert_contains "$summary" "task lane-h" "the event names the item"
  assert_contains "$summary" "owner=captain; missing=tool creds" "the event names the access owner and missing piece"
  assert_contains "$summary" "owner=supervisor; missing=backlog hold" "the event names the hold repair owner"
  assert_contains "$summary" "NOT held" "the event discloses the failed hold"
  assert_contains "$summary" "fm-tasks-axi.sh unhold lane-h" "the event preserves the unhold command"
  assert_contains "$summary" "fm-spawn.sh lane-h" "the event preserves the spawn command"
  assert_contains "$out" "$summary" "stderr and supervisor event carry the same summary"
  pass "a failed backlog hold still immediately reports the named blocker and resume commands"
}

test_encoded_hold_and_tool_only_resume() {
  local out rc=0 override='use codex (investigation)' quoted raw
  make_case encoded-hold lane-e
  declare_preflight 'project tool creds false'
  out=$(spawn_ship "$CASE_DIR/unused" lane-e --dispatch-override "$override") || rc=$?
  expect_code "$HELD_EXIT" "$rc" "a resume command containing parentheses must still hold the item: $out"
  printf -v quoted '%q' "$override"
  assert_held_naming lane-e "encoded resume command" "--dispatch-override $quoted"
  raw=$(tasks-axi show lane-e --file "$HOME_DIR/data/backlog.md" |
    sed -n 's/^  hold_reason: *//p' | jq -Rr '. as $raw | try fromjson catch $raw')
  assert_contains "$raw" 'fm-hold-v1:' "the backlog consumer reads an encoded stored reason"
  assert_contains "$(status_own_open_decisions "$HOME_DIR/state/lane-e.status")" $'lane-preflight\tblocked\t' "a tool-only refusal opens a blocker"
  release_hold lane-e
  declare_preflight 'project tool creds true'
  rc=0
  out=$(spawn_ship "$(new_worktree lane-e)" lane-e --dispatch-override "$override") || rc=$?
  expect_code 0 "$rc" "a repaired tool-only lane must dispatch: $out"
  assert_equals '' "$(status_own_open_decisions "$HOME_DIR/state/lane-e.status")" "successful tool-only dispatch closes its blocker"
  pass "encoded holds preserve parentheses and successful tool-only dispatch closes the blocker"
}

test_resume_preserves_configuration_override() {
  local out rc=0 alternate retry pane
  make_case config-override lane-c
  alternate="$CASE_DIR/alternate-config"
  mv "$HOME_DIR/config" "$alternate"
  mkdir -p "$HOME_DIR/config"
  printf 'project tool creds false\n' > "$alternate/lane-preflight"
  pane=$(new_worktree lane-c)
  out=$(env PATH="$FAKEBIN_DIR:$PATH" HOME="$HOME_DIR/user-home" FM_HOME="$HOME_DIR" \
    FM_CONFIG_OVERRIDE="$alternate" FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$pane" TMUX=fake,1,0 \
    "$ROOT/bin/fm-spawn.sh" lane-c "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "the alternate configuration's failed probe must hold the lane: $out"
  assert_held_naming lane-c "alternate config" "FM_CONFIG_OVERRIDE=$alternate"
  retry=$(row_field lane-c hold_reason)
  retry=${retry##* resume: }
  rc=0
  out=$(env -i PATH="$FAKEBIN_DIR:$PATH" HOME="$HOME_DIR/user-home" \
    FM_GATE_REFUSE_BYPASS=1 FM_TEST_SEAM=1 FM_SPAWN_NO_GUARD=1 FM_DISK_ALARM_VOLUME=/nonexistent/fm-test-disk-alarm-volume \
    FM_FAKE_PANE_PATH="$pane" TMUX=fake,1,0 bash -c "$retry" 2>&1) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "a fresh-shell replay must use the same failed probe: $out"
  assert_held_naming lane-c "replayed config" "missing=tool creds" "FM_CONFIG_OVERRIDE=$alternate"
  assert_not_launched lane-c "replayed config"
  pass "a fresh-shell resume retains the effective configuration and its required checks"
}

test_unreadable_backlog_refuses_before_reserving() {
  local out rc
  make_case unreadable-backlog lane-u
  declare_preflight "$(ak_line project)"
  chmod 000 "$HOME_DIR/data/backlog.md"
  rc=0
  out=$(spawn_ship "$CASE_DIR/unused" lane-u) || rc=$?
  chmod 644 "$HOME_DIR/data/backlog.md"
  expect_code 1 "$rc" "an unreadable backlog must refuse the lane, not skip its preflight: $out"
  assert_equals 0 "$(pool_slots)" "an unreadable backlog reserves nothing"
  assert_absent "$HOME_DIR/state/lane-u.meta" "an unreadable backlog launches nothing"
  pass "a backlog that cannot be read refuses the spawn before any check or reservation"
}

# A relaunch replaces the worker of a lane already admitted: it must not run
# the preflight again (a now-failing probe holds nothing) and must keep the
# lane under its grant. The tmux stub models just enough pane lifecycle for
# bin/fm-control.sh relaunch: the pane's shell is a real process whose name the
# pane reports once the old agent exits.
test_relaunch_keeps_the_grant_and_skips_the_preflight() {
  local dir home proj wt id=relaunch-g grant out rc launch policy
  dir="$TMP_ROOT/relaunch"
  home="$dir/home"
  proj="$dir/project"
  wt="$dir/wt"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$dir/fake" "$dir/fakebin" "$dir/user-home" "$dir/grants"
  touch "$home/state/.last-watcher-beat"
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    payload=${1:-}
    case "$payload" in C-u|Enter) rm -f "$D/relaunch-probe" ;; esac
    if [ "$literal" = 1 ]; then
      printf '%s\n' "$payload" > "$D/relaunch-probe"
      case "$payload" in
        ". '"*"'")
          staged=${payload#". '"}
          staged=${staged%"'"}
          [ ! -f "$staged" ] || { payload=$(cat "$staged"); printf '%s\n' "$payload" > "$D/launch"; }
          ;;
      esac
      case "$payload" in
        /exit|/quit) cat "$D/shell" > "$D/command" ;;
        *'encode launch-brief'*) printf 'codex' > "$D/command" ;;
      esac
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *cursor_x*) printf '7\n'; exit 0 ;;
        *pane_pid*) cat "$D/pane_pid"; printf '\n'; exit 0 ;;
        *pane_current_command*) cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*) cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    if [ -f "$D/relaunch-probe" ]; then cat "$D/relaunch-probe"; exit 0; fi
    end=
    while [ $# -gt 0 ]; do
      case "$1" in
        -E) end=${2:-}; shift 2 ;;
        *) shift ;;
      esac
    done
    case "$end" in
      ''|*[!0-9]*) ;;
      *) printf '%s\n' '% '; exit 0 ;;
    esac
    printf '╭────╮\n│    │\n╰────╯\n'; exit 0 ;;
  list-windows) [ -f "$D/windows" ] && cat "$D/windows"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$dir/fakebin/tmux"
  cat > "$dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
case "$*" in
  '-p 4242426 -o comm=') printf -- '-zsh\n' ;;
  '-ww -p 4242426 -o args=') printf -- '-zsh\n' ;;
  '-p 4242426 -o pgid=') printf '4242426\n' ;;
  '-p 4242426 -o stat=') printf 'Ss\n' ;;
  '-p 4242426 -o tpgid=') printf '4242426\n' ;;
  *) exec /bin/ps "$@" ;;
esac
SH
  chmod +x "$dir/fakebin/ps"
  cat > "$dir/fakebin/pgrep" <<'SH'
#!/usr/bin/env bash
case "$*" in '-g 4242426') printf '4242426\n' ;; *) exec /usr/bin/pgrep "$@" ;; esac
SH
  chmod +x "$dir/fakebin/pgrep"
  cat > "$dir/fakebin/bashenv" <<'SH'
kill() {
  if [ "${1:-}" = -INT ] && [ "${2:-}" = 4242426 ]; then
    [ -z "${FM_FAKE_DIR:-}" ] || rm -f "$FM_FAKE_DIR/relaunch-probe"
    return 0
  fi
  builtin kill "$@"
}
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/fakebin/sleep"
  chmod +x "$dir/fakebin/sleep"
  fm_fake_exit0 "$dir/fakebin" gh gh-axi no-mistakes treehouse
  ln -s "$NODE_EXECUTABLE" "$dir/fakebin/node"
  fm_git_worktree "$proj" "$wt" wt-relaunch
  fm_test_spawn_brief "$home" "$id"
  printf '%s\n' 'project ak-grant' 'project tool never false' > "$home/config/lane-preflight"
  grant="$dir/grants/$id.json"
  write_grant "$grant" "$id" "$wt" "$(iso_in 7200)"
  printf '4242426' > "$dir/fake/pane_pid"
  printf 'zsh' > "$dir/fake/shell"
  printf 'codex' > "$dir/fake/command"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$wt" > "$dir/fake/cwd"
  {
    echo "window=fmses:fm-$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=codex"
    echo "kind=ship"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "tasktmp=$dir/tasktmp"
    echo "ak_grant=$grant"
    echo "ak_gate=$dir/pinned-gate.mjs"
    echo "ak_gate_sha256=$(printf '%064d' 0)"
    echo "ak_adapter=$FIXTURE_ADAPTER"
    echo "model=default"
    echo "effort=default"
  } > "$home/state/$id.meta"
  rc=0
  out=$(env PATH="$dir/fakebin:$PATH" BASH_ENV="$dir/fakebin/bashenv" FM_HOME="$home" FM_FAKE_DIR="$dir/fake" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' XDG_STATE_HOME='' FM_SPAWN_NO_GUARD=1 \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    "$ROOT/bin/fm-control.sh" "$id" relaunch --note 'replacement continues the same task' 2>&1) || rc=$?
  expect_code 0 "$rc" "a relaunch of a granted lane must succeed without re-running the preflight: $out"
  assert_not_contains "$out" "blocked:" "a relaunch never holds its lane on a preflight check"
  assert_absent "$home/state/$id.lane-reserve" "a relaunch reserves no copy"
  [ -s "$dir/fake/launch" ] || fail "the relaunch sent no replacement launch command"
  assert_grep "$grant" "$home/data/$id/launch-brief.md" "a relaunched granted lane's launch brief still names its grant file"
  assert_equals "ak_grant=$grant" "$(grep '^ak_grant=' "$home/state/$id.meta")" "the republished record keeps the grant"
  assert_equals "ak_adapter=$FIXTURE_ADAPTER" "$(grep '^ak_adapter=' "$home/state/$id.meta")" "the republished record keeps the pinned adapter identity"
  assert_grep "$dir/pinned-gate.mjs" "$home/data/$id/launch-brief.md" "a relaunched granted lane's launch brief names its pinned gate"
  cat > "$dir/fakebin/codex" <<'SH'
#!/bin/sh
printf 'policy=%s\n' "${AK_LIFECYCLE_POLICY-unset}"
for a in "$@"; do
  case "$a" in
    shell_environment_policy.set.AK_LIFECYCLE_POLICY=*) printf 'codex-set=%s\n' "$a" ;;
  esac
done
SH
  chmod +x "$dir/fakebin/codex"
  launch=$(cat "$dir/fake/launch")
  out=$(env -i HOME="$TMP_ROOT/pane-home" PATH="$dir/fakebin:$PATH" TERM=xterm TMUX=synthetic-pane \
    AK_LIFECYCLE_POLICY=pane-value FM_CODEX_BIN='' /bin/sh -c "$launch" 2>/dev/null)
  policy=$(printf '%s\n' "$out" | grep '^policy=' | head -1)
  assert_equals policy= "$policy" "a relaunched granted lane starts with the lifecycle policy exported empty"
  assert_contains "$out" 'codex-set=shell_environment_policy.set.AK_LIFECYCLE_POLICY=""' \
    "a relaunched granted Codex lane pins empty AK_LIFECYCLE_POLICY in tool-shell overrides"
  pass "a relaunch keeps the lane under its grant and never re-runs the preflight"
}

test_unsupported_runtime_is_named() {
  local out rc backend
  make_case runtime
  declare_preflight "$(ak_line project)"
  # Orca and T3 Code launches need their own services, so this case calls the
  # library seam fm-spawn calls, with the backend the spawn resolved.
  for backend in t3code orca tmux; do
    add_task "lane-$backend"
    rc=0
    out=$(FM_HOME="$HOME_DIR" PATH="$FAKEBIN_DIR:$PATH" FM_FAKE_POOL='' \
      bash -c '. "$1/bin/fm-lane-preflight-lib.sh"; fm_lane_preflight "$2" "$3" ship "$4" "" "$5" "$6" "$7" "$8" no-mistakes "bin/fm-spawn.sh $2 $3 --mode no-mistakes --yolo off --backend $4"' _ \
      "$ROOT" "lane-$backend" "$PROJ_DIR" "$backend" "$HOME_DIR" "$HOME_DIR/config" "$HOME_DIR/state" "$HOME_DIR/data" 2>&1) || rc=$?
    expect_code "$HELD_EXIT" "$rc" "an ak-grant project on $backend must be held: $out"
    if [ "$backend" = tmux ]; then
      assert_held_naming "lane-$backend" "$backend" "owner=supervisor" "missing=pool reservation" "--backend $backend"
    else
      assert_held_naming "lane-$backend" "$backend" "owner=supervisor" "missing=pool-backed runtime" "--backend $backend"
    fi
  done
  assert_equals 0 "$(pool_slots)" "an unsupported runtime reserves nothing"
  pass "a grant-requiring project on a runtime without copy adoption is held with that reason"
}

test_secondmate_spawn_skips_the_preflight() {
  local out rc=0 sm
  make_case secondmate
  sm="$CASE_DIR/mate"
  mkdir -p "$sm/bin" "$sm/data"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf '%s\n' sm-lane > "$sm/.fm-secondmate-home"
  printf 'charter\n' > "$sm/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
  git -C "$sm" init -q -b main
  declare_preflight "$(ak_line mate)" 'mate tool never false'
  out=$(run_spawn "$sm" sm-lane "$sm" --secondmate) || rc=$?
  expect_code 0 "$rc" "a secondmate spawn must not run the lane preflight: $out"
  assert_equals 0 "$(pool_slots)" "a secondmate spawn reserves nothing"
  pass "a secondmate spawn never runs the lane preflight"
}

test_malformed_declaration_refuses() {
  local line out rc
  make_case malformed lane-m
  local pinned
  pinned="$(ak_line project)"
  for line in "$pinned margin=soon" 'project teleport' 'project tool' "$pinned phase=build" "$pinned phase=super-bound" \
    'project ak-grant' "project ak-grant sha256=$(gate_sha256 "$CASE_DIR/ak-gate.mjs") adapter=$FIXTURE_ADAPTER" \
    "project ak-grant gate=$CASE_DIR/ak-gate.mjs adapter=$FIXTURE_ADAPTER" \
    "project ak-grant gate=$CASE_DIR/ak-gate.mjs sha256=$(gate_sha256 "$CASE_DIR/ak-gate.mjs")" \
    "project ak-grant gate=ak-gate.mjs sha256=$(gate_sha256 "$CASE_DIR/ak-gate.mjs") adapter=$FIXTURE_ADAPTER" \
    "project ak-grant gate=$CASE_DIR/ak-gate.mjs sha256=abc adapter=$FIXTURE_ADAPTER"; do
    declare_preflight "$line"
    rc=0
    out=$(spawn_ship "$CASE_DIR/unused" lane-m) || rc=$?
    expect_code 1 "$rc" "malformed '$line' must refuse: $out"
    assert_contains "$out" "lane-preflight" "the refusal names the declaration"
    [ "$(row_field lane-m held)" = no ] || fail "malformed '$line' must hold nothing"
    assert_equals 0 "$(pool_slots)" "malformed '$line' must lease nothing"
  done
  pass "a malformed or unpinned declaration refuses with exit 1 and holds nothing"
}

test_unpinned_gate_bundle_holds() {
  local out rc copy grant variant pinned
  make_case gate-pin
  pinned="$(ak_line project)"
  for variant in changed missing; do
    add_task "lane-$variant"
    declare_preflight "$pinned"
    reserve_and_release "lane-$variant"
    copy=$(reserved_copy "lane-$variant")
    grant="$CASE_DIR/grants/lane-$variant.json"
    write_grant "$grant" "lane-$variant" "$copy" "$(iso_in 7200)"
    case "$variant" in
      changed) printf '// another bundle\n' >> "$CASE_DIR/ak-gate.mjs" ;;
      missing) rm -f "$CASE_DIR/ak-gate.mjs" ;;
    esac
    : > "$CASE_DIR/gate.log"
    rc=0
    out=$(spawn_ship "$copy" "lane-$variant" --ak-grant "$grant") || rc=$?
    expect_code "$HELD_EXIT" "$rc" "$variant: a gate that is not the pinned bundle must hold the lane: $out"
    assert_not_launched "lane-$variant" "$variant gate"
    assert_held_naming "lane-$variant" "$variant gate" "owner=supervisor" "missing=pinned agent-kit gate $FIXTURE_ADAPTER"
    assert_not_contains "$(row_field "lane-$variant" hold_reason)" "bypass grant" "$variant: the hold never names an unverified gate for issuing grants"
    assert_equals '' "$(cat "$CASE_DIR/gate.log")" "$variant: an unverified gate is never run"
    write_stub_gate "$CASE_DIR/ak-gate.mjs"
  done
  pass "a gate bundle whose digest is not the pinned one holds the lane without running it"
}

test_dropped_held_lane_releases_its_copy() {
  local out rc=0 copy reason drop
  make_case drop lane-d lane-dd lane-du
  declare_preflight "$(ak_line project)"
  out=$(spawn_ship "$CASE_DIR/unused" lane-d) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "a lane without its grant must be held: $out"
  copy=$(reserved_copy lane-d)
  reason=$(row_field lane-d hold_reason)
  drop=${reason#*release the reserved copy: }
  drop=${drop%%;*}
  rc=0
  out=$(env PATH="$FAKEBIN_DIR:$PATH" HOME="$HOME_DIR/user-home" FM_GATE_REFUSE_BYPASS=1 FM_TEST_SEAM=1 \
    FM_FAKE_TREEHOUSE_LOG="$CASE_DIR/treehouse.log" bash -c "$drop" 2>&1) || rc=$?
  expect_code 0 "$rc" "the hold's release command must release the dropped lane: $out"
  assert_contains "$(cat "$CASE_DIR/treehouse.log")" "treehouse return $copy --if-lease-holder lane-d --force" "the lease is returned to the pool"
  assert_absent "$POOL_DIR/1/.fm-slot-owner" "the slot claim is released"
  assert_absent "$HOME_DIR/state/lane-d.lane-reserve" "the reservation record is removed"

  rc=0
  out=$(spawn_ship "$CASE_DIR/unused" lane-dd) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "a second lane is held: $out"
  copy=$(reserved_copy lane-dd)
  : > "$copy/work.txt"
  rc=0
  out=$(env PATH="$FAKEBIN_DIR:$PATH" HOME="$HOME_DIR/user-home" FM_HOME="$HOME_DIR" FM_GATE_REFUSE_BYPASS=1 FM_TEST_SEAM=1 \
    FM_FAKE_TREEHOUSE_LOG="$CASE_DIR/treehouse.log" "$ROOT/bin/fm-teardown.sh" lane-dd 2>&1) || rc=$?
  expect_code 1 "$rc" "a dirty reserved copy must not be released: $out"
  assert_present "$HOME_DIR/state/lane-dd.lane-reserve" "a refused release keeps the reservation"
  assert_contains "$(cat "$(dirname "$copy")/.fm-slot-owner")" "task=lane-dd" "a refused release keeps the claim"
  assert_not_contains "$(cat "$CASE_DIR/treehouse.log")" "return $copy" "a dirty copy is never returned"

  rc=0
  out=$(spawn_ship "$CASE_DIR/unused" lane-du) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "a third lane is held: $out"
  copy=$(reserved_copy lane-du)
  printf 'unpublished\n' > "$copy/work.txt"
  git -C "$copy" add work.txt
  git -C "$copy" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm 'Unpublished work'
  rc=0
  out=$(env PATH="$FAKEBIN_DIR:$PATH" HOME="$HOME_DIR/user-home" FM_HOME="$HOME_DIR" FM_GATE_REFUSE_BYPASS=1 FM_TEST_SEAM=1 \
    FM_FAKE_TREEHOUSE_LOG="$CASE_DIR/treehouse.log" "$ROOT/bin/fm-teardown.sh" lane-du 2>&1) || rc=$?
  expect_code 1 "$rc" "a clean copy with an unpushed commit must not be returned: $out"
  assert_present "$HOME_DIR/state/lane-du.lane-reserve" "the unpushed commit keeps its reservation"
  assert_contains "$(cat "$(dirname "$copy")/.fm-slot-owner")" "task=lane-du" "the unpushed commit keeps its claim"
  assert_not_contains "$(cat "$CASE_DIR/treehouse.log")" "return $copy" "an unpushed commit is never returned"
  pass "teardown returns a pristine held copy and preserves dirty or committed work"
}

test_gate_changed_during_reservation_is_refused() {
  local out rc=0 grant
  make_case gate-swap lane-swap lane-swap-nogrant
  declare_preflight "$(ak_line project)"
  grant="$CASE_DIR/grants/lane-swap.json"
  write_grant "$grant" lane-swap "$POOL_DIR/1/project" "$(iso_in 7200)"
  out=$(FM_FAKE_GATE_REPLACE_ON_GET="$CASE_DIR/ak-gate.mjs" spawn_ship "$CASE_DIR/unused" lane-swap --ak-grant "$grant") || rc=$?
  expect_code "$HELD_EXIT" "$rc" "a gate changed during reservation must hold the lane: $out"
  assert_held_naming lane-swap "gate changed during reservation" "missing=pinned agent-kit gate"
  assert_not_contains "$(row_field lane-swap hold_reason)" "bypass grant" "a gate changed during reservation must never be named in a bypass grant command"
  assert_not_launched lane-swap "a changed gate"
  assert_equals '' "$(cat "$CASE_DIR/gate.log")" "a changed gate is never executed"

  # Also when no --ak-grant was supplied, a gate tampered during reservation must
  # not be named in the hold's grant command.
  write_stub_gate "$CASE_DIR/ak-gate.mjs"
  declare_preflight "$(ak_line project)"
  rc=0
  out=$(FM_FAKE_GATE_REPLACE_ON_GET="$CASE_DIR/ak-gate.mjs" spawn_ship "$CASE_DIR/unused" lane-swap-nogrant) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "a gate changed during reservation without a grant must hold: $out"
  assert_held_naming lane-swap-nogrant "gate changed during no-grant reservation" "missing=pinned agent-kit gate"
  assert_not_contains "$(row_field lane-swap-nogrant hold_reason)" "bypass grant" "a tampered gate is never named in a no-grant hold command"
  pass "the gate executed or named after reservation must still match the configured digest"
}

test_round1_security_and_portability_hardening() {
  local out rc copy grant snap_tmp left_snaps claude_launch
  make_case r1-hardening lane-exit2 lane-claude lane-lock lane-grant-edge lane-push-edge
  declare_preflight "$(ak_line project)"

  # 1. ak-gate.mjs exit code 2 must NOT be misclassified as a pinned-gate mismatch,
  #    and fm_lane_run_pinned_gate must clean up its snapshot temp directory.
  reserve_and_release lane-exit2
  copy=$(reserved_copy lane-exit2)
  grant="$CASE_DIR/grants/lane-exit2.json"
  write_grant "$grant" lane-exit2 "$copy" "$(iso_in 7200)"
  snap_tmp="$CASE_DIR/snap-tmp"
  mkdir -p "$snap_tmp"
  rc=0
  out=$(TMPDIR="$snap_tmp" FM_FAKE_GATE_EXIT2=1 spawn_ship "$copy" lane-exit2 --ak-grant "$grant") || rc=$?
  expect_code "$HELD_EXIT" "$rc" "gate exit 2 must hold the lane: $out"
  assert_held_naming lane-exit2 "gate exit 2" "missing=agent-kit bypass check"
  assert_not_contains "$(row_field lane-exit2 hold_reason)" "missing=pinned agent-kit gate" "gate exit 2 must not masquerade as a digest mismatch"
  left_snaps=$(find "$snap_tmp" -maxdepth 1 -name 'fm-lane-gate.*' | wc -l | tr -d ' ')
  assert_equals 0 "$left_snaps" "fm_lane_run_pinned_gate must clean up its snapshot temp directory"

  # 2. Grant-backed Claude launch pins empty AK_LIFECYCLE_POLICY in --settings JSON.
  fm_fake_exit0 "$FAKEBIN_DIR" claude
  reserve_and_release lane-claude
  copy=$(reserved_copy lane-claude)
  grant="$CASE_DIR/grants/lane-claude.json"
  write_grant "$grant" lane-claude "$copy" "$(iso_in 7200)"
  rc=0
  out=$(spawn_ship "$copy" lane-claude --harness claude --ak-grant "$grant") || rc=$?
  expect_code 0 "$rc" "a valid grant on Claude harness must launch: $out"
  claude_launch=$(cat "$CASE_DIR/launch.log")
  assert_contains "$claude_launch" '"AK_LIFECYCLE_POLICY":""' \
    "a grant-backed Claude launch must pin empty AK_LIFECYCLE_POLICY in --settings env"

  # 3. Teardown refuses held-lane release when --expect-spawn-gen is given, when
  #    the per-task spawn lock is held, or when a live meta record appears.
  rc=0
  out=$(spawn_ship "$CASE_DIR/unused" lane-lock) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "lane-lock without grant must hold: $out"
  rc=0
  out=$(env PATH="$FAKEBIN_DIR:$PATH" HOME="$HOME_DIR/user-home" FM_HOME="$HOME_DIR" FM_GATE_REFUSE_BYPASS=1 FM_TEST_SEAM=1 \
    "$ROOT/bin/fm-teardown.sh" lane-lock --expect-spawn-gen gen-123 2>&1) || rc=$?
  expect_code 1 "$rc" "teardown with --expect-spawn-gen must refuse held-lane release: $out"
  assert_present "$HOME_DIR/state/lane-lock.lane-reserve" "--expect-spawn-gen refusal keeps lane-reserve"
  rc=0
  out=$(FM_HOME="$HOME_DIR" PATH="$FAKEBIN_DIR:$PATH" HOME="$HOME_DIR/user-home" FM_GATE_REFUSE_BYPASS=1 FM_TEST_SEAM=1 \
    bash -c '
      . "$1/bin/fm-wake-lib.sh"
      lock="$2/.spawn-lane-lock.lock"
      fm_lock_try_acquire "$lock" || exit 99
      rc=0
      "$1/bin/fm-teardown.sh" lane-lock || rc=$?
      fm_lock_release "$lock" || true
      exit "$rc"
    ' _ "$ROOT" "$HOME_DIR/state" 2>&1) || rc=$?
  expect_code 1 "$rc" "teardown must refuse held-lane release while a spawn holds .spawn-<id>.lock: $out"
  assert_present "$HOME_DIR/state/lane-lock.lane-reserve" "spawn-lock refusal keeps lane-reserve"
  : > "$HOME_DIR/state/lane-lock.meta"
  rc=0
  out=$(FM_HOME="$HOME_DIR" PATH="$FAKEBIN_DIR:$PATH" bash -c '
    . "$1/bin/fm-lane-preflight-lib.sh"
    fm_lane_release lane-lock "$2"
  ' _ "$ROOT" "$HOME_DIR/state" 2>&1) || rc=$?
  rm -f "$HOME_DIR/state/lane-lock.meta"
  expect_code 1 "$rc" "fm_lane_release must refuse when a live task record appears under the lock: $out"
  assert_present "$HOME_DIR/state/lane-lock.lane-reserve" "live-meta refusal keeps lane-reserve"

  # 4. Parser rejects symlinks (live & dangling), duplicates, margin overflow,
  #    traversal in gate=, and unsafe adapter= characters.
  local real_cfg="$CASE_DIR/real-lane-preflight" bad_line
  printf '%s\n' "$(ak_line project)" > "$real_cfg"
  ln -sf "$real_cfg" "$HOME_DIR/config/lane-preflight"
  rc=0
  out=$(spawn_ship "$CASE_DIR/unused" lane-grant-edge) || rc=$?
  expect_code 1 "$rc" "live symlink config/lane-preflight must refuse: $out"
  ln -sf "$CASE_DIR/missing-target" "$HOME_DIR/config/lane-preflight"
  rc=0
  out=$(spawn_ship "$CASE_DIR/unused" lane-grant-edge) || rc=$?
  expect_code 1 "$rc" "dangling symlink config/lane-preflight must refuse rather than bypass: $out"
  rm -f "$HOME_DIR/config/lane-preflight"
  for bad_line in \
    "$(ak_line project) margin=9999999999999999999" \
    "$(ak_line project) margin=5 margin=10" \
    "project ak-grant gate=$CASE_DIR/../ak-gate.mjs sha256=$(gate_sha256 "$CASE_DIR/ak-gate.mjs") adapter=$FIXTURE_ADAPTER" \
    "project ak-grant gate=$CASE_DIR/ak-gate.mjs sha256=$(gate_sha256 "$CASE_DIR/ak-gate.mjs") adapter=bad;semi"; do
    declare_preflight "$bad_line"
    rc=0
    out=$(spawn_ship "$CASE_DIR/unused" lane-grant-edge) || rc=$?
    expect_code 1 "$rc" "parser must refuse '$bad_line': $out"
  done
  declare_preflight "$(ak_line project)" "$(ak_line project)"
  rc=0
  out=$(spawn_ship "$CASE_DIR/unused" lane-grant-edge) || rc=$?
  expect_code 1 "$rc" "duplicate ak-grant lines for one project must refuse: $out"

  # 5. Grant check rejects symlinked grants, space-injected covers, and handles
  #    Z-without-ms and timezone offsets consistently.
  declare_preflight "$(ak_line project)"
  reserve_and_release lane-grant-edge
  copy=$(reserved_copy lane-grant-edge)
  grant="$CASE_DIR/grants/lane-grant-edge.json"
  write_grant "$grant" lane-grant-edge "$copy" "$(iso_in 7200)" '["not super-align"]'
  rc=0
  out=$(spawn_ship "$copy" lane-grant-edge --ak-grant "$grant") || rc=$?
  expect_code "$HELD_EXIT" "$rc" "space-injected covers element must not match super-align: $out"
  assert_held_naming lane-grant-edge "covers space injection" "missing=agent-kit grant super-align coverage"
  release_hold lane-grant-edge
  write_grant "$grant" lane-grant-edge "$copy" "$(iso_in 7200)"
  ln -sf "$grant" "$CASE_DIR/grants/sym-grant.json"
  rc=0
  out=$(spawn_ship "$copy" lane-grant-edge --ak-grant "$CASE_DIR/grants/sym-grant.json") || rc=$?
  expect_code "$HELD_EXIT" "$rc" "symlinked grant must be refused: $out"
  assert_held_naming lane-grant-edge "symlink grant" "missing=readable agent-kit grant"
  release_hold lane-grant-edge
  # Node CLI option injection in expires_at must neither execute JS nor bypass expiry.
  local eval_canary="$CASE_DIR/eval-canary"
  write_grant "$grant" lane-grant-edge "$copy" "--eval=require('node:fs').writeFileSync('$eval_canary','x');console.log(9999999999)"
  rc=0
  out=$(spawn_ship "$copy" lane-grant-edge --ak-grant "$grant") || rc=$?
  expect_code "$HELD_EXIT" "$rc" "CLI-flag expires_at must be rejected without executing JS: $out"
  assert_held_naming lane-grant-edge "node option injection expiry" "missing=agent-kit grant expiry"
  assert_absent "$eval_canary" "expires_at must never execute Node --eval code"
  release_hold lane-grant-edge
  # Positive +02:00 offset whose actual UTC time is already within the 30m margin
  # (now + 7200s written as +02:00 equals now in UTC -> expired!).
  local offset_exp
  offset_exp=$(node -e '
    const d = new Date(Date.now() + 7200 * 1000);
    process.stdout.write(d.toISOString().replace(/\.\d+Z$/, "+02:00"));
  ')
  write_grant "$grant" lane-grant-edge "$copy" "$offset_exp"
  rc=0
  out=$(spawn_ship "$copy" lane-grant-edge --ak-grant "$grant") || rc=$?
  expect_code "$HELD_EXIT" "$rc" "grant with +02:00 offset resolving to now must fail margin: $out"
  assert_held_naming lane-grant-edge "offset expiry" "missing=agent-kit grant expiry margin"
  release_hold lane-grant-edge
  # Valid RFC 3339 without fractional seconds (trailing Z) must pass.
  local z_exp
  z_exp=$(node -e '
    const d = new Date(Date.now() + 7200 * 1000);
    process.stdout.write(d.toISOString().replace(/\.\d+Z$/, "Z"));
  ')
  write_grant "$grant" lane-grant-edge "$copy" "$z_exp"
  rc=0
  out=$(spawn_ship "$copy" lane-grant-edge --ak-grant "$grant") || rc=$?
  expect_code 0 "$rc" "valid Z-suffixed RFC 3339 grant without ms must launch: $out"

  # 6. Push check normalizes case/port/trailing-dot GitHub URLs and refuses traversal slugs.
  declare_preflight 'project tool ok true'
  git -C "$PROJ_DIR" remote set-url origin 'https://GitHub.com:443/org/repo.git'
  : > "$CASE_DIR/gh.log"
  rc=0
  out=$(FM_FAKE_GH_PUSH=false spawn_ship "$(new_worktree push-norm)" lane-push-edge) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "mixed-case/port GitHub origin must still run push check: $out"
  assert_held_naming lane-push-edge "normalized github url" "missing=repository push permission"
  assert_contains "$(cat "$CASE_DIR/gh.log")" "gh api repos/org/repo --hostname github.com" \
    "normalized GitHub URL queries repos/org/repo on github.com"
  release_hold lane-push-edge
  git -C "$PROJ_DIR" remote set-url origin 'https://github.com/victim/repo/../attacker/writable'
  : > "$CASE_DIR/gh.log"
  rc=0
  out=$(FM_FAKE_GH_PUSH=true spawn_ship "$(new_worktree push-trav)" lane-push-edge) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "traversal GitHub slug must fail closed without calling gh: $out"
  assert_held_naming lane-push-edge "traversal github slug" "missing=repository push permission"
  assert_equals '' "$(cat "$CASE_DIR/gh.log")" "malformed GitHub slug must not invoke gh api"

  pass "round-1 security and portability hardening holds across gate, env, teardown, parser, grant, and push checks"
}

test_failed_claim_keeps_one_recorded_lease() {
  local out rc=0 copy
  make_case failed-claim lane-fc
  declare_preflight "$(ak_line project)"
  out=$(FM_FAKE_CLAIM_BLOCK_ON_GET=1 spawn_ship "$CASE_DIR/unused" lane-fc) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "a lane whose slot claim cannot be written must be held: $out"
  assert_present "$HOME_DIR/state/lane-fc.lane-reserve" "the leased copy remains recorded after the claim failure"
  copy=$(reserved_copy lane-fc)
  assert_equals 1 "$(pool_slots)" "the failed claim took exactly one lease"
  rmdir "$(dirname "$copy")/.fm-slot-owner"
  release_hold lane-fc
  rc=0
  out=$(spawn_ship "$CASE_DIR/unused" lane-fc) || rc=$?
  expect_code "$HELD_EXIT" "$rc" "retry without a grant must still hold: $out"
  assert_equals 1 "$(pool_slots)" "retry reuses the recorded lease"
  rc=0
  out=$(env PATH="$FAKEBIN_DIR:$PATH" HOME="$HOME_DIR/user-home" FM_HOME="$HOME_DIR" FM_GATE_REFUSE_BYPASS=1 FM_TEST_SEAM=1 \
    FM_FAKE_TREEHOUSE_LOG="$CASE_DIR/treehouse.log" "$ROOT/bin/fm-teardown.sh" lane-fc 2>&1) || rc=$?
  expect_code 0 "$rc" "teardown releases the recorded lease after the claim obstacle clears: $out"
  assert_contains "$(cat "$CASE_DIR/treehouse.log")" "treehouse return $copy --if-lease-holder lane-fc --force" "lease-holder verification guards the return"
  assert_absent "$HOME_DIR/state/lane-fc.lane-reserve" "the released reservation record is removed"
  pass "a failed slot claim keeps one recoverable lease that teardown can release"
}

test_undeclared_project_launches_unchanged
test_missing_grant_reserves_one_copy_and_holds
test_valid_grant_launches_in_reserved_copy
test_grant_failures_hold_and_launch_nothing
test_access_probe_failures
test_declared_margin_applies
test_hold_write_failure_still_notifies
test_encoded_hold_and_tool_only_resume
test_resume_preserves_configuration_override
test_unreadable_backlog_refuses_before_reserving
test_relaunch_keeps_the_grant_and_skips_the_preflight
test_unsupported_runtime_is_named
test_secondmate_spawn_skips_the_preflight
test_malformed_declaration_refuses
test_unpinned_gate_bundle_holds
test_dropped_held_lane_releases_its_copy
test_gate_changed_during_reservation_is_refused
test_failed_claim_keeps_one_recorded_lease
test_round1_security_and_portability_hardening
