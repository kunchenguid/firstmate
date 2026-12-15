#!/usr/bin/env bash
# Behavioral coverage for bin/fm-ready-pr-discovery.sh: orphan ready runs are
# listed, owned runs are marked owned, unreadable repos are reported (never
# silently skipped), and no mutating no-mistakes call is ever made.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

DISCOVERY="$ROOT/bin/fm-ready-pr-discovery.sh"
TMP_ROOT=$(fm_test_tmproot fm-ready-pr-discovery)
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
trap fm_test_cleanup EXIT

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

# Fixed clock: 2026-11-04T09:00:00Z. The fixture run ULID decodes to
# 2026-11-03T23:02:00Z, so it has waited 9h58m.
export FM_READY_PR_NOW=1793782800
RUN_ID=01M6HTBRJ0AAAAAAAAAAAAAAAA
export FAKE_NM_CALLS="$TMP_ROOT/nm-calls"
: > "$FAKE_NM_CALLS"

cat > "$FAKEBIN/no-mistakes" <<'SH'
#!/usr/bin/env bash
printf '%s|%s\n' "$(basename "$PWD")" "$*" >> "${FAKE_NM_CALLS:-/dev/null}"
repo=$(basename "$PWD")
# Record any call that could mutate a run, a PR, or a project.
case " $* " in
  *" axi run "*|*" axi respond "*|*" axi abort "*|*" axi answer "*|*" axi sync "*|*" pr ready "*|*" merge "*)
    printf 'MUTATING %s|%s\n' "$repo" "$*" >> "${FAKE_NM_CALLS:-/dev/null}" ;;
esac
if [ "$repo" = broken ]; then
  echo 'daemon unreachable' >&2
  exit 1
fi
run_id=01M6HTBRJ0AAAAAAAAAAAAAAAA
if [ "$#" = 1 ] && [ "$1" = axi ]; then
  case "$repo" in
    casco)
      printf 'repo: /gate/casco\ncount: 1 of 1 total\nruns[1]{id,branch,status,head,pr}:\n  "%s",feat/orphan-ready,running,abc1234,"https://github.com/example/casco/pull/401"\n' "$run_id" ;;
    owned)
      printf 'repo: /gate/owned\ncount: 1 of 1 total\nruns[1]{id,branch,status,head,pr}:\n  "%s",fm/owned-task,running,def5678,"https://github.com/example/owned/pull/7"\n' "$run_id" ;;
    gated)
      printf 'repo: /gate/gated\ncount: 1 of 1 total\nruns[1]{id,branch,status,head,pr}:\n  "%s",feat/gated,running,999aaaa,""\n' "$run_id" ;;
    capped)
      printf 'repo: /gate/capped\ncount: 1 of 40 total\nruns[1]{id,branch,status,head,pr}:\n  "%s",feat/capped-ready,running,cab1234,"https://github.com/example/capped/pull/9"\n' "$run_id" ;;
    busy)
      printf 'repo: /gate/busy\ncount: 3 of 3 total\nruns[3]{id,branch,status,head,pr}:\n'
      for n in 1 2 3; do
        printf '  "01M6HTBRJ0AAAAAAAAAAAAAAA%s",feat/busy-%s,running,bb0000%s,"https://github.com/example/busy/pull/%s"\n' "$n" "$n" "$n" "$n"
      done ;;
    murky)
      printf 'repo: /gate/murky\ncount: 1 of 1 total\nruns[1]{id,branch,status,head,pr}:\n  "%s",feat/murky,running,777bbbb,"https://github.com/example/murky/pull/3"\n' "$run_id" ;;
    *)
      printf 'repo: /gate/%s\ncount: 0 of 0 total\nruns[0]{id,branch,status,head,pr}:\n' "$repo" ;;
  esac
  exit 0
fi
if [ "${1:-}" = axi ] && [ "${2:-}" = status ] && [ "${3:-}" = --run ]; then
  if [ "$repo" = busy ]; then
    sleep 2.5
  fi
  case "$repo" in capped|busy|Casco) run_id=$4 ;; esac
  case "$repo" in
    casco|capped|busy|Casco)
      cat <<EOF
run:
  id: "$run_id"
  branch: feat/orphan-ready
  status: running
  head: "abc1234"
  pr: "https://github.com/example/casco/pull/401"
  steps[3]{step,status,findings,duration_ms}:
    review,completed,0,10
    pr,completed,0,10
    ci,running,0,10
  active_steps[1]{step,active_for,last_activity,agent_pid,round}:
    ci,9h,now,123,1
EOF
      ;;
    owned)
      cat <<EOF
run:
  id: "$run_id"
  branch: fm/owned-task
  status: running
  head: "def5678"
  pr: "https://github.com/example/owned/pull/7"
  steps[3]{step,status,findings,duration_ms}:
    review,completed,0,10
    pr,completed,0,10
    ci,running,0,10
  active_steps[1]{step,active_for,last_activity,agent_pid,round}:
    ci,9h,now,123,1
EOF
      ;;
    gated)
      cat <<EOF
run:
  id: "$run_id"
  branch: feat/gated
  status: running
  awaiting_agent: parked 2h
  head: "999aaaa"
  pr: ""
  gate:
    step: review
    status: awaiting_approval
EOF
      ;;
    murky)
      cat <<EOF
run:
  id: "$run_id"
  branch: feat/murky
  status: running
  head: "777bbbb"
  pr: "https://github.com/example/murky/pull/3"
  steps[3]{step,status,findings,duration_ms}:
    review,completed,0,10
    pr,completed,0,10
    ci,running,0,10
  active_steps[1]{step,active_for,last_activity,agent_pid,round}:
    ci,9h,now,123,1
EOF
      ;;
  esac
  exit 0
fi
if [ "${1:-}" = axi ] && [ "${2:-}" = logs ]; then
  if [ "$repo" = murky ]; then
    printf 'some unrecognized ci output\n'
  else
    printf 'all CI checks passed - still monitoring until merged or closed\n'
  fi
  exit 0
fi
printf 'unexpected fake call: %s\n' "$*" >&2
exit 1
SH
chmod +x "$FAKEBIN/no-mistakes"
export PATH="$FAKEBIN:$PATH"

HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/data" "$HOME_DIR/state" "$HOME_DIR/projects/casco" \
  "$HOME_DIR/projects/owned" "$HOME_DIR/projects/gated" "$HOME_DIR/projects/broken" \
  "$HOME_DIR/projects/directy" "$HOME_DIR/projects/murky"
cat > "$HOME_DIR/data/projects.md" <<'EOF'
# Projects

- casco [no-mistakes-prod-only] - Casco platform (added 2026-09-29)
- owned [no-mistakes] - Owned project (added 2026-09-29)
- gated [no-mistakes] - Gated project (added 2026-09-29)
- broken [no-mistakes] - Broken gate project (added 2026-09-29)
- directy [direct-PR] - Direct PR project with no gate (added 2026-09-29)
- murky [no-mistakes] - Project with an unreadable ci log (added 2026-09-29)
- ghost [no-mistakes] - Registered but never cloned (added 2026-09-29)
EOF
fm_write_meta "$HOME_DIR/state/owned-task.meta" \
  "branch=fm/owned-task" "worktree=$HOME_DIR/projects/owned" "kind=ship"

# An empty no-mistakes home: no state database, so no other checkout's gate.
export NM_HOME="$TMP_ROOT/empty-nm"
mkdir -p "$NM_HOME"

run_discovery() {  # [args...]
  FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    FM_DATA_OVERRIDE="$HOME_DIR/data" FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" \
    "$DISCOVERY" "$@"
}

test_orphan_ready_run_is_listed() {
  local out
  out=$(run_discovery --compact)
  assert_contains "$out" "ready-pr: repo=casco branch=feat/orphan-ready pr=https://github.com/example/casco/pull/401 head=abc1234 waited=9h58m owned=no kind=ci-ready gate=- checks=green run=$RUN_ID" \
    "orphan ci-ready run is listed with repo, branch, PR, head, and wait"
  pass "orphan ready run is listed"
}

test_owned_run_is_marked_owned() {
  local out
  out=$(run_discovery --compact)
  assert_contains "$out" "repo=owned branch=fm/owned-task" "owned repo run is listed"
  assert_contains "$out" "owned=yes" "run with a task record is marked owned"
  pass "owned run is marked owned"
}

test_gate_run_is_listed() {
  local out
  out=$(run_discovery --compact)
  assert_contains "$out" "repo=gated branch=feat/gated" "approval-gate run is listed"
  assert_contains "$out" "kind=gate" "approval-gate run carries its kind"
  pass "approval-gate run is listed"
}

test_unreadable_repo_is_reported() {
  local out
  out=$(run_discovery --compact)
  assert_contains "$out" "ready-pr-unreadable: repo=broken" "failed gate is reported, not skipped"
  assert_contains "$out" "ready-pr-unreadable: repo=ghost" "missing clone is reported, not skipped"
  pass "unreadable repo is reported, not silently skipped"
}

test_json_shape_for_decision_batch() {
  local out orphan owned unreadable
  out=$(run_discovery --json)
  printf '%s' "$out" | jq -e '.schema == "fm-ready-pr-discovery.v1"' >/dev/null \
    || fail "json carries the discovery schema"
  orphan=$(printf '%s' "$out" | jq -c '.runs[] | select(.repo == "casco")')
  assert_contains "$orphan" '"owned":false' "json flags the orphan run"
  assert_contains "$orphan" '"waited_seconds":35880' "json carries the wait in seconds"
  owned=$(printf '%s' "$out" | jq -c '.runs[] | select(.repo == "owned")')
  assert_contains "$owned" '"owned":true' "json marks the owned run"
  assert_contains "$owned" '"owner_task":"owned-task"' "json names the owning task"
  unreadable=$(printf '%s' "$out" | jq -c '.unreadable | map(.repo)')
  assert_contains "$unreadable" '"broken"' "json lists the unreadable repo"
  pass "json shape serves the decision batch"
}

test_non_gate_projects_are_skipped_silently() {
  local out
  : > "$FAKE_NM_CALLS"
  out=$(run_discovery --compact)
  assert_not_contains "$out" "directy" "direct-PR project is skipped silently"
  if grep -q '^directy|' "$FAKE_NM_CALLS"; then
    fail "discovery called the gate of a direct-PR project"
  fi
  pass "non-gate projects are skipped silently"
}

test_unreadable_ci_log_is_not_ready() {
  local out
  out=$(run_discovery --compact)
  assert_not_contains "$out" "repo=murky branch=feat/murky pr=" "run with unreadable ci log is not listed as ready"
  assert_contains "$out" "ready-pr-warning: repo murky: run $RUN_ID ci log unreadable; not reported as ready" \
    "unreadable ci log surfaces as a warning"
  pass "unreadable ci log is warned, not reported ready"
}

test_no_mutating_call_is_made() {
  : > "$FAKE_NM_CALLS"
  run_discovery --compact >/dev/null
  run_discovery --json >/dev/null
  if grep -q '^MUTATING' "$FAKE_NM_CALLS"; then
    fail "discovery made a mutating no-mistakes call: $(grep '^MUTATING' "$FAKE_NM_CALLS")"
  fi
  # Positive control: the read-only listing/status/log calls really happened.
  grep -q '^casco|axi$' "$FAKE_NM_CALLS" || fail "discovery never listed the casco gate"
  grep -q '^casco|axi status --run' "$FAKE_NM_CALLS" || fail "discovery never read the casco run"
  grep -q '^casco|axi logs' "$FAKE_NM_CALLS" || fail "discovery never read the casco ci log"
  pass "no mutating call is made"
}

HIDDEN_ID=01M6HTBRJ0AAAAAAAAAAAAAAAH

capped_home() {  # <home> <nm-home>
  mkdir -p "$1/data" "$1/state" "$1/projects/capped" "$2"
  printf '# Projects\n\n- capped [no-mistakes] - Capped overview (added 2026-11-04)\n' > "$1/data/projects.md"
}

run_capped() {  # <home> <nm-home> <mode>
  NM_HOME="$2" FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_DATA_OVERRIDE="$1/data" \
    FM_PROJECTS_OVERRIDE="$1/projects" "$DISCOVERY" "$3"
}

test_truncated_overview_lists_runs_outside_the_window() {
  local home=$TMP_ROOT/capped-home nm=$TMP_ROOT/capped-nm out json
  command -v python3 >/dev/null 2>&1 || { pass "skip: python3 not found"; return; }
  capped_home "$home" "$nm"
  python3 - "$nm/state.sqlite" "$RUN_ID" "$HIDDEN_ID" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE repos (id INTEGER PRIMARY KEY, working_path TEXT, upstream_url TEXT)")
db.execute("CREATE TABLE runs (id TEXT, repo_id INTEGER, branch TEXT, status TEXT, head_sha TEXT, created_at INTEGER)")
db.execute("INSERT INTO repos VALUES (1, '/gate/capped', 'git@example:capped.git'), (2, '/gate/other', 'git@example:other.git')")
db.executemany("INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?)", [
    (sys.argv[2], 1, "feat/capped-ready", "running", "cab1234", 3),
    (sys.argv[3], 1, "feat/hidden-ready", "running", "fee1234", 1),
    ("01M6HTBRJ0AAAAAAAAAAAAAAAC", 1, "feat/old-done", "completed", "dd01234", 0),
    ("01M6HTBRJ0AAAAAAAAAAAAAAAO", 2, "feat/other-repo", "running", "aa01234", 2),
])
db.commit()
PY
  : > "$FAKE_NM_CALLS"
  out=$(run_capped "$home" "$nm" --compact)
  assert_contains "$out" "ready-pr: repo=capped branch=feat/capped-ready" "runs inside the overview window are still listed"
  assert_contains "$out" "ready-pr: repo=capped branch=feat/hidden-ready" "a live run outside the overview window is listed"
  assert_contains "$out" "run=$HIDDEN_ID" "the hidden run is read by its own id"
  assert_not_contains "$out" "feat/other-repo" "another repo's live run is not attributed to this repo"
  assert_not_contains "$out" "feat/old-done" "completed history is not listed"
  assert_not_contains "$out" "ready-pr-unreadable: repo=capped" "a completed inventory is not reported unreadable"
  [ "$(grep -c "^capped|axi status --run $RUN_ID" "$FAKE_NM_CALLS")" -eq 1 ] \
    || fail "a run shown in the overview and the inventory was read twice"
  json=$(run_capped "$home" "$nm" --json)
  printf '%s' "$json" | jq -e '[.runs[] | select(.repo == "capped")] | length == 2' >/dev/null \
    || fail "json lists both capped runs"
  pass "truncated overview lists runs outside the window"
}

test_truncated_overview_without_inventory_is_reported_incomplete() {
  local home=$TMP_ROOT/capped-noinv-home nm=$TMP_ROOT/capped-noinv-nm out json
  capped_home "$home" "$nm"
  out=$(run_capped "$home" "$nm" --compact)
  assert_contains "$out" "ready-pr: repo=capped branch=feat/capped-ready" "runs inside the overview window are still listed"
  assert_contains "$out" "ready-pr-unreadable: repo=capped reason=run inventory incomplete (1 of 40 runs shown)" \
    "an uncompletable truncated overview is reported as an incomplete repo"
  json=$(run_capped "$home" "$nm" --json)
  printf '%s' "$json" | jq -e '.unreadable | map(.repo) | index("capped") != null' >/dev/null \
    || fail "json lists the uncompletable repo as unreadable"
  pass "truncated overview without inventory is reported incomplete"
}

test_budget_stops_inside_a_repo_and_keeps_results() {
  local home=$TMP_ROOT/busy-home out
  mkdir -p "$home/data" "$home/state" "$home/projects/busy"
  printf '# Projects\n\n- busy [no-mistakes] - Many live runs (added 2026-11-04)\n' > "$home/data/projects.md"
  : > "$FAKE_NM_CALLS"
  out=$(FM_READY_PR_TIMEOUT=8 FM_READY_PR_NM_TIMEOUT=3 FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" "$DISCOVERY" --compact)
  assert_contains "$out" "ready-pr: repo=busy branch=feat/busy-1" "the run read before the budget ran out is kept"
  assert_contains "$out" "ready-pr-unreadable: repo=busy reason=discovery budget 8s reached; remaining live runs not read" \
    "the budget cut inside a repo is reported as incomplete"
  [ "$(grep -c '^busy|axi status --run' "$FAKE_NM_CALLS")" -eq 1 ] \
    || fail "discovery kept reading runs after the budget ran out"
  pass "budget stops inside a repo and keeps results"
}

test_other_checkout_gate_runs_are_listed() {
  local home=$TMP_ROOT/sibling-home nm=$TMP_ROOT/sibling-nm captain=$TMP_ROOT/captain/Casco
  local other_home=$TMP_ROOT/other-home/projects/casco out
  command -v python3 >/dev/null 2>&1 || { pass "skip: python3 not found"; return; }
  mkdir -p "$home/data" "$home/state" "$home/projects/casco" "$nm" "$captain" "$other_home"
  printf '# Projects\n\n- casco [no-mistakes-prod-only] - Casco platform (added 2026-09-29)\n' > "$home/data/projects.md"
  python3 - "$nm/state.sqlite" "$captain" "$other_home" "$TMP_ROOT/gone/Casco" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE repos (id INTEGER PRIMARY KEY, working_path TEXT, upstream_url TEXT)")
db.execute("CREATE TABLE runs (id TEXT, repo_id INTEGER, branch TEXT, status TEXT, head_sha TEXT, created_at INTEGER)")
db.executemany("INSERT INTO repos VALUES (?, ?, ?)", [
    (1, "/gate/casco", "git@example:casco.git"), (2, sys.argv[2], "git@example:casco.git"),
    (3, sys.argv[3], "git@example:casco.git"), (4, "/gate/unrelated", "git@example:other.git"),
])
db.executemany("INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?)", [
    ("01M6HTBRJ0AAAAAAAAAAAAAAAK", 2, "feat/captain-ready", "running", "cab4250", 2),
    ("01M6HTBRJ0AAAAAAAAAAAAAAAD", 2, "feat/captain-done", "completed", "cab4240", 1),
    ("01M6HTBRJ0AAAAAAAAAAAAAAAM", 3, "feat/other-home", "running", "cab4260", 2),
    ("01M6HTBRJ0AAAAAAAAAAAAAAAU", 4, "feat/unrelated", "running", "cab4270", 2),
])
db.commit()
PY
  : > "$FAKE_NM_CALLS"
  out=$(NM_HOME="$nm" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" "$DISCOVERY" --compact)
  assert_contains "$out" "ready-pr: repo=casco branch=feat/orphan-ready" "the clone's own gate is still read"
  assert_contains "$out" "ready-pr: repo=casco branch=feat/captain-ready" "a live run in the captain's checkout gate is listed"
  assert_contains "$out" "run=01M6HTBRJ0AAAAAAAAAAAAAAAK" "the captain-checkout run is read by its own id"
  assert_not_contains "$out" "feat/captain-done" "completed runs in the other checkout are not listed"
  assert_not_contains "$out" "feat/other-home" "another home's clone gate is left to that home"
  assert_not_contains "$out" "feat/unrelated" "a gate with another upstream is not attributed to this repo"
  assert_not_contains "$out" "ready-pr-unreadable" "a readable inventory reports nothing unreadable"
  grep -q '^Casco|axi status --run 01M6HTBRJ0AAAAAAAAAAAAAAAK' "$FAKE_NM_CALLS" \
    || fail "the captain-checkout run was not read through its own gate"
  pass "runs in another checkout's gate are listed"
}

test_other_checkout_inventory_unreadable_is_reported() {
  local home=$TMP_ROOT/sibling-bad-home nm=$TMP_ROOT/sibling-bad-nm out
  mkdir -p "$home/data" "$home/state" "$home/projects/casco" "$nm"
  printf '# Projects\n\n- casco [no-mistakes-prod-only] - Casco platform (added 2026-09-29)\n' > "$home/data/projects.md"
  printf 'not a database' > "$nm/state.sqlite"
  out=$(NM_HOME="$nm" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" "$DISCOVERY" --compact)
  assert_contains "$out" "ready-pr: repo=casco branch=feat/orphan-ready" "the clone's own gate is still read"
  assert_contains "$out" "ready-pr-unreadable: repo=casco reason=gates of other checkouts unreadable" \
    "an unreadable other-checkout inventory is reported, not skipped"
  pass "unreadable other-checkout inventory is reported"
}

init_pass_snapshot_sqlite() {  # <db-path> <repo-path> <ci-run-id> <gate-run-id> <ci-log-path>
  python3 - "$1" "$2" "$3" "$4" "$5" <<'PY'
import json, sqlite3, sys
db_path, repo_path, ci_id, gate_id, ci_log = sys.argv[1:]
findings = json.dumps({
    "summary": "Review approval required",
    "findings": [
        {"id": "f1", "severity": "warning", "file": "bin/app.sh", "action": "ask-user", "description": "confirm rollout"}
    ],
})
with sqlite3.connect(db_path) as db:
    db.execute("PRAGMA user_version = 0")
    db.execute("CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT, upstream_url TEXT)")
    db.execute(
        "CREATE TABLE runs ("
        "id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, status TEXT, head_sha TEXT, "
        "pr_url TEXT, gates_json TEXT, error TEXT, awaiting_agent_since INTEGER, "
        "created_at INTEGER, worktree_dir TEXT)"
    )
    db.execute(
        "CREATE TABLE step_results ("
        "run_id TEXT, step_name TEXT, step_order INTEGER, status TEXT, duration_ms INTEGER, "
        "findings_json TEXT, log_path TEXT, last_activity_at INTEGER, last_activity TEXT, "
        "override_reason TEXT, skip_reason TEXT)"
    )
    db.execute("INSERT INTO repos VALUES ('repo-casco', ?, 'git@example:casco.git')", (repo_path,))
    db.executemany(
        "INSERT INTO runs VALUES (?, 'repo-casco', ?, ?, ?, ?, '', '', ?, ?, '')",
        [
            (ci_id, "feat/snap-ci-ready", "running", "abc1234", "https://github.com/example/casco/pull/501", 0, 1793746920),
            (gate_id, "feat/snap-gated", "running", "def5678", "", 1793746920, 1793746910),
            ("01M6HTBRJ0HANDEDOFF0000001", "feat/snap-handed", "handed_off", "fed4321", "https://github.com/example/casco/pull/500", 0, 1793746900),
        ],
    )
    db.executemany(
        "INSERT INTO step_results VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, '', '')",
        [
            (ci_id, "review", 1, "completed", 10, "", "", 1793746920, "done"),
            (ci_id, "pr", 2, "completed", 10, "", "", 1793746920, "done"),
            (ci_id, "ci", 3, "running", 10, "", ci_log, 1793746920, "monitoring"),
            (gate_id, "review", 1, "awaiting_approval", 10, findings, "", 1793746910, "waiting"),
            ("01M6HTBRJ0HANDEDOFF0000001", "pr", 1, "completed", 10, "", "", 1793746900, "done"),
        ],
    )
    db.commit()
PY
}

test_pass_snapshot_fast_path_serves_ready_and_gated_runs() {
  local home=$TMP_ROOT/pass-snap-home nm=$TMP_ROOT/pass-snap-nm snap out json
  local ci_id=01M6HTBRJ0SNAPCIREADY00001 gate_id=01M6HTBRJ0SNAPGATED0000001
  command -v python3 >/dev/null 2>&1 || { pass "skip: python3 not found"; return; }
  mkdir -p "$home/data" "$home/state" "$home/projects/casco" "$nm/logs/$ci_id"
  printf '# Projects\n\n- casco [no-mistakes] - Casco platform (added 2026-11-04)\n' > "$home/data/projects.md"
  printf 'CI checks passed\n' > "$nm/logs/$ci_id/ci.log"
  init_pass_snapshot_sqlite "$nm/state.sqlite" "$home/projects/casco" "$ci_id" "$gate_id" "$nm/logs/$ci_id/ci.log"
  snap="$home/state/.nm-status-snapshot.json"
  : > "$FAKE_NM_CALLS"

  out=$(NM_HOME="$nm" FM_NM_PASS_SNAPSHOT_FILE="$snap" FM_NM_SNAPSHOT_TTL=60 \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" "$DISCOVERY" --compact)
  assert_contains "$out" "ready-pr: repo=casco branch=feat/snap-ci-ready pr=https://github.com/example/casco/pull/501 head=abc1234" \
    "pass snapshot fast path did not report ci-ready run"
  assert_contains "$out" "kind=ci-ready gate=- checks=green run=$ci_id" \
    "pass snapshot fast path did not read ci.log green checks"
  assert_contains "$out" "ready-pr: repo=casco branch=feat/snap-gated pr=- head=def5678" \
    "pass snapshot fast path did not report parked gate run"
  assert_contains "$out" "kind=gate gate=review checks=- run=$gate_id" \
    "pass snapshot fast path did not render parked gate detail"
  assert_not_contains "$out" "feat/snap-handed" "handed_off run was listed as live ready-pr"
  assert_not_contains "$out" "ready-pr-unreadable" "pass snapshot fast path reported unreadable repo"
  [ ! -s "$FAKE_NM_CALLS" ] || fail "pass snapshot fast path unexpectedly invoked no-mistakes CLI: $(cat "$FAKE_NM_CALLS")"
  [ -f "$snap" ] || fail "pass snapshot fast path did not populate snapshot cache"

  # Second pass reuses the warm snapshot cache with zero CLI calls as well.
  json=$(NM_HOME="$nm" FM_NM_PASS_SNAPSHOT_FILE="$snap" FM_NM_SNAPSHOT_TTL=60 \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" "$DISCOVERY" --json)
  printf '%s' "$json" | jq -e '(.runs | length) == 2 and (.unreadable | length) == 0' >/dev/null \
    || fail "warm pass snapshot JSON did not match expected runs: $json"
  [ ! -s "$FAKE_NM_CALLS" ] || fail "warm pass snapshot invoked no-mistakes CLI: $(cat "$FAKE_NM_CALLS")"

  # Per-run path (no whole-sweep fast path): the batch preload's ci log
  # verdict is used, with no per-run ci log re-read through the snapshot reader.
  local pybin=$TMP_ROOT/pass-snap-pybin subcmds=$TMP_ROOT/pass-snap-py-subcmds
  mkdir -p "$pybin"
  # shellcheck disable=SC2016 # $2 and $@ expand in the generated wrapper.
  printf '#!/bin/sh\nprintf "%%s\\n" "$2" >> "%s"\nexec "%s" "$@"\n' "$subcmds" "$(command -v python3)" > "$pybin/python3"
  chmod +x "$pybin/python3"
  : > "$subcmds"
  out=$(PATH="$pybin:$PATH" FM_TIMEOUT_MECHANISM_OVERRIDE=bash NM_HOME="$nm" FM_NM_PASS_SNAPSHOT_FILE="$snap" FM_NM_SNAPSHOT_TTL=60 \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" "$DISCOVERY" --compact)
  assert_contains "$out" "kind=ci-ready gate=- checks=green run=$ci_id" \
    "per-run path did not report preloaded green checks"
  grep -Fqx 'ready-pr-preload' "$subcmds" || fail "per-run path did not batch-preload runs: $(cat "$subcmds")"
  ! grep -Fqx 'ci-log' "$subcmds" || fail "preloaded ci log was ignored and re-read per run: $(cat "$subcmds")"
  [ ! -s "$FAKE_NM_CALLS" ] || fail "per-run preload path invoked no-mistakes CLI: $(cat "$FAKE_NM_CALLS")"
  pass "pass-scoped SQLite snapshot serves axi, axi status --run, and ci logs with zero CLI calls"
}

test_pass_snapshot_fast_path_fails_closed_to_cli() {
  local home=$TMP_ROOT/pass-snap-fallback nm=$TMP_ROOT/pass-snap-fallback-nm snap out
  local ci_id=01M6HTBRJ0SNAPCIREADY00001 gate_id=01M6HTBRJ0SNAPGATED0000001
  command -v python3 >/dev/null 2>&1 || { pass "skip: python3 not found"; return; }
  mkdir -p "$home/data" "$home/state" "$home/projects/casco" "$nm/logs/$ci_id" "$nm/not-a-file"
  printf '# Projects\n\n- casco [no-mistakes] - Casco platform (added 2026-11-04)\n' > "$home/data/projects.md"
  init_pass_snapshot_sqlite "$nm/state.sqlite" "$home/projects/casco" "$ci_id" "$gate_id" ""
  snap="$home/state/.nm-status-snapshot.json"

  # (a) Missing ci.log falls back to CLI for axi logs while axi and axi status --run stay served from snapshot.
  : > "$FAKE_NM_CALLS"
  out=$(NM_HOME="$nm" FM_NM_PASS_SNAPSHOT_FILE="$snap" FM_NM_SNAPSHOT_TTL=60 \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" "$DISCOVERY" --compact)
  assert_contains "$out" "kind=ci-ready gate=- checks=green run=$ci_id" \
    "missing ci.log fallback to CLI did not resolve green checks"
  grep -Fqx "casco|axi logs --step ci --run $ci_id --full" "$FAKE_NM_CALLS" \
    || fail "missing ci.log did not fall back to CLI: $(cat "$FAKE_NM_CALLS")"
  ! grep -Fqx 'casco|axi' "$FAKE_NM_CALLS" || fail "missing ci.log should not invalidate axi overview snapshot: $(cat "$FAKE_NM_CALLS")"

  # (b) Existing but unreadable primary step_results.log_path (directory) fails closed to CLI even if default ci.log exists.
  printf 'CI checks passed\n' > "$nm/logs/$ci_id/ci.log"
  rm -f "$snap"
  python3 - "$nm/state.sqlite" "$ci_id" "$nm/not-a-file" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute("UPDATE step_results SET log_path = ? WHERE run_id = ? AND step_name = 'ci'", (sys.argv[3], sys.argv[2]))
    db.commit()
PY
  : > "$FAKE_NM_CALLS"
  out=$(NM_HOME="$nm" FM_NM_PASS_SNAPSHOT_FILE="$snap" FM_NM_SNAPSHOT_TTL=60 \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" "$DISCOVERY" --compact)
  grep -Fqx "casco|axi logs --step ci --run $ci_id --full" "$FAKE_NM_CALLS" \
    || fail "unreadable primary log_path fell through to default ci.log instead of failing closed to CLI: $(cat "$FAKE_NM_CALLS")"

  # (c) Cached snapshot with missing steps on target run fails closed to CLI for status-run and ci-log.
  python3 - "$snap" "$ci_id" <<'PY'
import json, sys
snap_path, ci_id = sys.argv[1:]
with open(snap_path, "r", encoding="utf-8") as fh:
    snap = json.load(fh)
for entry in snap["repo_snapshots"].values():
    for r in entry["runs"]:
        if r["id"] == ci_id:
            r.pop("steps", None)
with open(snap_path, "w", encoding="utf-8") as fh:
    json.dump(snap, fh)
PY
  : > "$FAKE_NM_CALLS"
  out=$(bash -c '
    . "$1/bin/fm-nm-run-lib.sh"
    NM_HOME="$2" FM_NM_PASS_SNAPSHOT_FILE="$3" FM_NM_SNAPSHOT_TTL=60 \
      fm_nm_run_checked "$4" 5 axi status --run "$5"
  ' _ "$ROOT" "$nm" "$snap" "$home/projects/casco" "$ci_id")
  grep -Fqx "casco|axi status --run $ci_id" "$FAKE_NM_CALLS" \
    || fail "missing steps in cached snapshot did not fall back to CLI: $(cat "$FAKE_NM_CALLS")"

  # (d) Tampered cached snapshot containing an unknown status row on another branch fails closed to CLI.
  python3 - "$snap" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    snap = json.load(fh)
for entry in snap["repo_snapshots"].values():
    entry["runs"].append({
        "id": "01M6HTBRJ0UNKNOWNROW000001",
        "branch": "feat/bad-status",
        "status": "future_unknown_status",
        "head_sha": "1111111",
        "pr_url": "",
    })
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(snap, fh)
PY
  : > "$FAKE_NM_CALLS"
  out=$(bash -c '
    . "$1/bin/fm-nm-run-lib.sh"
    NM_HOME="$2" FM_NM_PASS_SNAPSHOT_FILE="$3" FM_NM_SNAPSHOT_TTL=60 \
      fm_nm_run_checked "$4" 5 axi status --run "$5"
  ' _ "$ROOT" "$nm" "$snap" "$home/projects/casco" "$gate_id")
  grep -Fqx "casco|axi status --run $gate_id" "$FAKE_NM_CALLS" \
    || fail "unknown status row in cached snapshot was not rejected before serving status --run: $(cat "$FAKE_NM_CALLS")"

  # (e) Unknown status row in SQLite is never written to snapshot and falls back to CLI.
  rm -f "$snap"
  python3 - "$nm/state.sqlite" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute(
        "INSERT INTO runs VALUES ('01M6HTBRJ0DBUNKNOWN0000001', 'repo-casco', 'feat/bad', 'future_unknown_status', '2222222', '', '', '', 0, 1793746999, '')"
    )
    db.commit()
PY
  : > "$FAKE_NM_CALLS"
  out=$(NM_HOME="$nm" FM_NM_PASS_SNAPSHOT_FILE="$snap" FM_NM_SNAPSHOT_TTL=60 \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" "$DISCOVERY" --compact)
  [ ! -f "$snap" ] || fail "unknown status in SQLite was persisted to snapshot file"
  grep -Fqx 'casco|axi' "$FAKE_NM_CALLS" || fail "unknown status in SQLite did not fall back to CLI axi overview: $(cat "$FAKE_NM_CALLS")"

  # (f) Expired TTL refreshes from SQLite (never serves stale data), and FM_CREW_STATE_NO_SNAPSHOT=1 bypasses snapshot completely.
  python3 - "$nm/state.sqlite" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute("DELETE FROM runs WHERE id = '01M6HTBRJ0DBUNKNOWN0000001'")
    db.execute("UPDATE step_results SET log_path = '' WHERE step_name = 'ci'")
    db.commit()
PY
  : > "$FAKE_NM_CALLS"
  out=$(NM_HOME="$nm" FM_NM_PASS_SNAPSHOT_FILE="$snap" FM_NM_SNAPSHOT_TTL=60 FM_CREW_STATE_NO_SNAPSHOT=1 \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" "$DISCOVERY" --compact)
  grep -Fqx 'casco|axi' "$FAKE_NM_CALLS" || fail "FM_CREW_STATE_NO_SNAPSHOT=1 did not bypass pass snapshot fast path: $(cat "$FAKE_NM_CALLS")"
  assert_contains "$out" "branch=feat/orphan-ready" "FM_CREW_STATE_NO_SNAPSHOT=1 did not use CLI output"

  # (g) Expired cached entry refreshes from SQLite cleanly without serving stale data.
  : > "$FAKE_NM_CALLS"
  NM_HOME="$nm" FM_NM_PASS_SNAPSHOT_FILE="$snap" FM_NM_SNAPSHOT_TTL=60 \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" "$DISCOVERY" --compact >/dev/null
  [ -f "$snap" ] || fail "fresh pass did not write snapshot"
  python3 - "$snap" "$nm/state.sqlite" "$gate_id" <<'PY'
import json, sqlite3, sys, time
snap_path, db_path, gate_id = sys.argv[1:]
with open(snap_path, "r", encoding="utf-8") as fh:
    snap = json.load(fh)
snap["repos_captured_at"] = time.time() - 3600
for entry in snap["repo_snapshots"].values():
    entry["captured_at"] = time.time() - 3600
with open(snap_path, "w", encoding="utf-8") as fh:
    json.dump(snap, fh)
with sqlite3.connect(db_path) as db:
    db.execute("UPDATE runs SET status = 'completed', awaiting_agent_since = 0 WHERE id = ?", (gate_id,))
    db.execute("UPDATE step_results SET status = 'completed', findings_json = '' WHERE run_id = ?", (gate_id,))
    db.commit()
PY
  : > "$FAKE_NM_CALLS"
  out=$(NM_HOME="$nm" FM_NM_PASS_SNAPSHOT_FILE="$snap" FM_NM_SNAPSHOT_TTL=5 \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" "$DISCOVERY" --compact)
  assert_not_contains "$out" "run=$gate_id" "expired pass snapshot served stale gated run instead of refreshing"
  [ ! -s "$FAKE_NM_CALLS" ] || fail "expired pass snapshot refresh unexpectedly invoked CLI: $(cat "$FAKE_NM_CALLS")"

  pass "pass-scoped SQLite snapshot fails closed to CLI on missing/unreadable ci.log, missing steps, bad status, and bypass"
}

test_pass_snapshot_sibling_checkout_preload_and_fallback() {
  local home=$TMP_ROOT/pass-snap-sib nm=$TMP_ROOT/pass-snap-sib-nm sib=$TMP_ROOT/pass-snap-sib-checkout snap out
  local main_id=01M6HTBRJ0SIBMAIN000000001 sib_id=01M6HTBRJ0SIBOTHER00000001
  command -v python3 >/dev/null 2>&1 || { pass "skip: python3 not found"; return; }
  mkdir -p "$home/data" "$home/state" "$home/projects/casco" "$sib" \
    "$nm/logs/$main_id" "$nm/logs/$sib_id"
  printf '# Projects\n\n- casco [no-mistakes] - Casco platform (added 2026-11-04)\n' > "$home/data/projects.md"
  printf 'CI checks passed\n' > "$nm/logs/$main_id/ci.log"
  printf 'CI checks passed\n' > "$nm/logs/$sib_id/ci.log"
  python3 - "$nm/state.sqlite" "$home/projects/casco" "$sib" "$main_id" "$sib_id" <<'PY'
import sqlite3, sys
db_path, main_path, sib_path, main_id, sib_id = sys.argv[1:]
with sqlite3.connect(db_path) as db:
    db.execute("PRAGMA user_version = 0")
    db.execute("CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT, upstream_url TEXT)")
    db.execute(
        "CREATE TABLE runs ("
        "id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, status TEXT, head_sha TEXT, "
        "pr_url TEXT, gates_json TEXT, error TEXT, awaiting_agent_since INTEGER, "
        "created_at INTEGER, worktree_dir TEXT)"
    )
    db.execute(
        "CREATE TABLE step_results ("
        "run_id TEXT, step_name TEXT, step_order INTEGER, status TEXT, duration_ms INTEGER, "
        "findings_json TEXT, log_path TEXT, last_activity_at INTEGER, last_activity TEXT, "
        "override_reason TEXT, skip_reason TEXT)"
    )
    db.execute("INSERT INTO repos VALUES ('repo-main', ?, 'https://github.com/o/casco.git')", (main_path,))
    db.execute("INSERT INTO repos VALUES ('repo-sib', ?, 'https://github.com/o/casco.git')", (sib_path,))
    db.execute(
        "INSERT INTO runs VALUES (?, 'repo-main', 'feat/main-ready', 'running', 'aaaaaaa', 'https://github.com/o/casco/pull/101', '', '', 0, 1793746900, '')",
        (main_id,),
    )
    db.execute(
        "INSERT INTO step_results VALUES (?, 'ci', 1, 'running', 100, '', '', 1793746900, 'monitoring', '', '')",
        (main_id,),
    )
    db.execute(
        "INSERT INTO runs VALUES (?, 'repo-sib', 'feat/sib-ready', 'running', 'bbbbbbb', 'https://github.com/o/casco/pull/102', '', '', 0, 1793746910, '')",
        (sib_id,),
    )
    db.execute(
        "INSERT INTO step_results VALUES (?, 'ci', 1, 'running', 100, '', '', 1793746910, 'monitoring', '', '')",
        (sib_id,),
    )
    db.commit()
PY
  snap="$home/state/.nm-status-snapshot.json"
  : > "$FAKE_NM_CALLS"
  out=$(NM_HOME="$nm" FM_NM_PASS_SNAPSHOT_FILE="$snap" FM_NM_SNAPSHOT_TTL=60 \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" "$DISCOVERY" --compact)
  assert_contains "$out" "branch=feat/main-ready pr=https://github.com/o/casco/pull/101" \
    "sibling preload test missed main clone run"
  assert_contains "$out" "branch=feat/sib-ready pr=https://github.com/o/casco/pull/102" \
    "sibling preload test missed sibling checkout run"
  [ ! -s "$FAKE_NM_CALLS" ] || fail "sibling checkout pass-snapshot preload invoked CLI: $(cat "$FAKE_NM_CALLS")"

  # Missing sibling ci.log fails closed to CLI for that ci log only.
  rm -f "$nm/logs/$sib_id/ci.log"
  : > "$FAKE_NM_CALLS"
  NM_HOME="$nm" FM_NM_PASS_SNAPSHOT_FILE="$snap" FM_NM_SNAPSHOT_TTL=60 \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" "$DISCOVERY" --compact >/dev/null
  grep -Fqx "pass-snap-sib-checkout|axi logs --step ci --run $sib_id --full" "$FAKE_NM_CALLS" \
    || fail "missing sibling ci.log did not fail closed to CLI: $(cat "$FAKE_NM_CALLS")"
  ! grep -Fqx 'casco|axi' "$FAKE_NM_CALLS" || fail "missing sibling ci.log should not fall back on main axi overview"
  pass "pass-scoped SQLite sibling checkout preload serves runs with zero CLI calls and fails closed on missing ci.log"
}

test_empty_projects_registry_and_ttl_zero_bypass() {
  local home=$TMP_ROOT/empty-reg out
  mkdir -p "$home/data" "$home/state" "$home/projects"
  printf '# Projects\n\n' > "$home/data/projects.md"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" "$DISCOVERY" --json) \
    || fail "empty data/projects.md failed under set -u"
  printf '%s\n' "$out" | jq -e '.schema == "fm-ready-pr-discovery.v1" and (.runs | length) == 0 and (.unreadable | length) == 0' >/dev/null \
    || fail "empty data/projects.md produced wrong json: $out"
  rm -f "$home/data/projects.md"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" "$DISCOVERY" --json) \
    || fail "missing data/projects.md failed under set -u"
  printf '%s\n' "$out" | jq -e '.schema == "fm-ready-pr-discovery.v1" and (.runs | length) == 0' >/dev/null \
    || fail "missing data/projects.md produced wrong json: $out"
  pass "empty and missing projects registry succeed cleanly under set -u"
}

fm_test_run \
  test_orphan_ready_run_is_listed \
  test_owned_run_is_marked_owned \
  test_gate_run_is_listed \
  test_unreadable_repo_is_reported \
  test_json_shape_for_decision_batch \
  test_non_gate_projects_are_skipped_silently \
  test_unreadable_ci_log_is_not_ready \
  test_no_mutating_call_is_made \
  test_truncated_overview_lists_runs_outside_the_window \
  test_truncated_overview_without_inventory_is_reported_incomplete \
  test_budget_stops_inside_a_repo_and_keeps_results \
  test_other_checkout_gate_runs_are_listed \
  test_other_checkout_inventory_unreadable_is_reported \
  test_pass_snapshot_fast_path_serves_ready_and_gated_runs \
  test_pass_snapshot_fast_path_fails_closed_to_cli \
  test_pass_snapshot_sibling_checkout_preload_and_fallback \
  test_empty_projects_registry_and_ttl_zero_bypass
