#!/usr/bin/env bash
# Behavior tests for the bearings projection wrapper over fm-fleet-snapshot.sh.
# Covers the output/token bound, TOON/JSON parity, the local-only default (zero
# GitHub/network calls), the --include-prs opt-in path, graceful degradation on a
# partial PR-fetch failure, end-to-end unresolved-decision durability, and current
# report pointers.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
# shellcheck disable=SC1091
. "$ROOT/bin/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
# shellcheck disable=SC1091
. "$ROOT/bin/fm-tasks-axi-lib.sh"

BEARINGS="$ROOT/bin/fm-bearings-snapshot.sh"
TASKS_AXI_BIN=$(command -v tasks-axi || true)
TMP_ROOT=$(fm_test_tmproot fm-bearings)
# Keep disposable homes outside the snapshot's fixture repo boundary even when
# TMPDIR is inside an isolated source worktree.
FM_ROOT_OVERRIDE="$TMP_ROOT/fixture-root"
mkdir -p "$FM_ROOT_OVERRIDE"
export FM_ROOT_OVERRIDE

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

# A fakebin that stubs the local tools the canonical snapshot may reach for, plus a
# gh/gh-axi that RECORDS every call to $NET_LOG so a test can prove the default path
# makes no network call. gh returns one fixture open PR keyed to the ship task.
make_fakebin() {  # <dir>
  local fb
  fb=$(fm_fakebin "$1")
  cat > "$fb/no-mistakes" <<'SH'
#!/usr/bin/env bash
[ "${FAKE_NM_SLEEP:-0}" = 1 ] && sleep 30
exit 0
SH
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message) case "$*" in *dead-*) exit 1 ;; *) printf '%%1\n' ;; esac ;;
  list-windows)
    sed -n 's/^window=[^:]*://p' "${FM_HOME:?}"/state/*.meta 2>/dev/null \
      | grep -v 'dead-' || true
    exit 0 ;;
  capture-pane)
    case "$*" in
      *fm-domain-alpha*) printf 'stale terminal summary: Phase 7 started\n> \n' ;;
      *) printf 'all quiet\n> \n' ;;
    esac
    ;;
esac
exit 0
SH
  cat > "$fb/gh" <<'SH'
#!/usr/bin/env bash
echo "gh $*" >> "$NET_LOG"
if [ "${FAKE_GH_FAIL:-0}" = 1 ]; then exit 1; fi
if [ "${FAKE_GH_SLEEP:-0}" = 1 ]; then sleep 30; fi
if [ "${FAKE_GH_MANY:-0}" = 1 ]; then
  cat <<'JSON'
[{"number":1,"title":"One","url":"https://github.com/acme/repo/pull/1","headRefName":"fm/one","reviewDecision":"","mergeable":"MERGEABLE","statusCheckRollup":[]},{"number":2,"title":"Two","url":"https://github.com/acme/repo/pull/2","headRefName":"fm/two","reviewDecision":"","mergeable":"MERGEABLE","statusCheckRollup":[]},{"number":3,"title":"Three","url":"https://github.com/acme/repo/pull/3","headRefName":"fm/three","reviewDecision":"","mergeable":"MERGEABLE","statusCheckRollup":[]}]
JSON
  exit 0
fi
cat <<'JSON'
[{"number":9,"title":"Ship the thing","url":"https://github.com/kunchenguid/firstmate/pull/9","headRefName":"fm/ship-task","reviewDecision":"APPROVED","mergeable":"MERGEABLE","statusCheckRollup":[{"conclusion":"SUCCESS","status":"COMPLETED"}]}]
JSON
SH
  cat > "$fb/gh-axi" <<'SH'
#!/usr/bin/env bash
echo "gh-axi $*" >> "$NET_LOG"
[ "${FAKE_GH_FAIL:-0}" = 1 ] && exit 1
exit 0
SH
  cat > "$fb/curl" <<'SH'
#!/usr/bin/env bash
echo "curl $*" >> "$NET_LOG"
exit 1
SH
  chmod +x "$fb/no-mistakes" "$fb/tmux" "$fb/gh" "$fb/gh-axi" "$fb/curl"
  printf '%s\n' "$fb"
}

make_home() {  # <name>
  local home=$TMP_ROOT/$1
  mkdir -p "$home/state" "$home/data" "$home/projects" "$home/config"
  printf '%s\n' "$home"
}

record_claude_state() {  # <state-dir> <id> <busy|idle>
  local state=$1 id=$2 semantic_state=$3 gen event
  case "$semantic_state" in
    busy) event=user-prompt-submit ;;
    idle) event=stop ;;
    *) fail "unsupported semantic fixture state: $semantic_state" ;;
  esac
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" "$id")
  "$ROOT/bin/fm-busy-event.sh" apply "$state" "$id" "$semantic_state" --gen "$gen" \
    --source claude-hook --event "$event"
}

fixture_mate_home() {  # <parent-home>
  printf '%s/%s-secondmate-home\n' "$TMP_ROOT" "$(basename "$1")"
}

# Standard fixture: a ship task with a recorded PR, a scout task with a report, a
# secondmate with a MASKED open decision (needs-decision then a later unrelated
# done), and a backlog with a superseded queued item.
write_fixture() {  # <home>
  local home=$1 mate
  mate=$(fixture_mate_home "$home")
  mkdir -p "$home/projects/ship-wt" "$home/data/scout-x" "$mate/data" "$mate/state" "$mate/config" "$mate/projects" "$mate/bin"
  printf '# Firstmate fixture\n' > "$mate/AGENTS.md"
  printf 'mate\n' > "$mate/.fm-secondmate-home"
  printf -- '- mate - fixture domain (home: %s; scope: fixture work; projects: firstmate; added 2026-07-11)\n' \
    "$mate" > "$home/data/secondmates.md"
  cat > "$home/data/backlog.md" <<EOF
## In flight
- [ ] ship-task - Ship the thing (repo: firstmate) (kind: ship) (since 2026-07-11)
- [ ] scout-x - Investigate the thing data/scout-x/report.md (repo: firstmate) (kind: scout) (since 2026-07-11)

## Queued
- [ ] live-gate - Real queued work blocked-by: ship-task (repo: firstmate) (kind: ship)
- [ ] dead-gate - Old conditional work (repo: firstmate) (kind: scout)
  NOT REQUIRED - superseded 2026-07-11; kept as reference only.

## Done
- [x] done-a - Landed thing https://github.com/kunchenguid/firstmate/pull/7 (repo: firstmate) (kind: ship) (merged 2026-07-10)
EOF
  printf '# Scout X\n' > "$home/data/scout-x/report.md"
  fm_write_meta "$home/state/ship-task.meta" \
    "window=firstmate:fm-ship-task" \
    "worktree=$home/projects/ship-wt" \
    "project=firstmate" \
    "harness=claude" \
    "kind=ship" \
    "mode=no-mistakes" \
    "pr=https://github.com/kunchenguid/firstmate/pull/9"
  record_claude_state "$home/state" ship-task busy
  printf 'working: building the thing\n' > "$home/state/ship-task.status"
  fm_write_meta "$home/state/scout-x.meta" \
    "window=firstmate:fm-scout-x" \
    "worktree=$home/projects/ship-wt" \
    "project=firstmate" \
    "harness=claude" \
    "kind=scout" \
    "mode=scout"
  record_claude_state "$home/state" scout-x idle
  printf 'done: report ready\n' > "$home/state/scout-x.status"
  fm_write_meta "$home/state/mate.meta" \
    "window=firstmate:fm-mate" \
    "worktree=$mate" \
    "project=$mate" \
    "harness=codex" \
    "kind=secondmate" \
    "mode=secondmate" \
    "home=$mate" \
    "projects=firstmate"
  printf 'needs-decision [key=race]: pick subscribe order\n' > "$home/state/mate.status"
  printf 'done: an unrelated subtask finished\n' >> "$home/state/mate.status"
  fm_write_meta "$home/state/external-wait.meta" \
    "window=firstmate:fm-external-wait" \
    "worktree=$home/projects/ship-wt" \
    "project=firstmate" \
    "harness=claude" \
    "kind=ship" \
    "mode=no-mistakes"
  record_claude_state "$home/state" external-wait idle
  printf 'paused: declared external-wait for upstream release\n' > "$home/state/external-wait.status"
  # The secondmate's OWN home backlog records a merge it managed. This lands in the
  # secondmate home, never the main backlog, so landed-work views only see it via the
  # bounded cross-home Done roll-up.
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
- [ ] mate - Decide subscription order (repo: firstmate) (kind: ship) (since 2026-07-11)

## Queued
- [ ] mate-decision-race - Choose subscription order (repo: firstmate) (kind: captain) (hold: captain choice pending) (hold-kind: captain)

## Done
- [x] mate-landed - Secondmate-managed fix https://github.com/kunchenguid/firstmate/pull/50 (repo: firstmate) (kind: ship) (merged 2026-07-11)
EOF
  mkdir -p "$mate/projects/mate"
  fm_write_meta "$mate/state/mate.meta" \
    "window=firstmate:fm-mate" "worktree=$mate/projects/mate" "project=firstmate" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$mate/state" mate idle
  printf 'needs-decision [key=race]: pick subscribe order\n' > "$mate/state/mate.status"
}

refresh_local_secondmate_ledgers() {  # <parent-home>
  local parent=$1 registry line mate refresh_path=$PATH
  registry="$parent/data/secondmates.md"
  [ -f "$registry" ] && [ -r "$registry" ] || return 0
  # Once this fixture's fake backend exists, ledger production must use it too;
  # otherwise child state depends on whether the CI host has a live tmux server.
  [ ! -x "$parent/fakebin/tmux" ] || refresh_path="$parent/fakebin:$refresh_path"
  while IFS= read -r line || [ -n "$line" ]; do
    secondmate_registry_parse_line "$line" || continue
    [ "$SECONDMATE_REGISTRY_REMOTE" -eq 0 ] || continue
    mate=$SECONDMATE_REGISTRY_HOME
    [ -f "$mate/.fm-secondmate-home" ] && [ -f "$mate/AGENTS.md" ] \
      && [ -d "$mate/bin" ] && [ -d "$mate/data" ] && [ -d "$mate/state" ] || continue
    PATH="$refresh_path" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$mate" \
      FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z FM_SNAPSHOT_NOW_EPOCH=1783792800 \
      "$ROOT/bin/fm-home-summary-refresh.sh" >/dev/null 2>&1 || true
  done < "$registry"
}

run() {  # <home> <fakebin> <args...>
  local home=$1 fakebin=$2; shift 2
  case " $* " in
    *" --all-landed "*) PATH="$fakebin:$PATH" FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME=0 refresh_local_secondmate_ledgers "$home" ;;
    *) PATH="$fakebin:$PATH" refresh_local_secondmate_ledgers "$home" ;;
  esac
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-11T18:00:00Z NET_LOG="$home/net.log" "$BEARINGS" "$@"
}

run_captain() {  # <home> <fakebin> <command args...>
  local home=$1 fakebin=$2
  shift 2
  PATH="$fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_ROOT_OVERRIDE="$ROOT" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-hold.sh" "$@"
}

write_remote_home_summary() {  # <remote-home> <generated-epoch>
  local home=$1 epoch=$2
  mkdir -p "$home/state"
  jq -n --arg home "$home" --argjson epoch "$epoch" '{
    schema:"fm-secondmate-home-summary.v1",
    hold_classifier_schema:"fm-captain-hold-buckets.v1",
    generated:"2026-09-01T22:00:00Z",generated_epoch:$epoch,home:$home,
    valid:true,reason:null,invalidity:{kind:null,ids:[]},state:"captain_decision",
    active_children:[],
    decisions_open:[
      {id:"remote-parked",key:"remote-parked",verb:"captain-hold",summary:"Remote parked hold",reason:"parked",hold_until:null,hold_bucket:"live",hold_age_days:null,source:"backlog"},
      {id:"remote-aged",key:"remote-aged",verb:"captain-hold",summary:"Remote aged hold",reason:"choose a route",hold_until:null,hold_bucket:"aged",hold_age_days:40,source:"backlog"}
    ],holds:[],
    queued:[
      {id:"remote-parked",title:"Remote parked hold",blocked_by:null,blocked_by_ids:[],unresolved_blocker_ids:[],blocked_reason:null,hold_reason:"parked",hold_kind:"captain",hold_until:null,hold_bucket:"live",hold_age_days:null,captain_actionable:true,repo:"firstmate",kind:"captain"},
      {id:"remote-aged",title:"Remote aged hold",blocked_by:null,blocked_by_ids:[],unresolved_blocker_ids:[],blocked_reason:null,hold_reason:"choose a route",hold_kind:"captain",hold_until:null,hold_bucket:"aged",hold_age_days:40,captain_actionable:false,repo:"firstmate",kind:"captain"}
    ],landed:[],endpoints:[],
    counts:{active_children:0,decisions_open:2,holds:0,queued:2,landed:0,endpoints:0},omitted:[]
  }' > "$home/state/home-summary.json"
}

make_remote_ledger_fleet() {  # <parent-home> <count>
  local parent=$1 count=$2 i id remote_home
  mkdir -p "$parent/data" "$parent/state" "$parent/config" "$parent/projects"
  : > "$parent/data/backlog.md"
  : > "$parent/data/secondmates.md"
  i=1
  while [ "$i" -le "$count" ]; do
    id="ledger-$i"
    remote_home="$TMP_ROOT/remote-ledger-home-$i"
    mkdir -p "$remote_home/state"
    remote_home=$(cd "$remote_home" && pwd -P)
    printf -- '- %s - ledger fixture (host: host-%s; root: /remote/root; home: %s; scope: fixture; projects: sample; added 2026-09-01)\n' \
      "$id" "$i" "$remote_home" >> "$parent/data/secondmates.md"
    fm_write_meta "$parent/state/$id.meta" \
      "kind=secondmate" "mode=secondmate" "harness=pi" \
      "remote_host=host-$i" "remote_root=/remote/root" "home=$remote_home"
    write_remote_home_summary "$remote_home" 1000
    i=$((i + 1))
  done
}

make_remote_ledger_ssh() {  # <dir>
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/fake-ssh" <<'SH'
#!/usr/bin/env bash
set -u
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
shift 2
remote_home=$(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$3")
args=()
while IFS= read -r -d '' arg; do args+=("$arg"); done \
  < <(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$4")
printf '%s\t%s\n' "$remote_home" "${args[0]:-}" >> "$FM_TEST_LEDGER_CALL_LOG"
if [ -f "$remote_home/state/slow-ledger-read" ]; then
  active_marker="$FM_TEST_LEDGER_ACTIVE_DIR/collector-$$"
  : > "$active_marker"
  trap 'rm -f "$active_marker"' EXIT
  while [ ! -f "$FM_TEST_LEDGER_ACTIVE_DIR/overlap-proved" ]; do
    set -- "$FM_TEST_LEDGER_ACTIVE_DIR"/collector-*
    if [ "$#" -ge 5 ] && [ -e "$1" ]; then
      : > "$FM_TEST_LEDGER_ACTIVE_DIR/overlap-proved"
      break
    fi
    sleep 0.05
  done
  sleep 30 &
  sleeper=$!
  printf '%s %s\n' "$$" "$sleeper" >> "$FM_TEST_LEDGER_PID_LOG"
  wait "$sleeper"
fi
case "${args[0]:-}" in
  fm-remote-file.sh)
    [ -f "$remote_home/state/home-summary.json" ] || exit 1
    if [ -f "$remote_home/state/unbounded-ledger-read" ]; then
      yes x
    else
      cat "$remote_home/state/home-summary.json"
    fi
    ;;
  *) exit 91 ;;
esac
SH
  chmod +x "$fb/fake-ssh"
  printf '%s\n' "$fb"
}

run_remote_ledger_bearings() {  # <parent-home> <fakebin> <epoch>
  local parent=$1 fakebin=$2 epoch=$3
  # Allow process startup on loaded hosts; the 30-second fake reads still
  # exceed this shared deadline and must be cancelled.
  FM_HOME="$parent" FM_ROOT_OVERRIDE="$ROOT" FM_SSH_BIN="$fakebin/fake-ssh" \
    FM_TEST_LEDGER_CALL_LOG="$parent/ledger-calls.log" \
    FM_TEST_LEDGER_PID_LOG="$parent/ledger-pids.log" \
    FM_TEST_LEDGER_ACTIVE_DIR="$parent/ledger-active" \
    FM_SNAPSHOT_CACHE_DIR="$parent/state/summary-cache" \
    FM_SNAPSHOT_BUDGET=15 FM_SNAPSHOT_NOW_EPOCH="$epoch" \
    FM_BEARINGS_NOW=2026-09-01T22:00:00Z "$BEARINGS" --json
}

# End-to-end Domain Alpha regression fixture.
# The parent event claims Phase 7 started, while the registered home has no child
# metadata, every sample-rollout item is Done, and only an external legal hold remains.
write_domain_alpha_fixture() {  # <parent-home> <secondmate-home>
  local home=$1 mate=$2 i
  mkdir -p "$mate/state" "$mate/data" "$mate/config" "$mate/projects" "$mate/bin"
  printf '# Firstmate fixture\n' > "$mate/AGENTS.md"
  printf 'domain-alpha\n' > "$mate/.fm-secondmate-home"
  printf -- '- domain-alpha - sample rollout (home: %s; scope: sample rollout and legal release; projects: sample; added 2026-07-13)\n' \
    "$mate" > "$home/data/secondmates.md"
  fm_write_secondmate_meta "$home/state/domain-alpha.meta" "$mate" "firstmate:fm-domain-alpha" sample
  printf 'working [key=phase7]: Phase 7 started\n' > "$home/state/domain-alpha.status"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] legal-release - Release approval blocked-by: external-legal - external legal dependency (repo: sample) (kind: ship)

## Done
EOF
  i=1
  while [ "$i" -le 7 ]; do
    printf -- '- [x] phase%s - Sample rollout Phase %s (repo: sample) (kind: ship) (done 2026-07-%02d)\n' \
      "$i" "$i" "$i" >> "$mate/data/backlog.md"
    i=$((i + 1))
  done
  refresh_local_secondmate_ledgers "$home"
}

# This is the Domain Alpha failure shape exactly: the structured home says Phase 7 is Done
# and no child is active, so the stale parent event must never become Underway.
test_domain_alpha_stale_parent_event_does_not_become_current_work() {
  local home mate fakebin json canonical
  home=$(make_home domain-alpha-parent)
  mate="$TMP_ROOT/domain-alpha-home"
  write_domain_alpha_fixture "$home" "$mate"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  json=$(FAKE_GH_FAIL=1 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.in_flight | any(.[]; .id == "domain-alpha") | not)
      and (.secondmates | any(.[];
        .id == "domain-alpha"
          and .state == "externally_held"
          and .provenance == "structured-home"
          and .freshness == "fresh"
          and .contradiction == true))
      and (.gates | any(.[]; .id == "legal-release" and .owner == "domain-alpha"))
      and (.landed | any(.[]; .id == "phase7" and .owner == "domain-alpha"))
  ' >/dev/null || fail "stale parent Phase 7 event overrode authoritative Domain Alpha state: $json"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_NOW_EPOCH=1783792800 FM_SNAPSHOT_TERMINAL_LINES=2 FM_SNAPSHOT_TERMINAL_BYTES=64 \
    NET_LOG="$home/net.log" FAKE_GH_FAIL=1 "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "domain-alpha")
    | .provenance.selected == "structured-home"
      and .freshness.status == "fresh"
      and .parent_event.age_seconds == null
      and (.parent_event | has("emitted_at_epoch") | not)
      and .terminal_evidence.provenance == "parent-direct-report-terminal"
      and .terminal_evidence.trust == "untrusted-supplement"
      and .terminal_evidence.captured == true
      and .terminal_evidence.lines == 2
      and .terminal_evidence.bytes <= 64
      and (.terminal_evidence | has("content") | not)
      and .terminal_evidence.event_note_seen == true
      and .terminal_evidence.contradiction == true
      and .contradiction == true
  ' >/dev/null || fail "bounded terminal contradiction evidence was not labeled and subordinate: $canonical"
  [ ! -s "$home/net.log" ] || fail "Domain Alpha structured-home read made a network call: $(cat "$home/net.log")"
  pass "Domain Alpha structured state overrides a stale parent Phase 7 event"
}

test_gnu_stat_uses_file_formats_without_bsd_fallback_pollution() {
  local home mate fakebin canonical stat_log
  home=$(make_home gnu-stat-parent)
  mate="$TMP_ROOT/gnu-stat-home"
  write_domain_alpha_fixture "$home" "$mate"
  fakebin=$(make_fakebin "$home")
  stat_log="$home/stat.log"
  cat > "$fakebin/uname" <<'SH'
#!/usr/bin/env bash
printf 'Linux\n'
SH
  cat > "$fakebin/stat" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STAT_LOG"
case "$1 $2" in
  '-c %a') printf '600\n' ;;
  '-c %Y') printf '1783792800\n' ;;
  '-c %s') LC_ALL=C wc -c < "$3" | tr -d ' ' ;;
  -f\ *)
    printf '  File: "%s"\nBlocks: Total: 1\n' "$2"
    exit 1
    ;;
  *) exit 2 ;;
esac
SH
  chmod +x "$fakebin/uname" "$fakebin/stat"
  canonical=$(PATH="$fakebin:$PATH" STAT_LOG="$stat_log" FM_HOME="$home" \
    FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z FM_SNAPSHOT_NOW_EPOCH=1783792800 \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "domain-alpha")
    | .provenance.selected == "structured-home"
      and .parent_event.activity_scan.available == true
  ' >/dev/null || fail "GNU stat fixture corrupted the authoritative secondmate summary: $canonical"
  assert_contains "$(cat "$stat_log")" '-c %a' "GNU registry mode must use stat -c"
  assert_contains "$(cat "$stat_log")" '-c %Y' "GNU status-observation mtime must use stat -c"
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "domain-alpha")
    | .parent_event.age_seconds == null and (.parent_event | has("emitted_at_epoch") | not)
  ' >/dev/null || fail "legacy event acquired an age from GNU stat"
  assert_contains "$(cat "$stat_log")" '-c %s' "GNU parent-event size must use stat -c"
  if grep -q '^-f ' "$stat_log"; then
    fail "GNU snapshot invoked BSD stat -f before its GNU file reads: $(cat "$stat_log")"
  fi
  pass "GNU stat file reads select -c without BSD filesystem-report pollution"
}

test_parent_activity_evidence_is_bounded_and_disclosed() {
  local home mate fakebin canonical json i
  home=$(make_home bounded-parent-activity)
  mate="$TMP_ROOT/bounded-parent-activity-home"
  write_domain_alpha_fixture "$home" "$mate"
  : > "$home/state/domain-alpha.status"
  i=1
  while [ "$i" -le 6 ]; do
    printf 'working [key=phase%s]: Phase %s started\n' "$i" "$i" >> "$home/state/domain-alpha.status"
    i=$((i + 1))
  done
  fakebin=$(make_fakebin "$home")
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_PARENT_ACTIVITY_LINES=4 FM_SNAPSHOT_PARENT_ACTIVITY_BYTES=4096 \
    FM_SNAPSHOT_PARENT_ACTIVITIES=2 "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "domain-alpha")
    | .parent_event.activity_scan.available == true
      and .parent_event.activity_scan.input_truncated == true
      and .parent_event.activity_scan.retained_truncated == true
      and .parent_event.activity_scan.lines_in_window == 4
      and .parent_event.activity_scan.records_in_window == 4
      and .parent_event.activity_scan.reasons == ["line_limit", "activity_limit"]
      and (.parent_event.open_activities | map(.key)) == ["phase5", "phase6"]
  ' >/dev/null || fail "parent activity evidence was not bounded and disclosed: $canonical"
  json=$(FM_SNAPSHOT_PARENT_ACTIVITY_LINES=4 FM_SNAPSHOT_PARENT_ACTIVITY_BYTES=4096 \
    FM_SNAPSHOT_PARENT_ACTIVITIES=2 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    .omitted | any(.surface == "secondmate parent activity evidence truncated for 1 record(s)")
  ' >/dev/null || fail "bearings did not disclose bounded parent activity evidence: $json"
  pass "parent activity evidence is bounded and disclosed"
}

test_active_child_overrides_old_parent_event() {
  local home mate fakebin json canonical
  home=$(make_home active-child-parent)
  mate="$TMP_ROOT/active-child-home"
  write_domain_alpha_fixture "$home" "$mate"
  mkdir -p "$mate/projects/phase8"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
- [ ] phase8 - Sample rollout Phase 8 (repo: sample) (kind: ship) (since 2026-07-13)

## Queued

## Done
- [x] phase7 - Sample rollout Phase 7 (repo: sample) (kind: ship) (done 2026-07-12)
EOF
  fm_write_meta "$mate/state/phase8.meta" \
    "window=firstmate:fm-phase8" "worktree=$mate/projects/phase8" "project=sample" \
    "harness=codex" "kind=ship" "mode=no-mistakes"
  printf 'working [key=phase8]: implementing Phase 8 parity\nneeds-decision [key=release]: choose release A or B\n' \
    > "$mate/state/phase8.status"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.[]; .id == "domain-alpha" and .state != "captain_decision"
      and (.doing | contains("release A or B") | not)))
      and (.decisions_open | any(.owner == "domain-alpha") | not)
  ' >/dev/null || fail "status-only child decision leaked into Bearings: $json"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "domain-alpha") | .endpoints[] | select(.id == "phase8")
    | .endpoint.status == "unknown"
      and .endpoint.exists == true
      and .endpoint.freshness == "fresh"
      and .endpoint.observed_at == "2026-07-11T18:00:00Z"
  ' >/dev/null || fail "child endpoint observation lacked bounded current freshness: $canonical"
  pass "Bearings excludes a status-only child decision"
}

test_structured_child_decision_reaches_captains_call() {
  local home mate fakebin json
  home=$(make_home child-decision-parent)
  mate="$TMP_ROOT/child-decision-home"
  write_domain_alpha_fixture "$home" "$mate"
  mkdir -p "$mate/projects/phase8"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
- [ ] phase8 - Sample rollout Phase 8 (repo: sample) (kind: ship) (since 2026-07-13)

## Queued
- [ ] phase8-decision-release - Choose sample release (repo: sample) (kind: captain) (hold: captain release choice pending) (hold-kind: captain)

## Done
- [x] phase7 - Sample rollout Phase 7 (repo: sample) (kind: ship) (done 2026-07-12)
EOF
  fm_write_meta "$mate/state/phase8.meta" \
    "window=firstmate:fm-phase8" "worktree=$mate/projects/phase8" "project=sample" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$mate/state" phase8 idle
  printf 'needs-decision [key=release]: choose release A or B\n' > "$mate/state/phase8.status"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.[]; .id == "domain-alpha" and .state == "captain_decision"))
      and (.decisions_open | any(.[]; .id == "domain-alpha/phase8-decision-release"
        and .key == "phase8-decision-release" and .verb == "captain-hold"))
      and (.in_flight | any(.[]; .id == "domain-alpha") | not)
  ' >/dev/null || fail "structured child captain hold did not reach Captain Call: $json"
  pass "a structured child captain hold reaches Captain's Call"
}

make_valid_secondmate_home() {  # <id> <home>
  local id=$1 home=$2
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$home/bin"
  printf '# Firstmate fixture\n' > "$home/AGENTS.md"
  printf '%s\n' "$id" > "$home/.fm-secondmate-home"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
}

append_secondmate_registry() {  # <parent> <id> <home>
  printf -- '- %s - fixture domain (home: %s; scope: fixture; projects: sample; added 2026-07-13)\n' \
    "$2" "$3" >> "$1/data/secondmates.md"
}

append_landed_row() {  # <secondmate-home> <id> <title> <date>
  printf -- '- [x] %s - %s (repo: firstmate) (kind: ship) (merged %s)\n' \
    "$2" "$3" "$4" >> "$1/data/backlog.md"
}

make_landed_secondmate() {  # <parent> <id>
  local parent=$1 id=$2 mate
  mate="$TMP_ROOT/$(basename "$parent")-$id-home"
  make_valid_secondmate_home "$id" "$mate"
  append_secondmate_registry "$parent" "$id" "$mate"
  printf '%s\n' "$mate"
}

write_parent_secondmate_event() {  # <parent> <id> <home> <note>
  fm_write_secondmate_meta "$1/state/$2.meta" "$3" "firstmate:fm-$2" sample
  printf 'working [key=%s]: %s\n' "$2" "$4" > "$1/state/$2.status"
}

test_bad_secondmate_homes_never_revive_parent_work() {
  local home fakebin missing invalid unreadable malformed unknown_child wt json
  home=$(make_home bad-homes)
  : > "$home/data/secondmates.md"
  missing="$TMP_ROOT/missing-home"
  invalid="$TMP_ROOT/invalid-home"
  unreadable="$TMP_ROOT/unreadable-home"
  malformed="$TMP_ROOT/malformed-home"
  unknown_child="$TMP_ROOT/unknown-child-home"

  append_secondmate_registry "$home" missing "$missing"

  make_valid_secondmate_home invalid "$invalid"
  printf 'someone-else\n' > "$invalid/.fm-secondmate-home"
  append_secondmate_registry "$home" invalid "$invalid"
  write_parent_secondmate_event "$home" invalid "$invalid" "old invalid work"

  make_valid_secondmate_home unreadable "$unreadable"
  chmod 000 "$unreadable/data"
  append_secondmate_registry "$home" unreadable "$unreadable"
  write_parent_secondmate_event "$home" unreadable "$unreadable" "old unreadable work"

  make_valid_secondmate_home malformed "$malformed"
  printf '## In flight\nthis current row is not structured\n' > "$malformed/data/backlog.md"
  append_secondmate_registry "$home" malformed "$malformed"
  write_parent_secondmate_event "$home" malformed "$malformed" "old malformed work"

  make_valid_secondmate_home unknown-child "$unknown_child"
  wt="$unknown_child/projects/slow"
  fm_git_init_commit "$wt"
  git -C "$wt" checkout -q -b fm/slow
  printf '## In flight\n- [ ] slow - Slow child (repo: sample) (kind: ship) (since 2026-07-13)\n\n## Queued\n\n## Done\n' > "$unknown_child/data/backlog.md"
  fm_write_meta "$unknown_child/state/slow.meta" \
    "window=firstmate:fm-slow" "worktree=$wt" "project=sample" \
    "harness=codex" "kind=ship" "mode=no-mistakes"
  append_secondmate_registry "$home" unknown-child "$unknown_child"
  write_parent_secondmate_event "$home" unknown-child "$unknown_child" "old unknown work"

  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  chmod 700 "$unreadable/data"
  printf '%s' "$json" | jq -e '
    (.secondmates | length) == 5
      and all(.secondmates[]; .state == "unknown")
      and (.in_flight | map(.id) | all(. != "invalid" and . != "unreadable" and . != "malformed" and . != "unknown-child"))
      and (.secondmates | any(.[]; .id == "missing" and .provenance == "unknown"
        and .freshness == "unknown" and (.reason | contains("invalid home"))))
      and ([.secondmates[] | select(.id == "invalid" or .id == "unreadable" or .id == "malformed")]
        | all(.provenance == "parent-event-fallback" and .freshness == "historical-event"))
      and (.secondmates | any(.[]; .id == "unknown-child" and .provenance == "structured-home"
        and .freshness == "fresh"))
      and (.secondmates | any(.[]; .id == "invalid" and (.reason | contains("marked for"))))
      and (.secondmates | any(.[]; .id == "unreadable" and (.reason | test("invalid home|unreadable"))))
      and (.secondmates | any(.[]; .id == "malformed" and (.reason | contains("unstructured current backlog row"))))
      and (.secondmates | any(.[]; .id == "unknown-child" and (.reason | contains("child current state unavailable"))))
      and ([.secondmate_reconcile[].id] == ["malformed", "unknown-child"])
      and (.secondmate_reconcile[0].kind == "unstructured_current")
      and (.secondmate_reconcile[1].kind == "child_current_unavailable")
  ' >/dev/null || fail "bad home outcomes revived stale work or lacked provenance: $json"
  pass "missing, invalid, unreadable, malformed, and unavailable-child homes stay explicit unknowns"
}

test_oversized_secondmate_summary_stays_strict_unknown() {
  local home mate fakebin json i
  home=$(make_home oversized-home)
  mate="$TMP_ROOT/oversized-secondmate-home"
  make_valid_secondmate_home oversized "$mate"
  append_secondmate_registry "$home" oversized "$mate"
  fm_write_secondmate_meta "$home/state/oversized.meta" "$mate" "firstmate:fm-oversized" sample
  printf 'working [key=old]: stale parent activity\n' > "$home/state/oversized.status"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  i=1
  while [ "$i" -le 30 ]; do
    printf -- '- [x] landed-%02d - Bounded landed fixture %02d (repo: sample) (kind: ship) (done 2026-07-01)\n' \
      "$i" "$i" >> "$mate/data/backlog.md"
    i=$((i + 1))
  done
  fakebin=$(make_fakebin "$home")
  json=$(FM_SNAPSHOT_SECONDMATE_MAX_BYTES=512 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.id == "oversized" and .state == "unknown"
      and .provenance == "parent-event-fallback"
      and (.reason | contains("exceeded byte limit"))))
      and (.in_flight | any(.id == "oversized") | not)
      and (.decisions_open | any(.owner == "oversized") | not)
      and (.landed | any(.owner == "oversized") | not)
  ' >/dev/null || fail "oversized summary revived or retained unvalidated surfaces: $json"
  pass "oversized ledgers stay strict unknown"
}

test_secondmate_and_child_bounds_are_disclosed() {
  local home fakebin id mate child json expanded canonical i
  home=$(make_home secondmate-bounds)
  : > "$home/data/secondmates.md"
  for id in a b c; do
    mate="$TMP_ROOT/bounds-$id"
    make_valid_secondmate_home "$id" "$mate"
    append_secondmate_registry "$home" "$id" "$mate"
  done
  mate="$TMP_ROOT/bounds-a"
  : > "$mate/data/backlog.md"
  printf '## In flight\n' >> "$mate/data/backlog.md"
  i=1
  while [ "$i" -le 3 ]; do
    child="child-$i"
    mkdir -p "$mate/projects/$child"
    printf -- '- [ ] %s - Active %s (repo: sample) (kind: ship) (since 2026-07-13)\n' "$child" "$child" >> "$mate/data/backlog.md"
    fm_write_meta "$mate/state/$child.meta" \
      "window=firstmate:fm-$child" "worktree=$mate/projects/$child" "project=sample" \
      "harness=claude" "kind=ship" "mode=no-mistakes"
    record_claude_state "$mate/state" "$child" busy
    printf 'working [key=%s]: active child %s\n' "$child" "$i" > "$mate/state/$child.status"
    i=$((i + 1))
  done
  printf '\n## Queued\n\n## Done\n' >> "$mate/data/backlog.md"
  fakebin=$(make_fakebin "$home")
  PATH="$fakebin:$PATH" FM_SNAPSHOT_SECONDMATE_CHILDREN=2 refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_SECONDMATES=2 FM_SNAPSHOT_SECONDMATE_CHILDREN=2 "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.total_registered == 3
      and .secondmate_current.shown == 2
      and .secondmate_current.truncated == 1
      and (.secondmate_current.records[] | select(.id == "a")
        | .counts.active_children == 3 and (.active_children | length) == 2
          and (.omitted | any(.surface == "active_children" and .count == 1)))
      and (.secondmate_current.records | any(.id == "b" and .current.state == "no_active_work"))
  ' >/dev/null || fail "canonical secondmate or child bounds were not enforced: $canonical"
  json=$(FM_SNAPSHOT_SECONDMATES=2 FM_SNAPSHOT_SECONDMATE_CHILDREN=2 FM_BEARINGS_SECONDMATES=1 \
    run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.secondmates | length) == 1
      and ([.in_flight[].id] | sort) == ["a/child-1", "a/child-2"]
      and ([.omitted[].surface] | any(test("secondmate a active children omitted by snapshot bound: 1")))
      and ([.omitted[].surface] | any(test("secondmates showing 1 of 2")))
      and ([.omitted[].surface] | any(test("registered secondmates omitted by snapshot bound: 1")))
  ' >/dev/null || fail "bearings secondmate or child bound was not disclosed: $json"
  expanded=$(FM_SNAPSHOT_SECONDMATE_CHILDREN=2 FM_BEARINGS_SECONDMATES=1 \
    run "$home" "$fakebin" --json --all-secondmates)
  printf '%s' "$expanded" | jq -e '
    (.secondmates | length) == 3
      and ([.omitted[].surface] | any(test("secondmates showing|registered secondmates omitted")) | not)
  ' >/dev/null || fail "--all-secondmates did not expand the canonical and bearings bounds: $expanded"
  pass "secondmate and per-home child counts are bounded, disclosed, and explicitly expandable"
}

test_parent_decision_is_untrusted_contradiction_only() {
  local home mate fakebin canonical json
  home=$(make_home parent-decision-only)
  mate="$TMP_ROOT/parent-decision-only-home"
  make_valid_secondmate_home authority "$mate"
  append_secondmate_registry "$home" authority "$mate"
  fm_write_secondmate_meta "$home/state/authority.meta" "$mate" "firstmate:fm-authority" sample
  printf 'needs-decision [key=stale]: old parent question\n' > "$home/state/authority.status"
  fakebin=$(make_fakebin "$home")
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "authority")
    | .current.state == "no_active_work"
      and .decisions_open == []
      and .contradiction == true
      and (.parent_event.open_decisions | any(.key == "stale" and .verb == "needs-decision"))
  ' >/dev/null || fail "parent decision crossed structured-home authority boundary: $canonical"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.[]; .id == "authority" and .state == "no_active_work" and .contradiction == true))
      and (.decisions_open | any(.[]; .id == "authority") | not)
  ' >/dev/null || fail "bearings promoted a stale parent decision: $json"
  pass "parent decisions remain untrusted contradiction evidence"
}

test_parent_evidence_reconciles_by_verb_and_key() {
  local home hold blocked decision fakebin canonical mate child
  home=$(make_home keyed-parent-evidence)
  hold="$TMP_ROOT/keyed-parent-hold-home"
  blocked="$TMP_ROOT/keyed-parent-blocked-home"
  decision="$TMP_ROOT/keyed-parent-decision-home"
  make_valid_secondmate_home hold "$hold"
  make_valid_secondmate_home blocked "$blocked"
  make_valid_secondmate_home decision "$decision"
  append_secondmate_registry "$home" hold "$hold"
  append_secondmate_registry "$home" blocked "$blocked"
  append_secondmate_registry "$home" decision "$decision"
  fm_write_secondmate_meta "$home/state/hold.meta" "$hold" "firstmate:fm-hold" sample
  fm_write_secondmate_meta "$home/state/blocked.meta" "$blocked" "firstmate:fm-blocked" sample
  fm_write_secondmate_meta "$home/state/decision.meta" "$decision" "firstmate:fm-decision" sample
  printf 'working [key=stale-work]: old work still running\n' > "$home/state/hold.status"
  printf 'paused [key=legal-release]: waiting for legal release\n' >> "$home/state/hold.status"
  printf 'paused: legacy pause without an identity\n' >> "$home/state/hold.status"
  printf 'blocked [key=vendor-release]: waiting for vendor release\n' > "$home/state/blocked.status"
  printf 'blocked: legacy block without an identity\n' >> "$home/state/blocked.status"
  printf 'needs-decision [key=stale-route]: choose the old route\n' > "$home/state/decision.status"
  printf 'working: legacy work without an identity\n' >> "$home/state/decision.status"
  cat > "$hold/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] legal-release - Legal release blocked-by: external-legal - legal review (repo: sample) (kind: ship)

## Done
EOF
  cat > "$blocked/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] vendor-release - Vendor release blocked-by: external-vendor - vendor review (repo: sample) (kind: ship)

## Done
EOF
  child='decision-child'
  mkdir -p "$decision/projects/$child"
  cat > "$decision/data/backlog.md" <<EOF
## In flight
- [ ] $child - Decision child (repo: sample) (kind: ship) (since 2026-07-11)

## Queued

## Done
EOF
  fm_write_meta "$decision/state/$child.meta" \
    "window=firstmate:fm-$child" "worktree=$decision/projects/$child" "project=sample" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$decision/state" "$child" idle
  printf 'needs-decision [key=live-route]: choose the current route\n' > "$decision/state/$child.status"
  fakebin=$(make_fakebin "$home")
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    (.secondmate_current.records[] | select(.id == "hold")
      | .current.state == "externally_held"
        and .contradiction == true
        and .terminal_evidence.captured == false
        and (.parent_event.reconciliation.activities
          | any(.verb == "paused" and .key == "legal-release" and .verdict == "corroborates"))
        and (.parent_event.reconciliation.activities
          | any(.verb == "paused" and .key == "default" and .verdict == "inconclusive" and .matched == null))
        and (.parent_event.reconciliation.activities
          | any(.verb == "working" and .key == "stale-work" and .verdict == "contradicts")))
      and (.secondmate_current.records[] | select(.id == "blocked")
        | .current.state == "externally_held"
          and .contradiction == false
          and (.parent_event.reconciliation.decisions
            | any(.verb == "blocked" and .key == "vendor-release" and .verdict == "corroborates"))
          and (.parent_event.reconciliation.decisions
            | any(.verb == "blocked" and .key == "default" and .verdict == "inconclusive" and .matched == null)))
      and (.secondmate_current.records[] | select(.id == "decision")
        | .current.state == "captain_decision"
          and .contradiction == true
          and .terminal_evidence.captured == false
          and (.parent_event.reconciliation.activities
            | any(.verb == "working" and .key == "default" and .verdict == "inconclusive" and .matched == null))
          and (.parent_event.reconciliation.decisions
            | any(.verb == "needs-decision" and .key == "stale-route" and .verdict == "contradicts")))
  ' >/dev/null || fail "parent evidence was not reconciled by verb and key: $canonical"
  pass "parent evidence reconciliation distinguishes matching holds, blocks, and decisions"
}

test_nonprogressing_child_states_are_explicit() {
  local home mate fakebin canonical
  home=$(make_home child-state-classification)
  mate="$TMP_ROOT/child-state-classification-home"
  make_valid_secondmate_home states "$mate"
  append_secondmate_registry "$home" states "$mate"
  mkdir -p "$mate/projects/parked" "$mate/projects/done" "$mate/projects/failed"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
- [ ] parked - Parked child (repo: sample) (kind: ship) (since 2026-07-11)

## Queued

## Done
EOF
  fm_write_meta "$mate/state/parked.meta" \
    "window=firstmate:fm-parked" "worktree=$mate/projects/parked" "project=sample" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$mate/state" parked idle
  printf 'needs-decision [key=parked]: choose a route\n' > "$mate/state/parked.status"
  fakebin=$(make_fakebin "$home")
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "states")
    | .current.state == "captain_decision"
      and .active_children == []
      and (.holds | any(.id == "parked" and .source == "child-state"))
  ' >/dev/null || fail "parked child was classified as active work: $canonical"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "states")
    | .current.state == "captain_decision"
      and (.current.reason | contains("live child state has no in-flight backlog item"))
      and (.current.reason | contains("parked=parked"))
      and .provenance.selected == "structured-home"
      and .provenance.trust == "partial-structured"
      and .invalidity == {kind:"unowned_current",ids:["parked"]}
      and [.decisions_open[].key] == ["parked"]
  ' >/dev/null || fail "unowned held child lost its classification or decisions: $canonical"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
- [ ] done - Done child still in flight (repo: sample) (kind: ship) (since 2026-07-11)
- [ ] failed - Failed child still in flight (repo: sample) (kind: ship) (since 2026-07-11)

## Queued

## Done
EOF
  fm_write_meta "$mate/state/done.meta" \
    "window=firstmate:fm-done" "worktree=$mate/projects/done" "project=sample" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  fm_write_meta "$mate/state/failed.meta" \
    "window=firstmate:fm-failed" "worktree=$mate/projects/failed" "project=sample" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$mate/state" "done" idle
  record_claude_state "$mate/state" failed idle
  printf 'done: complete\n' > "$mate/state/done.status"
  printf 'failed: stopped\n' > "$mate/state/failed.status"
  rm "$mate/state/parked.meta" "$mate/state/parked.status"
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "states")
    | .current.state == "no_active_work"
      and (.current.reason | contains("terminal child state"))
      and (.current.reason | contains("done=done"))
      and (.current.reason | contains("failed=failed"))
      and .provenance.selected == "structured-home"
      and .provenance.trust == "partial-structured"
      and .invalidity == {kind:"terminal_in_flight",ids:["done","failed"]}
  ' >/dev/null || fail "terminal in-flight rows discarded the readable home: $canonical"
  pass "nonprogressing child states are explicit and inconsistent terminal rows invalidate"
}

test_registry_unavailability_and_bounds_are_explicit() {
  local home fakebin json canonical id mate boundary
  home=$(make_home registry-unavailable)
  mate="$TMP_ROOT/registry-hidden"
  make_valid_secondmate_home hidden "$mate"
  printf -- '- hidden - fixture (home: %s; scope: fixture; projects: sample; added 2026-07-11)\n' "$mate" > "$home/data/secondmates.md"
  fm_write_secondmate_meta "$home/state/hidden.meta" "$mate" "firstmate:fm-hidden" sample
  chmod 000 "$home/data/secondmates.md"
  fakebin=$(make_fakebin "$home")
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  json=$(run "$home" "$fakebin" --json)
  chmod 600 "$home/data/secondmates.md"
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.registry.complete == false
      and (.secondmate_current.records[] | select(.id == "hidden")
        | .registered == null
          and (.current.reason | contains("registration is unknown")))
  ' >/dev/null || fail "unavailable registry produced false unregistered provenance: $canonical"
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.[]; .id == "(registry)" and .state == "unknown"
      and .provenance == "registered-table" and .freshness == "unavailable"))
      and (.omitted | any(.surface | contains("secondmate registry unavailable")))
  ' >/dev/null || fail "unreadable registry disappeared from bearings: $json"
  home=$(make_home registry-bounds)
  : > "$home/data/secondmates.md"
  for id in one two three; do
    mate="$TMP_ROOT/registry-$id"
    make_valid_secondmate_home "$id" "$mate"
    append_secondmate_registry "$home" "$id" "$mate"
  done
  fakebin=$(make_fakebin "$home")
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_REGISTRY_RECORDS=2 "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.registry
    | .available == true and .provenance == "registered-table"
      and .freshness.status == "fresh" and .records_truncated == true
      and .records_in_window == 3 and (.records | length) == 2
      and (.reasons | index("record_limit") != null)
  ' >/dev/null || fail "registry record bound was not enforced or disclosed: $canonical"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_REGISTRY_LINES=2 "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.registry
    | .input_truncated == true and .records_truncated == false
      and .lines_in_window == 2 and (.records | length) == 2
      and .reasons == ["line_limit"]
  ' >/dev/null || fail "registry line bound was not enforced or disclosed: $canonical"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_REGISTRY_BYTES=100 "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.registry
    | .input_truncated == true and (.reasons | index("byte_limit") != null)
      and .records_in_window < 3
  ' >/dev/null || fail "registry byte bound was not enforced or disclosed: $canonical"
  boundary=$(LC_ALL=C head -n 1 "$home/data/secondmates.md" | wc -c | tr -d ' ')
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_REGISTRY_BYTES="$((boundary - 1))" "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.registry
    | .input_truncated == true and .complete == false
      and (.reasons | index("byte_limit") != null)
  ' >/dev/null || fail "registry newline byte boundary hid truncation: $canonical"
  json=$(FM_SNAPSHOT_REGISTRY_RECORDS=2 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    .omitted | any(.surface == "secondmate registry records omitted by bounded read")
  ' >/dev/null || fail "bearings omitted registry truncation disclosure: $json"
  mate="$TMP_ROOT/registry-z-hidden"
  make_valid_secondmate_home z-hidden "$mate"
  append_secondmate_registry "$home" z-hidden "$mate"
  fm_write_secondmate_meta "$home/state/z-hidden.meta" "$mate" "firstmate:fm-z-hidden" sample
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_REGISTRY_RECORDS=3 "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.registry.complete == false
      and (.secondmate_current.records[] | select(.id == "z-hidden")
        | .registered == null
          and (.current.reason | contains("registration is unknown")))
  ' >/dev/null || fail "truncated registry produced false unregistered provenance: $canonical"
  pass "registry unavailability and bounded truncation remain explicit"
}

test_current_landed_baseline_is_repeatable_and_prior_report_independent() {
  local home fakebin one two
  home=$(make_home standalone-baseline); write_fixture "$home"
  cat > "$home/data/status-report-2026-07-10.md" <<'EOF'
# Misleading old report

## Recently Landed
- fake-old-item

## Underway
- Phase 7 started
EOF
  fakebin=$(make_fakebin "$home")
  one=$(run "$home" "$fakebin" --json)
  two=$(run "$home" "$fakebin" --json)
  [ "$(printf '%s' "$one" | jq -c '.landed')" = "$(printf '%s' "$two" | jq -c '.landed')" ] \
    || fail "the same structured state produced different recent-completion baselines"
  printf '%s' "$two" | jq -e '
    (.landed | any(.id == "done-a"))
      and (.landed | any(.id == "mate-landed"))
      and (.landed | any(.id == "fake-old-item") | not)
      and (.in_flight | any(.doing == "Phase 7 started") | not)
  ' >/dev/null || fail "prior status report influenced the standalone snapshot: $two"
  pass "repeated snapshots keep the same current landed baseline and ignore prior reports"
}

test_default_is_bounded_and_local_only() {
  local home fakebin toon json backlog
  home=$(make_home bounded); write_fixture "$home"
  backlog="$home/data/backlog.md"
  awk '{if ($0 ~ /^- \[ \] ship-task /) sub(/ \(repo: firstmate\)/, ""); print}' \
    "$backlog" > "$backlog.tmp" && mv "$backlog.tmp" "$backlog"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  toon=$(run "$home" "$fakebin")
  json=$(run "$home" "$fakebin" --json)
  # Bound: well under the ~50 KB tool-display limit.
  [ "${#toon}" -lt 50000 ] || fail "default TOON must stay under the display bound, got ${#toon}"
  # TOON is materially smaller than the canonical snapshot it projects.
  local canon; canon=$(PATH="$fakebin:$PATH" FM_HOME="$home" "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  [ "${#toon}" -lt "${#canon}" ] || fail "projection must be smaller than the canonical snapshot"
  # Local-only: no GitHub/network call on the default path.
  [ ! -s "$home/net.log" ] || fail "default run must make no gh/gh-axi call, got: $(cat "$home/net.log")"
  # Definitive not-requested PR state, never a silent omission.
  assert_contains "$toon" 'prs: "not_requested' "default must state PR checks were not requested"
  assert_contains "$toon" "live PR discovery + checks,\"--include-prs\"" "omitted must mark the dropped live-PR surface"
  # Valid JSON, correct schema.
  printf '%s' "$json" | jq -e '
    .schema == "fm-bearings.v1"
      and (.in_flight | any(.id == "ship-task" and .repo == "firstmate"))
  ' >/dev/null || fail "json schema or main Underway repository wrong: $json"
  pass "default output is bounded, local-only, and marks omitted surfaces"
}

test_toon_json_parity() {
  local home fakebin toon json keys k
  home=$(make_home parity); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  toon=$(run "$home" "$fakebin")
  json=$(run "$home" "$fakebin" --json)
  # Same top-level keys in both representations.
  keys=$(printf '%s' "$json" | jq -r 'keys_unsorted[]')
  for k in $keys; do
    if printf '%s' "$json" | jq -e --arg k "$k" '.[$k] | type == "array"' >/dev/null; then
      local n hdr
      n=$(printf '%s' "$json" | jq --arg k "$k" '.[$k] | length')
      if [ "$n" = 0 ]; then
        assert_contains "$toon" "$k: []" "empty array $k must render as 'key: []'"
      else
        # Header must declare the same count and the same field set.
        hdr=$(printf '%s' "$toon" | grep -E "^$k\[[0-9]+\]\{" || true)
        [ -n "$hdr" ] || fail "TOON missing tabular header for $k"
        assert_contains "$hdr" "[$n]" "TOON $k row count must equal JSON length $n"
        local jfields tfields
        jfields=$(printf '%s' "$json" | jq -r --arg k "$k" '.[$k][0] | keys_unsorted | join(",")')
        tfields=$(printf '%s' "$hdr" | sed -E 's/^[^{]*\{//; s/\}:.*$//; s/"//g')
        [ "$jfields" = "$tfields" ] || fail "TOON $k fields ($tfields) must equal JSON fields ($jfields)"
      fi
    else
      # Scalar: the key must appear as a "key: value" line.
      assert_contains "$toon" "$k: " "TOON must carry scalar field $k"
    fi
  done
  pass "TOON and JSON are parity representations of the same model"
}

test_open_decision_surfaces_end_to_end() {
  local home fakebin json
  home=$(make_home e2e-decision); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    .decisions_open | any(.[]; .id == "mate/mate-decision-race"
      and .key == "mate-decision-race" and .verb == "captain-hold")
  ' >/dev/null || fail "an authoritative captain hold must surface in decisions_open: $json"
  pass "an authoritative captain hold surfaces end-to-end"
}

test_report_pointers_surface() {
  local home fakebin json
  home=$(make_home reports); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e --arg p "$home/data/scout-x/report.md" '
    .reports | any(.[]; .id == "scout-x" and .path == $p)
  ' >/dev/null || fail "current scout report pointer must surface: $json"
  pass "current report pointers surface"
}

test_queued_item_prose_never_hides_it() {
  local home fakebin json
  home=$(make_home superseded); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.gates | any(.[]; .id == "live-gate")) and (.gates | any(.[]; .id == "dead-gate"))
  ' >/dev/null || fail "queued body prose must not hide a gate from the default board: $json"
  json=$(run "$home" "$fakebin" --json --all-queued)
  printf '%s' "$json" | jq -e '
    (.gates | any(.[]; .id == "dead-gate"))
      and (.omitted | any(.reveal == "--all-queued") | not)
  ' >/dev/null || fail "--all-queued must not advertise a suppression that no longer exists: $json"
  pass "queued body prose never hides an item from the board"
}

# The collapsed captain-call contract: any due, unblocked captain-held task is
# Captain's Call whatever its kind; a date-deferred hold is a dated gate until
# due; deferral wording in the reason changes nothing, because only structured
# fields classify; and Recently Landed applies the shared delivery selector to
# Done rows.
test_collapsed_captain_call_deferral_and_landed() {
  local home fakebin json
  home=$(make_home collapsed-call)
  mkdir -p "$home/data"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] work-gate - Captain-gated ship work (repo: firstmate) (kind: ship) (hold: captain go needed) (hold-kind: captain)
- [ ] later-call - Deferred captain call (repo: firstmate) (kind: captain) (hold: revisit with the captain) (hold-kind: captain) (hold-until: 2026-08-01)
- [ ] due-call - Due captain call (repo: firstmate) (kind: captain) (hold: overdue captain choice) (hold-kind: captain) (hold-until: 2026-07-11)
- [ ] parked-call - Prose-parked captain call (repo: firstmate) (kind: ship) (hold: DEFERRED by captain revisit later) (hold-kind: captain)
- [ ] external-gate - Externally held work (repo: firstmate) (kind: ship) (hold: upstream release pending) (hold-kind: external)

## Done
- [x] answered-call - Answered captain question (repo: firstmate) (kind: captain) (done 2026-07-10) (hold: captain choice pending) (hold-kind: captain)
- [x] shipped-work - Ordinary landed work (repo: firstmate) (kind: ship) (merged 2026-07-10)
EOF
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .id == "work-gate"))
      and (.decisions_open | any(.[]; .id == "due-call"))
      and (.decisions_open | any(.[]; .id == "later-call") | not)
      and (.decisions_open | any(.[]; .id == "parked-call"))
      and (.decisions_open | any(.[]; .id == "external-gate") | not)
      and (.gates | any(.[]; .id == "later-call" and (.reason | startswith("until 2026-08-01"))))
      and (.gates | any(.[]; .id == "work-gate") | not)
      and (.gates | any(.[]; .id == "parked-call") | not)
      and (.gates | any(.[]; .id == "external-gate"))
      and (.landed | any(.[]; .id == "shipped-work"))
      and (.landed | any(.[]; .id == "answered-call") | not)
      and (.omitted | any(.[]; .surface | startswith("captain holds bucketed blocked, dated, or aged")))
  ' >/dev/null || fail "the collapsed captain-call projection is wrong: $json"
  json=$(run "$home" "$fakebin" --json --all-decisions --all-queued)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .id == "parked-call"))
      and (.gates | any(.[]; .id == "parked-call") | not)
  ' >/dev/null || fail "--all-decisions must reveal the prose-deferred call: $json"
  pass "captain-held tasks of any kind reach Captain's Call, deferral is honored, and landed excludes answered calls"
}

test_undated_hold_phrasing_and_aging_projection() {
  local home mate fakebin json
  home=$(make_home undated-aging-proj)
  mate=$(fixture_mate_home "$home")
  mkdir -p "$home/data" "$mate/data" "$mate/state" "$mate/config" "$mate/projects" "$mate/bin"
  printf '# Firstmate fixture\n' > "$mate/AGENTS.md"
  printf 'aging-mate\n' > "$mate/.fm-secondmate-home"
  printf -- '- aging-mate - hold aging fixture (home: %s; scope: captain holds; projects: firstmate; added 2026-07-11)\n' \
    "$mate" > "$home/data/secondmates.md"
  fm_write_meta "$home/state/aging-mate.meta" \
    "kind=secondmate" "mode=secondmate" "harness=pi" "home=$mate" "projects=firstmate"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] mate-parked - Remote parked call (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain)
- [ ] mate-blocked-parked - Remote blocked parked call blocked-by: missing-remote-blocker (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain)
- [ ] mate-future-parked - Remote parked call for later (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain) (hold-until: 2026-08-01)
- [ ] mate-due-parked - Remote parked call now due (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain) (hold-until: 2026-07-11)
- [ ] mate-due-not-required - Remote moot call now due (repo: firstmate) (kind: captain) (hold: choose a remote route) (hold-kind: captain) (hold-until: 2026-07-11)
  NOT REQUIRED - the remote decision is moot.
- [ ] mate-aged - Remote aged call (repo: firstmate) (kind: captain) (since 2026-06-01) (hold: choose a remote route) (hold-kind: captain)
  Captain hold set: 2026-06-01T00:00:00Z

## Done
EOF
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] parked-hold - Parked style call (repo: firstmate) (kind: ship) (since 2026-07-10) (hold: not urgent) (hold-kind: captain)
- [ ] blocked-parked - Blocked parked call blocked-by: missing-blocker (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain)
- [ ] future-parked - Parked style call for later (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain) (hold-until: 2026-08-01)
- [ ] due-parked - Parked style call now due (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain) (hold-until: 2026-07-11)
- [ ] due-superseded - Superseded call now due (repo: firstmate) (kind: captain) (hold: SUPERSEDED) (hold-kind: captain) (hold-until: 2026-07-11)
- [ ] aged-call - Aged genuine call (repo: firstmate) (kind: captain) (since 2026-06-01) (hold: choose a sample route) (hold-kind: captain)
  Captain hold set: 2026-06-01T00:00:00Z
- [ ] recent-call - Recent genuine call (repo: firstmate) (kind: captain) (since 2026-07-10) (hold: choose a sample route) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] contextual-call - Context is not a deferral (repo: firstmate) (kind: captain) (since 2026-07-10) (hold: choose whether to pursue this queued opportunity) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
  This is not urgent context, but the captain decision is current.
- [ ] contextual-not-urgent - Leading context is not a deferral (repo: firstmate) (kind: captain) (since 2026-07-10) (hold: not urgent but choose the route now) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] contextual-comma - Comma context is not a deferral (repo: firstmate) (kind: captain) (since 2026-07-10) (hold: not urgent, choose the launch route now) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] metadata-context - Metadata-like context is not a deferral (repo: firstmate) (kind: captain) (since 2026-07-10) (hold: not urgent, priority: decide P1 or P2) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] contextual-opportunity - Leading opportunity is not a deferral (repo: firstmate) (kind: captain) (since 2026-07-10) (hold: queued opportunity: choose whether to proceed) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] contextual-gated - Leading gate is not a deferral (repo: firstmate) (kind: captain) (since 2026-07-10) (hold: captain-gated decision needs current approval) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] reheld-current-call - Re-held genuine call (repo: firstmate) (kind: captain) (since 2026-06-01) (hold: choose a current sample route) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
  Current decision prose lists route north or route south.
  Resolution recorded by fm-captain-hold.
  Decision digest: historical-sample
  Resolution mode: released
  Captain decision:
  Not urgent at the time of the previous call.
- [ ] legacy-old-hold - Legacy unstamped hold (repo: firstmate) (kind: ship) (since 2026-06-01) (hold: choose a sample route) (hold-kind: captain)

## Done
EOF
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .id == "recent-call"))
      and (.decisions_open | any(.[]; .id == "due-parked"))
      and (.decisions_open | any(.[]; .id == "parked-hold"))
      and (.decisions_open | any(.[]; .id == "due-superseded"))
      and (.decisions_open | any(.[]; .id == "future-parked") | not)
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-due-parked"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-parked"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-due-not-required"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-future-parked") | not)
      and (.decisions_open | any(.[]; .id == "contextual-call"))
      and (.decisions_open | any(.[]; .id == "contextual-not-urgent"))
      and (.decisions_open | any(.[]; .id == "contextual-comma" and .summary == "Comma context is not a deferral: not urgent, choose the launch route now"))
      and (.decisions_open | any(.[]; .id == "metadata-context" and .summary == "Metadata-like context is not a deferral: not urgent, priority: decide P1 or P2"))
      and (.decisions_open | any(.[]; .id == "contextual-opportunity"))
      and (.decisions_open | any(.[]; .id == "contextual-gated"))
      and (.decisions_open | any(.[]; .id == "reheld-current-call"))
      and (.decisions_open | any(.[]; .id == "legacy-old-hold") | not)
      and (.decisions_open | any(.[]; .id == "aged-call") | not)
      and (.decisions_open | any(.[]; .id == "blocked-parked") | not)
      and (.gates | any(.[]; .id == "parked-hold") | not)
      and (.gates | any(.[]; .id == "blocked-parked" and .blocked_by == "missing-blocker"
                        and (.reason | startswith("blocked-by missing-blocker"))))
      and (.gates | any(.[]; .id == "future-parked" and .reason == "until 2026-08-01: parked"))
      and (.gates | any(.[]; .id == "due-parked") | not)
      and (.gates | any(.[]; .id == "due-superseded") | not)
      and (.gates | any(.[]; .id == "aged-call" and (.reason | startswith("held 40d"))))
      and (.gates | any(.[]; .id == "legacy-old-hold" and (.reason | startswith("held 40d"))))
      and (.gates | any(.[]; .id == "mate-parked") | not)
      and (.gates | any(.[]; .id == "mate-blocked-parked" and .owner == "aging-mate"
                        and .blocked_by == "missing-remote-blocker"))
      and (.gates | any(.[]; .id == "mate-future-parked" and .owner == "aging-mate" and .reason == "until 2026-08-01: parked"))
      and (.gates | any(.[]; .id == "mate-due-parked" and .owner == "aging-mate") | not)
      and (.gates | any(.[]; .id == "mate-due-not-required" and .owner == "aging-mate") | not)
      and (.gates | any(.[]; .id == "mate-aged" and .owner == "aging-mate" and (.reason | startswith("held 40d"))))
      and (.gates | any(.[]; .id == "recent-call") | not)
      and ([.decisions_open[].id, .gates[].id]
           | contains(["due-parked", "due-superseded", "future-parked", "parked-hold", "blocked-parked", "aged-call",
                       "aging-mate/mate-due-parked", "aging-mate/mate-due-not-required", "mate-future-parked",
                       "aging-mate/mate-parked", "mate-blocked-parked", "mate-aged"]))
      and (.omitted | any(.[]; .surface == "captain holds bucketed blocked, dated, or aged: 7"))
  ' >/dev/null || fail "structured buckets must decide Captain's Call placement: $json"
  json=$(run "$home" "$fakebin" --json --all-decisions)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .id == "parked-hold"))
      and (.decisions_open | any(.[]; .id == "aged-call"))
      and (.decisions_open | any(.[]; .id == "due-parked"))
      and (.decisions_open | any(.[]; .id == "due-superseded"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-parked"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-aged"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-due-parked"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-due-not-required"))
      and (.decisions_open | any(.[]; .id == "blocked-parked"))
      and (.decisions_open | any(.[]; .id == "future-parked"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-blocked-parked"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-future-parked"))
      and (.decisions_open | any(.[]; .id == "recent-call"))
      and (.decisions_open | any(.[]; .id == "contextual-call"))
      and (.decisions_open | any(.[]; .id == "contextual-not-urgent"))
      and (.decisions_open | any(.[]; .id == "contextual-comma" and .summary == "Comma context is not a deferral: not urgent, choose the launch route now"))
      and (.decisions_open | any(.[]; .id == "metadata-context" and .summary == "Metadata-like context is not a deferral: not urgent, priority: decide P1 or P2"))
      and (.decisions_open | any(.[]; .id == "contextual-opportunity"))
      and (.decisions_open | any(.[]; .id == "contextual-gated"))
      and (.decisions_open | any(.[]; .id == "reheld-current-call"))
      and (.decisions_open | any(.[]; .id == "legacy-old-hold"))
      and (.gates | any(.[]; .id == "parked-hold" or .id == "aged-call" or .id == "legacy-old-hold"
          or .id == "due-superseded" or .id == "future-parked" or .id == "blocked-parked"
          or .id == "mate-parked" or .id == "mate-aged" or .id == "mate-due-parked"
          or .id == "mate-due-not-required" or .id == "mate-future-parked"
          or .id == "mate-blocked-parked") | not)
  ' >/dev/null || fail "--all-decisions must reveal every captain hold without duplicating its gate: $json"
  json=$(FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS=50 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .id == "aged-call"))
      and (.gates | any(.[]; .id == "aged-call") | not)
  ' >/dev/null || fail "raising the age threshold must restore an undated hold to Captain's Call: $json"
  pass "structured hold buckets decide Captain's Call, Charted Next, and the reveal"
}

test_blocked_deferred_hold_has_concrete_disclosure() {
  local home fakebin json
  home=$(make_home blocked-deferred-disclosure)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] only-blocked-parked - Blocked parked call blocked-by: missing-blocker (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain) (hold-until: 2026-07-11)

## Done
EOF
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.gates | any(.id == "only-blocked-parked" and .blocked_by == "missing-blocker"
                  and (.reason | startswith("blocked-by missing-blocker"))))
      and (.omitted | any(.surface == "captain holds bucketed blocked, dated, or aged: 1"))
  ' >/dev/null || fail "a lone blocked deferred hold lacked its concrete disclosure: $json"
  json=$(run "$home" "$fakebin" --json --all-decisions)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "only-blocked-parked" and .verb == "captain-hold"))
      and (.gates | any(.id == "only-blocked-parked") | not)
  ' >/dev/null || fail "--all-decisions did not reveal a blocked deferred hold whose date had arrived: $json"
  pass "a blocked deferred hold stays gated when its date arrives and is revealed by --all-decisions"
}

test_revealed_deferred_holds_show_their_deferral_reason() {
  local home fakebin json
  home=$(make_home revealed-deferral-reason)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] reveal-blocked - Blocked parked call blocked-by: missing-blocker-1234567890123456789012345678901234567890 (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain)
- [ ] reveal-future - 1234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890 (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain) (hold-until: 2026-12-01)
- [ ] reveal-aged - Aged undated call (repo: firstmate) (kind: captain) (since 2026-06-01) (hold: choose a route) (hold-kind: captain)
  Captain hold set: 2026-06-01T00:00:00Z
- [ ] reveal-live - 123456789012345678901234567890123456789012345678901234567890 (repo: firstmate) (kind: captain) (hold: choose A) (hold-kind: captain)

## Done
EOF
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json --all-decisions)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "reveal-blocked"
      and (.summary | contains("blocked-by missing-blocker-1234567890123456789012345678901234567890"))))
  ' >/dev/null || fail "a revealed blocked hold must show its complete blocked-by identity: $json"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "reveal-future" and (.summary | contains("until 2026-12-01"))))
  ' >/dev/null || fail "a revealed date-deferred hold must show its until date: $json"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "reveal-aged" and (.summary | contains("held ") and contains("d: "))))
  ' >/dev/null || fail "a revealed aged hold must show its age: $json"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "reveal-live"
       and .summary == "123456789012345678901234567890123456789012345678901234567890: choose A"
       and (.summary | contains("blocked-by") or contains("until ") or contains("held ") | not)))
  ' >/dev/null || fail "a long-titled live call must remain complete and unannotated: $json"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.decisions_open[].id] == ["reveal-live"])
      and (.decisions_open[0].summary == "123456789012345678901234567890123456789012345678901234567890: choose A")
      and (.gates | any(.id == "reveal-blocked"))
      and (.gates | any(.id == "reveal-future"))
      and (.gates | any(.id == "reveal-aged"))
  ' >/dev/null || fail "the default board must keep deferred holds gated and show only the live call: $json"
  pass "revealed deferred holds display their deferral reason while live calls stay unannotated"
}

test_include_prs_is_the_only_fetch_path() {
  local home fakebin json
  home=$(make_home prs); write_fixture "$home"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  json=$(run "$home" "$fakebin" --include-prs --json)
  # Now gh WAS called, exactly for pr list.
  grep -q '^gh pr list ' "$home/net.log" || fail "--include-prs must call gh pr list"
  printf '%s' "$json" | jq -e '
    .prs | startswith("checked")
  ' >/dev/null || fail "--include-prs must report checked PR state"
  printf '%s' "$json" | jq -e '
    .candidate_prs | any(.[]; .num == "9" and .task == "ship-task" and .checks == "passing" and .review == "APPROVED")
  ' >/dev/null || fail "candidate_prs must carry the fetched PR cross-referenced to its task: $json"
  pass "--include-prs is the only path that fetches, and it enriches correctly"
}

test_include_prs_maps_custom_branch_prefix_to_task() {
  local home fakebin json
  home=$(make_home custom-prefix); write_fixture "$home"
  fm_write_meta "$home/state/ship-task.meta" \
    "window=firstmate:fm-ship-task" \
    "worktree=$home/projects/ship-wt" \
    "project=firstmate" \
    "harness=claude" \
    "kind=ship" \
    "mode=no-mistakes" \
    "branch=fix/ship-task" \
    "pr=https://github.com/kunchenguid/firstmate/pull/9"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
echo "gh $*" >> "$NET_LOG"
if [ "${FAKE_GH_FAIL:-0}" = 1 ]; then exit 1; fi
cat <<'JSON'
[{"number":9,"title":"Ship the thing","url":"https://github.com/kunchenguid/firstmate/pull/9","headRefName":"fix/ship-task","reviewDecision":"APPROVED","mergeable":"MERGEABLE","statusCheckRollup":[{"conclusion":"SUCCESS","status":"COMPLETED"}]}]
JSON
SH
  chmod +x "$fakebin/gh"
  json=$(run "$home" "$fakebin" --include-prs --json)
  printf '%s' "$json" | jq -e '
    .candidate_prs | any(.[]; .num == "9" and .task == "ship-task")
  ' >/dev/null || fail "a PR on a custom (non-fm/) branch prefix must still map to its recorded task, not fall to '-': $json"
  pass "--include-prs maps a custom branch-prefix PR back to its recorded task"
}

test_partial_github_failure_degrades() {
  local home fakebin json rc
  home=$(make_home partial); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  json=$(FAKE_GH_FAIL=1 run "$home" "$fakebin" --include-prs --json); rc=$?
  expect_code 0 "$rc" "a PR-fetch failure must not crash the view"
  printf '%s' "$json" | jq -e '
    .schema == "fm-bearings.v1"
      and (.candidate_prs | length) == 0
      and (.prs | test("unavailable"))
      and (.in_flight | length) > 0
  ' >/dev/null || fail "on gh failure the view must still emit, with an unavailable note: $json"
  pass "a partial GitHub failure degrades gracefully"
}

test_perl_fallback_bounds_github_call() {
  local home fakebin toolbin cmd json started elapsed
  home=$(make_home perl-timeout); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  toolbin="$home/toolbin"
  mkdir -p "$toolbin"
  for cmd in bash dirname basename jq date sed git grep tail cut tr head sort wc perl sleep cat find mktemp rm mkdir chmod mv cp awk; do
    ln -s "$(command -v "$cmd")" "$toolbin/$cmd"
  done
  for cmd in shasum sha256sum; do
    command -v "$cmd" >/dev/null 2>&1 || continue
    ln -s "$(command -v "$cmd")" "$toolbin/$cmd"
  done
  started=$(date +%s)
  json=$(PATH="$fakebin:$toolbin" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-11T18:00:00Z \
    FM_BEARINGS_PR_TIMEOUT=1 NET_LOG="$home/net.log" FAKE_GH_SLEEP=1 "$BEARINGS" --include-prs --json)
  elapsed=$(( $(date +%s) - started ))
  [ "$elapsed" -lt 10 ] || fail "Perl fallback did not bound a stalled gh call (${elapsed}s)"
  printf '%s' "$json" | jq -e '.prs | test("unavailable")' >/dev/null \
    || fail "timed-out gh call did not fail soft: $json"
  pass "Perl fallback bounds stalled GitHub calls without coreutils timeout"
}

write_large_fixture() {  # <home> <count>
  local home=$1 count=$2 i id
  : > "$home/data/backlog.md"
  printf '## Queued\n' >> "$home/data/backlog.md"
  i=1
  while [ "$i" -le "$count" ]; do
    id="dead-$i"
    mkdir -p "$home/projects/$id" "$home/data/$id"
    printf '# Report\n' > "$home/data/$id/report.md"
    printf -- '- [ ] gate-%s - Gate %s blocked-by: task-%s (repo: repo-%s) (kind: ship)\n' "$i" "$i" "$i" "$i" >> "$home/data/backlog.md"
    printf -- '- [ ] decision-%s - Decision %s (repo: repo-%s) (kind: captain) (hold: captain choice pending) (hold-kind: captain)\n' "$i" "$i" "$i" >> "$home/data/backlog.md"
    fm_write_meta "$home/state/$id.meta" \
      "window=firstmate:fm-$id" \
      "worktree=$home/projects/$id" \
      "project=repo-$i" \
      "harness=codex" \
      "kind=scout" \
      "mode=scout" \
      "pr=https://github.com/acme/repo-$i/pull/$i"
    printf 'needs-decision [key=q%s]: choose %s\n' "$i" "$i" > "$home/state/$id.status"
    i=$((i + 1))
  done
}

test_section_caps_and_expansion_flags() {
  local home fakebin json expanded
  home=$(make_home caps); write_large_fixture "$home" 5
  fakebin=$(make_fakebin "$home")
  json=$(FM_BEARINGS_IN_FLIGHT=2 FM_BEARINGS_DECISIONS=2 FM_BEARINGS_GATES=2 \
    FM_BEARINGS_REPORTS=2 FM_BEARINGS_RECORDED_PRS=2 FM_BEARINGS_UNHEALTHY=2 \
    run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.in_flight|length) == 2 and (.decisions_open|length) == 2 and (.gates|length) == 2
    and (.reports|length) == 2 and (.recorded_prs|length) == 2 and (.unhealthy_endpoints|length) == 2
    and ([.omitted[].surface] | index("in_flight showing 2 of 5") != null)
    and ([.omitted[].surface] | index("decisions_open showing 2 of 5") != null)
    and ([.omitted[].surface] | index("gates showing 2 of 5") != null)
    and ([.omitted[].surface] | index("reports showing 2 of 5") != null)
    and ([.omitted[].surface] | index("recorded_prs showing 2 of 5") != null)
    and ([.omitted[].surface] | index("unhealthy_endpoints showing 2 of 5") != null)
  ' >/dev/null || fail "section caps or counted omissions are wrong: $json"
  expanded=$(FM_BEARINGS_IN_FLIGHT=2 FM_BEARINGS_DECISIONS=2 FM_BEARINGS_GATES=2 \
    FM_BEARINGS_REPORTS=2 FM_BEARINGS_RECORDED_PRS=2 FM_BEARINGS_UNHEALTHY=2 \
    run "$home" "$fakebin" --json --all-in-flight --all-decisions --all-queued \
      --all-reports --all-recorded-prs --all-unhealthy)
  printf '%s' "$expanded" | jq -e '
    (.in_flight|length) == 5 and (.decisions_open|length) == 5 and (.gates|length) == 5
    and (.reports|length) == 5 and (.recorded_prs|length) == 5 and (.unhealthy_endpoints|length) == 5
  ' >/dev/null || fail "section expansion flags did not reveal full sets: $expanded"
  pass "all fleet-sized sections are capped with counted opt-in expansion"
}

test_pr_repository_cap_and_expansion() {
  local home fakebin json expanded
  home=$(make_home repo-caps); write_large_fixture "$home" 5
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  json=$(FM_BEARINGS_PR_REPOS=2 run "$home" "$fakebin" --include-prs --json)
  [ "$(grep -c '^gh pr list ' "$home/net.log")" = 2 ] || fail "default PR repository cap was not enforced"
  printf '%s' "$json" | jq -e '
    [.omitted[] | select(.surface == "PR repositories showing 2 of 5" and .reveal == "--all-pr-repos")] | length == 1
  ' >/dev/null || fail "PR repository truncation was not recorded: $json"
  : > "$home/net.log"
  expanded=$(FM_BEARINGS_PR_REPOS=2 run "$home" "$fakebin" --include-prs --all-pr-repos --json)
  [ "$(grep -c '^gh pr list ' "$home/net.log")" = 5 ] || fail "--all-pr-repos did not reveal every repository"
  printf '%s' "$expanded" | jq -e '.candidate_prs | length == 5' >/dev/null \
    || fail "expanded PR repository set did not enrich every repository: $expanded"
  pass "live PR enrichment caps repositories with counted expansion"
}

test_per_repository_pr_cap_is_disclosed() {
  local home fakebin json toon
  home=$(make_home pr-row-cap); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  json=$(FM_BEARINGS_PR_LIMIT=2 FAKE_GH_MANY=1 run "$home" "$fakebin" --include-prs --json)
  toon=$(FM_BEARINGS_PR_LIMIT=2 FAKE_GH_MANY=1 run "$home" "$fakebin" --include-prs)
  printf '%s' "$json" | jq -e '
    (.candidate_prs | length) == 2
    and (.prs | test("2 shown, at least 3 open; capped in 1 repo"))
    and ([.omitted[] | select(.surface == "candidate_prs showing 2 of at least 3; capped in 1 repo(s)" and .reveal == "raise FM_BEARINGS_PR_LIMIT")] | length) == 1
  ' >/dev/null || fail "per-repository PR truncation was not disclosed: $json"
  assert_contains "$toon" 'candidate_prs showing 2 of at least 3' "TOON did not preserve PR truncation disclosure"
  pass "per-repository open-PR caps are disclosed with an expansion knob"
}

install_failing_jq() {  # <fakebin> <model|toon>
  local fakebin=$1 phase=$2 real
  real=$(command -v jq)
  cat > "$fakebin/jq" <<SH
#!/usr/bin/env bash
case "\$*" in
  *'def trunc'*) [ "$phase" = model ] && exit 9 ;;
  *'def q:'*) [ "$phase" = toon ] && exit 9 ;;
esac
exec "$real" "\$@"
SH
  chmod +x "$fakebin/jq"
}

test_projection_and_toon_fail_closed() {
  local home fakebin out err rc
  home=$(make_home fail-closed); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  install_failing_jq "$fakebin" model
  err="$home/model.err"
  out=$(run "$home" "$fakebin" --json 2> "$err"); rc=$?
  [ "$rc" -ne 0 ] || fail "projection failure exited successfully"
  [ -z "$out" ] || fail "projection failure emitted output"
  grep -F 'projection failed' "$err" >/dev/null || fail "projection failure lacked a diagnostic"
  install_failing_jq "$fakebin" toon
  err="$home/toon.err"
  out=$(run "$home" "$fakebin" 2> "$err"); rc=$?
  [ "$rc" -ne 0 ] || fail "TOON rendering failure exited successfully"
  [ -z "$out" ] || fail "TOON rendering failure emitted output"
  grep -F 'TOON rendering failed' "$err" >/dev/null || fail "TOON failure lacked a diagnostic"
  pass "projection and TOON rendering failures exit nonzero with diagnostics"
}

# The Lavish-103 defect, end to end: a COMPLETED scout that raised a decision and
# then finished (done), whose report body reads like that decision, must surface as
# a report POINTER only - never in decisions_open. Report prose must never open or
# reopen a pending decision; only the keyed durable state does.
test_completed_scout_report_not_pending() {
  local home fakebin json
  home=$(make_home completed-scout); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  mkdir -p "$home/projects/lav-wt" "$home/data/lavish-103"
  fm_write_meta "$home/state/lavish-103.meta" \
    "window=firstmate:fm-lavish-103" \
    "worktree=$home/projects/lav-wt" \
    "project=firstmate" \
    "harness=codex" \
    "kind=scout" \
    "mode=scout"
  printf 'needs-decision: adopt approach A or B for Lavish issue 103\n' > "$home/state/lavish-103.status"
  printf 'done: report ready at data/lavish-103/report.md\n' >> "$home/state/lavish-103.status"
  printf '# Lavish 103\nThe open question is whether to adopt approach A or B; this needs a captain decision.\n' > "$home/data/lavish-103/report.md"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .id == "lavish-103") | not)
      and (.reports | any(.[]; .id == "lavish-103"))
  ' >/dev/null || fail "completed scout must be a report pointer, never a pending decision: $json"
  pass "a completed scout with decision-like report prose is a pointer, not pending"
}

# Recently Landed must include merges a secondmate managed. Those completion records
# live in the secondmate home's OWN backlog, not the main one, so the projection must
# roll them up. Local, deterministic, no GitHub call.
test_landed_includes_secondmate_home_merges() {
  local home fakebin json
  home=$(make_home mate-landed); write_fixture "$home"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.landed | any(.[]; .id == "mate-landed" and (.artifact | test("/pull/50"))))
      and (.landed | any(.[]; .id == "done-a"))
  ' >/dev/null || fail "landed must merge secondmate-home Done with main-home Done: $json"
  # Still zero network on this default path.
  [ ! -s "$home/net.log" ] || fail "landed roll-up must make no gh/gh-axi call, got: $(cat "$home/net.log")"
  pass "landed includes secondmate-managed merges alongside main-home merges"
}

# Recently Landed accepts only the artifact owned by a row's task kind and
# completion path. Answered captain questions are the negative boundary.
test_landed_accepts_only_kind_owned_delivery_artifacts() {
  local home fakebin json main_backlog report_path report_pr
  local keyword_report shipping_report fleet_json created_kind failures=''
  [ -n "$TASKS_AXI_BIN" ] || fail "tasks-axi is required for the landed-selector regression"
  fm_tasks_axi_compatible || {
    echo "skip: installed tasks-axi predates ${FM_TASKS_AXI_MIN}, so the real backlog mutations this regression needs are refused"
    return 0
  }
  home=$(make_home kind-owned-landed)
  write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  main_backlog="$home/data/backlog.md"

  "$TASKS_AXI_BIN" add answered-question \
    "Decide whether https://github.com/o/r/pull/7 may merge" --kind ship \
    --repo firstmate --file "$main_backlog" >/dev/null \
    || fail "could not create the answered captain question"
  run_captain "$home" "$fakebin" hold answered-question \
    --reason "captain route choice pending" >/dev/null \
    || fail "could not hold the answered captain question"
  printf 'Choose route north.\n' > "$home/question-answer.txt"
  run_captain "$home" "$fakebin" answer answered-question \
    --decision-file "$home/question-answer.txt" >/dev/null \
    || fail "could not close the answered captain question"

  run_captain "$home" "$fakebin" hold created-local-question \
    --title "Choose local main" --reason "captain local route pending" >/dev/null \
    || fail "could not create the local-only captain question"
  created_kind=$("$TASKS_AXI_BIN" show created-local-question --full --file "$main_backlog" \
    | sed -n 's/^  kind: *//p' | head -1)
  run_captain "$home" "$fakebin" answer created-local-question \
    --decision-file "$home/question-answer.txt" >/dev/null \
    || fail "could not close the local-only captain question"

  "$TASKS_AXI_BIN" add legacy-local-question "Choose local main" \
    --repo firstmate --file "$main_backlog" >/dev/null \
    || fail "could not create the legacy kindless captain question"
  run_captain "$home" "$fakebin" hold legacy-local-question \
    --reason "captain legacy local route pending" >/dev/null \
    || fail "could not hold the legacy kindless captain question"
  run_captain "$home" "$fakebin" answer legacy-local-question \
    --decision-file "$home/question-answer.txt" >/dev/null \
    || fail "could not close the legacy kindless captain question"

  keyword_report="data/keyword-scout/report.md"
  shipping_report="data/shipping-scout/report.md"
  mkdir -p "$home/data/keyword-scout" "$home/data/shipping-scout"
  printf '# Keyword scout\n' > "$home/$keyword_report"
  printf '# Shipping scout\n' > "$home/$shipping_report"
  "$TASKS_AXI_BIN" add keyword-scout "SCOUT parser keywords" --kind scout \
    --repo firstmate --start --file "$main_backlog" >/dev/null \
    || fail "could not create the canonical keyword scout"
  "$TASKS_AXI_BIN" 'done' keyword-scout --report "$keyword_report" \
    --file "$main_backlog" >/dev/null \
    || fail "could not complete the canonical keyword scout"
  "$TASKS_AXI_BIN" add keyword-local "SHIP keyword local main" --kind ship \
    --repo firstmate --start --file "$main_backlog" >/dev/null \
    || fail "could not create the canonical keyword local delivery"
  "$TASKS_AXI_BIN" 'done' keyword-local --note "local main" \
    --file "$main_backlog" >/dev/null \
    || fail "could not complete the canonical keyword local delivery"
  "$TASKS_AXI_BIN" add noted-local "Land the local-only change" --kind ship \
    --repo firstmate --start --file "$main_backlog" >/dev/null \
    || fail "could not create the recorded-note local delivery"
  "$TASKS_AXI_BIN" 'done' noted-local --note "local main" \
    --file "$main_backlog" >/dev/null \
    || fail "could not complete the recorded-note local delivery"
  "$TASKS_AXI_BIN" add legacy-noted-local "Complete the legacy work" \
    --repo firstmate --start --file "$main_backlog" >/dev/null \
    || fail "could not create the kindless local delivery"
  "$TASKS_AXI_BIN" 'done' legacy-noted-local --note "local main" \
    --file "$main_backlog" >/dev/null \
    || fail "could not complete the kindless local delivery"
  "$TASKS_AXI_BIN" add shipping-scout "SHIPPING parser boundary" --kind scout \
    --repo firstmate --start --file "$main_backlog" >/dev/null \
    || fail "could not create the longer-word scout"
  "$TASKS_AXI_BIN" 'done' shipping-scout --report "$shipping_report" \
    --file "$main_backlog" >/dev/null \
    || fail "could not complete the longer-word scout"
  "$TASKS_AXI_BIN" add discarded-scout "Discarded investigation" --kind scout \
    --repo firstmate --start --file "$main_backlog" >/dev/null \
    || fail "could not create the discarded scout"
  "$TASKS_AXI_BIN" 'done' discarded-scout --note "discarded" \
    --file "$main_backlog" >/dev/null \
    || fail "could not record the discarded scout outcome"

  report_path="data/reported-scout/report.md"
  report_pr="https://github.com/o/r/pull/8"
  mkdir -p "$home/data/reported-scout"
  printf '# Reported scout\n' > "$home/$report_path"
  cat >> "$main_backlog" <<EOF
- [x] done-pr-nondelivery - Closed without merge https://github.com/o/r/pull/5 (repo: firstmate) (kind: ship) (done 2026-07-12)
- [x] scout-pr-no-report - Scout without report https://github.com/o/r/pull/6 (repo: firstmate) (kind: scout) (merged 2026-07-12)
- [x] ship-reported-path - Ship naming data/ship-reported-path/report.md (repo: firstmate) (kind: ship) (reported 2026-07-12)
- [x] reported-scout - Report with $report_pr context $report_path (repo: firstmate) (kind: scout) (reported 2026-07-12)
- [x] local-delivery - Local with https://github.com/o/r/pull/9 context local main (repo: firstmate) (kind: ship) (done 2026-07-12)
EOF

  : > "$home/net.log"
  fleet_json=$(PATH="$fakebin:$PATH" FM_HOME="$home" \
    FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z NET_LOG="$home/net.log" \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json) \
    || fail "Fleet snapshot failed for canonical kind keywords"
  printf '%s' "$fleet_json" | jq -e '
    (.backlog.records | any(.id == "keyword-scout" and .kind == "scout"))
      and (.backlog.records | any(.id == "keyword-local" and .kind == "ship"))
      and (.backlog.records | any(.id == "shipping-scout" and .kind == "scout"))
  ' >/dev/null || failures="${failures}canonical or explicit task kind was lost; "
  json=$(run "$home" "$fakebin" --json --all-landed) \
    || fail "Bearings failed for captain-approved deliveries"
  [ "$created_kind" = captain ] \
    || failures="${failures}wrapper-created call kind was ${created_kind:-absent}; "
  printf '%s' "$json" | jq -e '.landed | any(.id == "answered-question") | not' >/dev/null \
    || failures="${failures}PR-naming captain answer was listed; "
  printf '%s' "$json" | jq -e '.landed | any(.id == "created-local-question") | not' >/dev/null \
    || failures="${failures}wrapper-created local answer was listed; "
  printf '%s' "$json" | jq -e '.landed | any(.id == "legacy-local-question") | not' >/dev/null \
    || failures="${failures}legacy kindless local answer was listed; "
  # At the base commit the generic Done-row selector publishes this PR-naming
  # row, so this exclusion assertion fails when the selector fix is absent.
  printf '%s' "$json" | jq -e '.landed | any(.id == "done-pr-nondelivery") | not' >/dev/null \
    || failures="${failures}non-merged PR row was listed; "
  # At the base commit a scout can fall through to its pull request, so this
  # exclusion assertion fails when report ownership is not enforced.
  printf '%s' "$json" | jq -e '.landed | any(.id == "scout-pr-no-report") | not' >/dev/null \
    || failures="${failures}reportless scout PR was listed; "
  printf '%s' "$json" | jq -e '.landed | any(.id == "discarded-scout") | not' >/dev/null \
    || failures="${failures}discarded scout was listed as delivered; "
  "$TASKS_AXI_BIN" show discarded-scout --full --file "$main_backlog" \
    | grep -Fxq '  body: discarded' \
    || failures="${failures}discarded scout note was not retained in backlog; "
  # At the base commit a ship can fall through to a report path, so this
  # exclusion assertion fails when artifact-kind ownership is not enforced.
  printf '%s' "$json" | jq -e '.landed | any(.id == "ship-reported-path") | not' >/dev/null \
    || failures="${failures}reported ship row was listed; "
  # At the base commit pull-request links render ahead of report links, so this
  # artifact assertion fails by receiving report_pr instead of report_path.
  printf '%s' "$json" | jq -e --arg report_path "$report_path" \
    '.landed | any(.id == "reported-scout" and .artifact == $report_path)' >/dev/null \
    || failures="${failures}reported scout artifact was missing; "
  printf '%s' "$json" | jq -e \
    '.landed | any(.id == "local-delivery" and .artifact == "local main")' >/dev/null \
    || failures="${failures}local-only artifact was missing; "
  printf '%s' "$json" | jq -e --arg report "$keyword_report" \
    '.landed | any(.id == "keyword-scout" and .artifact == $report)' >/dev/null \
    || failures="${failures}canonical keyword scout was missing; "
  printf '%s' "$json" | jq -e \
    '.landed | any(.id == "keyword-local" and .artifact == "local main")' >/dev/null \
    || failures="${failures}canonical keyword local delivery was missing; "
  # tasks-axi records `done --note` as an indented body line, so this artifact
  # assertion fails whenever the note is read from the row title alone.
  printf '%s' "$json" | jq -e \
    '.landed | any(.id == "noted-local" and .artifact == "local main")' >/dev/null \
    || failures="${failures}recorded-note local delivery artifact was missing; "
  # A kindless row records the same landing, so reading the note from the body
  # must not cost it the section it reached while that note went unparsed.
  printf '%s' "$json" | jq -e \
    '.landed | any(.id == "legacy-noted-local" and .artifact == "local main")' >/dev/null \
    || failures="${failures}kindless local delivery was missing; "
  printf '%s' "$json" | jq -e --arg report "$shipping_report" \
    '.landed | any(.id == "shipping-scout" and .artifact == $report)' >/dev/null \
    || failures="${failures}longer-word explicit scout kind was lost; "
  [ -z "$failures" ] || fail "$failures$json"
  [ ! -s "$home/net.log" ] \
    || fail "kind-owned landed selection made a network call: $(cat "$home/net.log")"
  pass "landed accepts only kind-owned delivery artifacts while answered questions stay out"
}

test_kind_fallback_matches_tasks_axi_word_boundaries() {
  local home fakebin id title kind producer_kind fleet_json json
  [ -n "$TASKS_AXI_BIN" ] || fail "tasks-axi is required for the kind-boundary regression"
  fm_tasks_axi_compatible || {
    echo "skip: installed tasks-axi predates ${FM_TASKS_AXI_MIN}, so the real backlog mutations this regression needs are refused"
    return 0
  }
  home=$(make_home kind-word-boundaries)
  fakebin=$(make_fakebin "$home")
  : > "$home/net.log"
  : > "$home/expected.jsonl"
  while IFS='|' read -r id title kind; do
    "$TASKS_AXI_BIN" add "$id" "$title" --start --file "$home/data/backlog.md" >/dev/null \
      || fail "could not create keyword fixture $id"
    "$TASKS_AXI_BIN" 'done' "$id" --report "data/$id/report.md" \
      --file "$home/data/backlog.md" >/dev/null || fail "could not complete keyword fixture $id"
    producer_kind=$("$TASKS_AXI_BIN" show "$id" --full --file "$home/data/backlog.md" \
      | sed -n 's/^  kind: *//p' | head -1)
    [ "$producer_kind" = "${kind/-/task}" ] || fail "tasks-axi kind differs for $title: $producer_kind"
    jq -cn --arg id "$id" --arg kind "$kind" \
      '{id:$id,kind:(if $kind == "-" then null else $kind end)}' >> "$home/expected.jsonl"
  done <<'EOF'
scout-colon|SCOUT: investigate regression|scout
scout-unicode|SCOUTé investigate|scout
scout-longer|SCOUTING investigate|-
scout-underscore|SCOUT_investigate|-
scout-digit|SCOUT7 investigate|-
scout-lowercase|scout: investigate|-
scout-nonleading|Investigate SCOUT: regression|-
ship-colon|SHIP: implement|ship
ship-unicode|SHIPé implement|ship
ship-longer|SHIPPING implement|-
EOF
  fleet_json=$(PATH="$fakebin:$PATH" FM_HOME="$home" NET_LOG="$home/net.log" \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json) || fail "keyword fleet snapshot failed"
  printf '%s' "$fleet_json" | jq -e --slurpfile expected "$home/expected.jsonl" \
    '(.backlog.records | length) == ($expected | length)' >/dev/null \
    || fail "producer fixture rows were archived before comparison"
  printf '%s' "$fleet_json" | jq -e --slurpfile expected "$home/expected.jsonl" '
    (.backlog.records | map({id,kind}) | sort_by(.id)) == ($expected | sort_by(.id))
  ' >/dev/null || fail "snapshot kinds differ from tasks-axi word boundaries: $fleet_json"
  json=$(run "$home" "$fakebin" --json --all-landed) || fail "keyword bearings failed"
  printf '%s' "$json" | jq -e --slurpfile expected "$home/expected.jsonl" '
    (.landed | map({id,artifact}) | sort_by(.id)) ==
      ($expected | map(select(.kind == "scout") | {id,artifact:("data/" + .id + "/report.md")}) | sort_by(.id))
  ' >/dev/null || fail "keyword scout deliveries differ from producer kinds: $json"
  [ ! -s "$home/net.log" ] || fail "keyword projection made a network call"
  pass "kind fallback matches tasks-axi word boundaries and preserves scout deliveries"
}

test_landed_preserves_kindless_v1_summary_reports() {
  local parent fakebin remote_home json freshness epoch=1100
  parent=$(make_home kindless-v1-reports)
  make_remote_ledger_fleet "$parent" 1
  remote_home="$TMP_ROOT/remote-ledger-home-1"
  fakebin=$(make_remote_ledger_ssh "$parent/remote-ssh")
  jq '
    .landed = [
      {id:"legacy-report",title:"Scout report",report_path:"data/scout/report.md",completion:{verb:"reported",date:"2026-09-01"}},
      {id:"legacy-pr",title:"Merged change",report_path:"data/scout/report.md",pr_url:"https://github.com/o/r/pull/1",completion:{verb:"merged",date:"2026-09-01"}},
      {id:"legacy-local",title:"Local delivery",report_path:"data/scout/report.md",local_note:"local main",completion:{verb:"done",date:"2026-09-01"}}
    ] | .counts.landed = (.landed | length)
  ' "$remote_home/state/home-summary.json" > "$remote_home/state/legacy-summary.json"
  mv "$remote_home/state/legacy-summary.json" "$remote_home/state/home-summary.json"
  for freshness in fresh cached; do
    json=$(run_remote_ledger_bearings "$parent" "$fakebin" "$epoch") \
      || fail "kindless v1 summary bearings failed"
    printf '%s' "$json" | jq -e --arg freshness "$freshness" '
      (.secondmates | any(.id == "ledger-1" and .freshness == $freshness))
      and (.landed | map({id,artifact,owner}) | sort_by(.id)) == [
        {id:"legacy-local",artifact:"local main",owner:"ledger-1"},
        {id:"legacy-pr",artifact:"https://github.com/o/r/pull/1",owner:"ledger-1"},
        {id:"legacy-report",artifact:"data/scout/report.md",owner:"ledger-1"}
      ]
    ' >/dev/null || fail "kindless v1 $freshness artifacts were lost: $json"
    rm -f "$remote_home/state/home-summary.json"
    epoch=1200
  done
  pass "kindless v1 summaries retain report artifacts from fresh and cached ledgers"
}

test_landed_default_balances_dominant_and_sparse_homes() {
  local home dominant sparse_a sparse_b sparse_c fakebin json i actual expected
  home=$(make_home landed-balanced-default)
  : > "$home/data/secondmates.md"
  printf '## Done\n' > "$home/data/backlog.md"
  dominant=$(make_landed_secondmate "$home" dominant)
  sparse_a=$(make_landed_secondmate "$home" sparse-a)
  sparse_b=$(make_landed_secondmate "$home" sparse-b)
  sparse_c=$(make_landed_secondmate "$home" sparse-c)
  i=1
  while [ "$i" -le 12 ]; do
    append_landed_row "$dominant" "$(printf 'dominant-landed-%02d' "$i")" \
      "$(printf 'Dominant landed %02d' "$i")" "$(printf '2026-07-%02d' "$((31 - i))")"
    i=$((i + 1))
  done
  i=1
  while [ "$i" -le 2 ]; do
    append_landed_row "$sparse_a" "$(printf 'sparse-a-landed-%02d' "$i")" \
      "$(printf 'Sparse A landed %02d' "$i")" "$(printf '2026-07-%02d' "$((12 - i))")"
    append_landed_row "$sparse_b" "$(printf 'sparse-b-landed-%02d' "$i")" \
      "$(printf 'Sparse B landed %02d' "$i")" "$(printf '2026-07-%02d' "$((10 - i))")"
    append_landed_row "$sparse_c" "$(printf 'sparse-c-landed-%02d' "$i")" \
      "$(printf 'Sparse C landed %02d' "$i")" "$(printf '2026-07-%02d' "$((8 - i))")"
    i=$((i + 1))
  done
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  actual=$(printf '%s' "$json" | jq -r '.landed[] | "\(.owner)/\(.id)"')
  expected='dominant/dominant-landed-01
sparse-a/sparse-a-landed-01
sparse-b/sparse-b-landed-01
sparse-c/sparse-c-landed-01
dominant/dominant-landed-02
sparse-a/sparse-a-landed-02'
  [ "$actual" = "$expected" ] || fail "default landed selection was not balanced across homes: $actual"
  printf '%s' "$json" | jq -e '
    (.landed | length) == 6
      and ([.landed[].owner] | unique | length) == 4
      and ([.omitted[].surface] | any(test("landed showing 6 of 12")))
  ' >/dev/null || fail "balanced landed default did not preserve cap disclosure: $json"
  pass "default landed selection balances one dominant home with sparse homes"
}

test_landed_default_refills_capacity_after_sparse_homes_exhaust() {
  local home dominant sparse fakebin json actual expected i
  home=$(make_home landed-sparse-refill)
  : > "$home/data/secondmates.md"
  printf '## Done\n' > "$home/data/backlog.md"
  dominant=$(make_landed_secondmate "$home" dominant)
  sparse=$(make_landed_secondmate "$home" sparse)
  i=1
  while [ "$i" -le 5 ]; do
    append_landed_row "$dominant" "$(printf 'dominant-landed-%02d' "$i")" \
      "$(printf 'Dominant landed %02d' "$i")" "$(printf '2026-07-%02d' "$((20 - i))")"
    i=$((i + 1))
  done
  append_landed_row "$sparse" sparse-landed-01 "Sparse landed 01" 2026-07-01
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  actual=$(printf '%s' "$json" | jq -r '.landed[] | "\(.owner)/\(.id)"')
  expected='dominant/dominant-landed-01
sparse/sparse-landed-01
dominant/dominant-landed-02
dominant/dominant-landed-03
dominant/dominant-landed-04
dominant/dominant-landed-05'
  [ "$actual" = "$expected" ] || fail "sparse homes wasted landed capacity: $actual"
  pass "landed selection refills capacity after sparse homes exhaust"
}

test_landed_default_uses_deterministic_home_order_when_homes_exceed_cap() {
  local home mate fakebin json actual expected i id
  home=$(make_home landed-home-order)
  : > "$home/data/secondmates.md"
  printf '## Done\n' > "$home/data/backlog.md"
  i=1
  while [ "$i" -le 8 ]; do
    id=$(printf 'home-%02d' "$i")
    mate=$(make_landed_secondmate "$home" "$id")
    append_landed_row "$mate" "$id-landed-01" "$id landed 01" 2026-07-10
    i=$((i + 1))
  done
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  actual=$(printf '%s' "$json" | jq -r '.landed[] | "\(.owner)/\(.id)"')
  expected='home-01/home-01-landed-01
home-02/home-02-landed-01
home-03/home-03-landed-01
home-04/home-04-landed-01
home-05/home-05-landed-01
home-06/home-06-landed-01'
  [ "$actual" = "$expected" ] || fail "landed home-order tie was not deterministic: $actual"
  printf '%s' "$json" | jq -e '
    ([.omitted[].surface] | any(test("landed showing 6 of 8")))
  ' >/dev/null || fail "more-homes-than-cap omission was not disclosed: $json"
  pass "landed selection uses deterministic home order when homes exceed the cap"
}

test_landed_default_preserves_internal_order_for_ties() {
  local home tie_a tie_b fakebin json actual expected
  home=$(make_home landed-ties)
  : > "$home/data/secondmates.md"
  printf '## Done\n' > "$home/data/backlog.md"
  tie_a=$(make_landed_secondmate "$home" tie-a)
  tie_b=$(make_landed_secondmate "$home" tie-b)
  append_landed_row "$tie_b" tie-b-a "Tie B A" 2026-07-10
  append_landed_row "$tie_b" tie-b-z "Tie B Z" 2026-07-10
  append_landed_row "$tie_a" tie-a-a "Tie A A" 2026-07-10
  append_landed_row "$tie_a" tie-a-z "Tie A Z" 2026-07-10
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  actual=$(printf '%s' "$json" | jq -r '.landed[] | "\(.owner)/\(.id)"')
  expected='tie-a/tie-a-z
tie-b/tie-b-z
tie-a/tie-a-a
tie-b/tie-b-a'
  [ "$actual" = "$expected" ] || fail "landed tie ordering changed: $actual"
  pass "landed selection preserves deterministic home and internal tie ordering"
}

test_landed_default_handles_no_landed_items() {
  local home fakebin json
  home=$(make_home landed-empty)
  : > "$home/data/secondmates.md"
  printf '## Done\n' > "$home/data/backlog.md"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.landed | length) == 0
      and ([.omitted[].surface] | any(test("landed")) | not)
  ' >/dev/null || fail "empty landed set was not handled cleanly: $json"
  pass "landed selection handles no landed items"
}

test_all_landed_keeps_complete_global_order() {
  local home alpha beta fakebin json actual expected
  home=$(make_home landed-all-order)
  : > "$home/data/secondmates.md"
  printf '## Done\n' > "$home/data/backlog.md"
  alpha=$(make_landed_secondmate "$home" alpha)
  beta=$(make_landed_secondmate "$home" beta)
  append_landed_row "$alpha" alpha-old "Alpha old" 2026-07-01
  append_landed_row "$alpha" alpha-new "Alpha new" 2026-07-09
  append_landed_row "$beta" beta-new "Beta new" 2026-07-10
  append_landed_row "$beta" beta-mid "Beta mid" 2026-07-05
  fakebin=$(make_fakebin "$home")
  json=$(FM_BEARINGS_LANDED=1 run "$home" "$fakebin" --json --all-landed)
  actual=$(printf '%s' "$json" | jq -r '.landed[] | "\(.owner)/\(.id)"')
  expected='beta/beta-new
alpha/alpha-new
beta/beta-mid
alpha/alpha-old'
  [ "$actual" = "$expected" ] || fail "--all-landed global order changed: $actual"
  printf '%s' "$json" | jq -e '
    (.landed | length) == 4
      and ([.omitted[].surface] | any(test("landed|snapshot layer")) | not)
  ' >/dev/null || fail "--all-landed no longer revealed the complete landed set: $json"
  pass "--all-landed keeps the complete global landed output"
}

# The roll-up stays bounded: a per-home cap and an overall cap, both disclosed in
# omitted[], with --all-landed as the counted expansion knob. This also covers the
# previously-silent main-home landed truncation.
test_landed_bounded_and_disclosed() {
  local home mate fakebin json i expected actual
  home=$(make_home mate-landed-caps); write_fixture "$home"
  mate=$(fixture_mate_home "$home")
  {
    printf '## In flight\n'
    printf '%s\n\n' '- [ ] mate - Decide subscription order (repo: firstmate) (kind: ship) (since 2026-07-11)'
    printf '## Done\n'
  } > "$mate/data/backlog.md"
  i=1
  while [ "$i" -le 12 ]; do
    printf -- '- [x] mate-landed-%02d - Secondmate fix %02d (repo: firstmate) (kind: ship) (merged 2026-06-%02d)\n' \
      "$i" "$i" "$((13 - i))" >> "$mate/data/backlog.md"
    i=$((i + 1))
  done
  fakebin=$(make_fakebin "$home")
  json=$(FM_BEARINGS_LANDED=20 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.landed[].id | select(startswith("mate-landed-"))] | length) == 10
      and ([.omitted[].surface] | any(test("snapshot layer")))
  ' >/dev/null || fail "default landed path must retain and disclose the snapshot per-home cap: $json"
  json=$(FM_BEARINGS_LANDED=1 run "$home" "$fakebin" --json --all-landed)
  expected=done-a
  i=1
  while [ "$i" -le 12 ]; do
    expected="$expected
$(printf 'mate-landed-%02d' "$i")"
    i=$((i + 1))
  done
  expected=$(printf '%s\n' "$expected" | LC_ALL=C sort)
  actual=$(printf '%s' "$json" | jq -r '.landed[].id' | LC_ALL=C sort)
  [ "$actual" = "$expected" ] || fail "--all-landed returned wrong identities: $actual"
  printf '%s' "$json" | jq -e '
    (.landed | length) == 13
      and ([.omitted[].surface] | any(test("landed|snapshot layer")) | not)
  ' >/dev/null || fail "--all-landed must reveal the exact full landed set: $json"
  pass "landed stays bounded with per-home + overall caps and omitted[] disclosure"
}

# Bearings projects authoritative structured state rather than inventing return
# policy. A live blocked child remains a live in-flight record with state=blocked
# and an open blocker; it must never be converted into a queued `gates` record.
# The return-catch-up owner prevents this state from reaching ordinary rendering
# during an away return, while this test pins Bearings' own projection boundary.
test_live_blocker_is_not_charted_queue_work() {
  local home fakebin json
  home=$(make_home live-blocker); write_fixture "$home"
  printf 'blocked [key=synthetic-dependency]: firstmate can refresh the synthetic token\n' > "$home/state/ship-task.status"
  record_claude_state "$home/state" ship-task idle
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.in_flight | any(.[]; .id == "ship-task" and .state == "blocked"))
      and (.decisions_open | any(.[]; .id == "ship-task") | not)
      and (.gates | any(.[]; .id == "ship-task") | not)
  ' >/dev/null || fail "live blocked work was projected as queued/deferred work: $json"
  pass "Bearings keeps a live blocker in structured live state and never converts it to Charted Next queue work"
}

# Captain's Call is populated only from the durable keyed open-decision set. The
# anti-leak guard: action-free highlights - a working task, a completed scout,
# queued/gated items, landed work - must never surface as an open decision, so they
# cannot leak into Captain's Call. The standard fixture has exactly one genuine open
# decision (the secondmate's structured captain hold).
test_captains_call_anti_leak() {
  local home fakebin json canonical
  home=$(make_home anti-leak); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  jq -n -e --argjson bearings "$json" --argjson canonical "$canonical" '
    ([$bearings.decisions_open[].id] == ["mate/mate-decision-race"])
      and ($canonical.secondmate_current.records[] | select(.id == "mate")
        | (.decisions_open | any(.source == "status"))
          and (.decisions_open | any(.source == "backlog")))
      and ([$bearings.decisions_open[].id] | index("ship-task") | not)
      and ([$bearings.decisions_open[].id] | index("scout-x") | not)
      and ([$bearings.decisions_open[].id] | index("external-wait") | not)
      and ([$bearings.decisions_open[].id] | index("done-a") | not)
      and ([$bearings.decisions_open[].id] | index("mate-landed") | not)
      and ([$bearings.decisions_open[].id] | index("live-gate") | not)
      and ([$bearings.decisions_open[].id] | index("dead-gate") | not)
  ' >/dev/null || fail "only genuine open decisions may feed Captain's Call: $json"
  pass "action-free items (working/done/queued/landed) do not leak into Captain's Call"
}

# R1: main-home orphan in-flight and unstructured current rows must not vanish
# silently. Meta remains the sole live-work inventory; disclosure is via
# main_inventory + omitted[] + a Charted Next gate line, never fake Underway.
test_main_orphan_in_flight_is_disclosed_not_invented() {
  local home fakebin json canonical
  home=$(make_home main-orphan)
  : > "$home/data/secondmates.md"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] only-orphan - Structured in flight without meta (repo: firstmate) (kind: ship) (since 2026-07-11)

## Queued

## Done
EOF
  fakebin=$(make_fakebin "$home")
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .main_inventory.valid == false
      and .main_inventory.reason == "in-flight backlog item has no child metadata"
      and (.main_inventory.orphan_in_flight == ["only-orphan"])
      and .main_inventory.unstructured_current_count == 0
      and (.tasks | length) == 0
  ' >/dev/null || fail "canonical main inventory missed orphan: $canonical"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.in_flight | length) == 0
      and ([.in_flight[].id] | index("only-orphan") | not)
      and ([.decisions_open[].id] | index("only-orphan") | not)
      and (.gates | any(.id == "(main-inventory)"
        and (.title | contains("in-flight backlog item has no child metadata"))))
      and (.omitted | any(.surface == "main in-flight backlog item(s) have no child metadata: 1"))
  ' >/dev/null || fail "orphan in-flight was invented or not disclosed: $json"
  pass "main orphan in-flight stays out of Underway and is disclosed in omitted/gates"
}

test_main_unstructured_current_is_disclosed_with_structured_sibling() {
  local home fakebin json canonical
  home=$(make_home main-unstructured)
  : > "$home/data/secondmates.md"
  mkdir -p "$home/projects/structured-ship"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
this current row is not structured
- [ ] structured-ship - Visible structured sibling (repo: firstmate) (kind: ship) (since 2026-07-11)

## Queued
another free-form note without checkbox
- [ ] structured-queued - Structured queued (repo: firstmate) (kind: ship)

## Done
EOF
  fm_write_meta "$home/state/structured-ship.meta" \
    "window=firstmate:fm-structured-ship" \
    "worktree=$home/projects/structured-ship" \
    "project=firstmate" \
    "harness=codex" \
    "kind=ship" \
    "mode=no-mistakes"
  printf 'working: structured sibling still projects\n' > "$home/state/structured-ship.status"
  fakebin=$(make_fakebin "$home")
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .main_inventory.valid == false
      and .main_inventory.reason == "unstructured current backlog row"
      and .main_inventory.unstructured_current_count == 2
      and (.main_inventory.orphan_in_flight | length) == 0
  ' >/dev/null || fail "canonical main inventory missed unstructured current: $canonical"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.in_flight[].id] == ["structured-ship"])
      and ([.gates[].id] | index("structured-queued") != null)
      and (.gates | any(.id == "(main-inventory)"
        and (.title | contains("unstructured current backlog row"))))
      and (.omitted | any(.surface == "main unstructured current backlog row(s): 2"))
      and ([.decisions_open[].id] | index("(main-inventory)") | not)
  ' >/dev/null || fail "unstructured current not disclosed or structured sibling lost: $json"
  pass "main unstructured current is disclosed while structured siblings still project"
}

test_main_orphan_counterfactual_meta_clears_inventory_warning() {
  local home fakebin json_before json_after
  home=$(make_home main-orphan-counterfactual)
  : > "$home/data/secondmates.md"
  mkdir -p "$home/projects/orphan-ship"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] orphan-ship - Gains meta in counterfactual (repo: firstmate) (kind: ship) (since 2026-07-11)
- [ ] visible-ship - Already live (repo: firstmate) (kind: ship) (since 2026-07-11)

## Queued
- [ ] queued-ship - Ordinary queue (repo: firstmate) (kind: ship)

## Done
EOF
  fm_write_meta "$home/state/visible-ship.meta" \
    "window=firstmate:fm-visible-ship" \
    "worktree=$home/projects/orphan-ship" \
    "project=firstmate" \
    "harness=codex" \
    "kind=ship" \
    "mode=no-mistakes"
  printf 'working: visible sibling\n' > "$home/state/visible-ship.status"
  fakebin=$(make_fakebin "$home")
  json_before=$(run "$home" "$fakebin" --json)
  printf '%s' "$json_before" | jq -e '
    ([.in_flight[].id] == ["visible-ship"])
      and ([.in_flight[].id] | index("orphan-ship") | not)
      and (.omitted | any(.surface == "main in-flight backlog item(s) have no child metadata: 1"))
      and (.gates | any(.id == "(main-inventory)"))
      and ([.gates[].id] | index("queued-ship") != null)
  ' >/dev/null || fail "pre-meta orphan fixture failed: $json_before"
  fm_write_meta "$home/state/orphan-ship.meta" \
    "window=firstmate:fm-orphan-ship" \
    "worktree=$home/projects/orphan-ship" \
    "project=firstmate" \
    "harness=codex" \
    "kind=ship" \
    "mode=no-mistakes"
  printf 'working: orphan now has meta\n' > "$home/state/orphan-ship.status"
  json_after=$(run "$home" "$fakebin" --json)
  printf '%s' "$json_after" | jq -e '
    ([.in_flight[].id] | sort) == ["orphan-ship", "visible-ship"]
      and ([.omitted[].surface] | any(test("main in-flight backlog item")) | not)
      and ([.gates[].id] | index("(main-inventory)") | not)
      and ([.decisions_open[].id] | index("orphan-ship") | not)
  ' >/dev/null || fail "adding meta did not clear inventory warning or project orphan: $json_after"
  pass "counterfactual meta clears main inventory warning and projects the live task"
}

seed_working_child() {  # <mate-home> <id> <doing> [repo]
  local mate=$1 id=$2 doing=$3 repo=${4-sample} repo_field=
  mkdir -p "$mate/projects/$id"
  [ -z "$repo" ] || repo_field=" (repo: $repo)"
  printf -- '- [ ] %s - %s%s (kind: ship) (since 2026-07-13)\n' \
    "$id" "$doing" "$repo_field" >> "$mate/data/backlog.md"
  fm_write_meta "$mate/state/$id.meta" \
    "window=firstmate:fm-$id" "worktree=$mate/projects/$id" "project=sample" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$mate/state" "$id" busy
  printf 'working: %s\n' "$doing" > "$mate/state/$id.status"
}

test_working_captain_holds_keep_their_bucket_surfaces() {
  local home mate fakebin id summary json expanded
  home=$(make_home working-hold-buckets)
  mate="$TMP_ROOT/working-hold-buckets-mate"
  : > "$home/data/secondmates.md"
  make_valid_secondmate_home working-mate "$mate"
  append_secondmate_registry "$home" working-mate "$mate"

  for home in "$home" "$mate"; do
    cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] working-live - Working live call (repo: sample) (kind: captain) (hold: choose release route) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] working-live-two - Second working live call (repo: sample) (kind: captain) (hold: choose backup route) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] working-blocked - Working blocked call blocked-by: blocker-alpha-123456789012345678901234567890 blocked-by: blocker-beta-123456789012345678901234567890 (repo: sample) (kind: captain) (hold: choose blocked route) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] working-dated - Working dated call (repo: sample) (kind: captain) (hold: choose dated route) (hold-kind: captain) (hold-until: 2026-08-01)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] working-aged - Working aged call (repo: sample) (kind: captain) (hold: choose aged route) (hold-kind: captain)
  Captain hold set: 2026-06-01T00:00:00Z

## Queued

## Done
EOF
    for id in working-live working-live-two working-blocked working-dated working-aged; do
      mkdir -p "$home/projects/$id"
      fm_write_meta "$home/state/$id.meta" \
        "window=firstmate:fm-$id" "worktree=$home/projects/$id" "project=sample" \
        "harness=claude" "kind=ship" "mode=no-mistakes"
      record_claude_state "$home/state" "$id" busy
      printf 'working: active held work\n' > "$home/state/$id.status"
    done
  done
  home=$(make_home working-hold-buckets)
  fakebin=$(make_fakebin "$home")

  summary=$(PATH="$fakebin:$PATH" FM_HOME="$mate" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_SECONDMATE_DECISIONS=1 \
    "$ROOT/bin/fm-fleet-snapshot.sh" --secondmate-home-summary)
  printf '%s' "$summary" | jq -e '
    ([.decisions_open[].id] == ["working-live"])
      and ([.queued[].id] | contains(["working-live", "working-live-two", "working-blocked", "working-dated", "working-aged"]))
      and ([.queued[] | select(.hold_bucket != null)] | length) == 5
  ' >/dev/null || fail "working captain holds were filtered from the secondmate summary: $summary"

  json=$(FM_SNAPSHOT_SECONDMATE_DECISIONS=1 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.in_flight[].id] | contains([
      "working-live", "working-live-two", "working-blocked", "working-dated", "working-aged",
      "working-mate/working-live", "working-mate/working-live-two", "working-mate/working-blocked",
      "working-mate/working-dated", "working-mate/working-aged"]))
      and (.decisions_open | any(.id == "working-live"))
      and (.decisions_open | any(.id == "working-live-two"))
      and (.decisions_open | any(.id == "working-mate/working-live"))
      and (.decisions_open | any(.id == "working-mate/working-live-two") | not)
      and ([.decisions_open[] | select(.id == "working-blocked" or .id == "working-dated" or .id == "working-aged"
          or .id == "working-mate/working-blocked" or .id == "working-mate/working-dated"
          or .id == "working-mate/working-aged")] | length) == 0
      and ([.gates[] | select(.id == "working-live" or .id == "working-live-two")] | length) == 0
      and ([.gates[] | select(.id == "working-blocked" and .owner == "(main)"
          and .blocked_by == "blocker-alpha-123456789012345678901234567890,blocker-beta-123456789012345678901234567890")] | length) == 1
      and ([.gates[] | select(.id == "working-dated" and .owner == "(main)" and (.reason | startswith("until 2026-08-01")))] | length) == 1
      and ([.gates[] | select(.id == "working-aged" and .owner == "(main)" and (.reason | startswith("held 40d")))] | length) == 1
      and ([.gates[] | select(.id == "working-blocked" and .owner == "working-mate")] | length) == 1
      and ([.gates[] | select(.id == "working-dated" and .owner == "working-mate")] | length) == 1
      and ([.gates[] | select(.id == "working-aged" and .owner == "working-mate")] | length) == 1
  ' >/dev/null || fail "working captain holds did not surface in Underway and exactly one default decision bucket: $json"

  expanded=$(FM_SNAPSHOT_SECONDMATE_DECISIONS=1 run "$home" "$fakebin" --json --all-decisions --all-queued)
  printf '%s' "$expanded" | jq -e '
    ([.in_flight[].id] | contains([
      "working-live", "working-live-two", "working-blocked", "working-dated", "working-aged",
      "working-mate/working-live", "working-mate/working-live-two", "working-mate/working-blocked",
      "working-mate/working-dated", "working-mate/working-aged"]))
      and ([.decisions_open[].id]
        | contains(["working-live", "working-live-two", "working-blocked", "working-dated", "working-aged",
                    "working-mate/working-live", "working-mate/working-live-two", "working-mate/working-blocked",
                    "working-mate/working-dated", "working-mate/working-aged"]))
      and ([.decisions_open[] | select(.id == "working-mate/working-live")] | length) == 1
      and ([.decisions_open[] | select(.id == "working-mate/working-live-two")] | length) == 1
      and ([.decisions_open[] | select(
          (.id == "working-blocked" or .id == "working-mate/working-blocked")
          and (.summary | contains("blocked-by blocker-alpha-123456789012345678901234567890 +1 more"))
          and (.summary | length) <= 90)] | length) == 2
      and ([.gates[] | select(.id == "working-live" or .id == "working-live-two" or .id == "working-blocked"
          or .id == "working-dated" or .id == "working-aged")] | length) == 0
  ' >/dev/null || fail "--all-decisions did not keep working holds Underway and reveal each gate-free: $expanded"
  pass "working captain holds retain main and secondmate bucket surfaces"
}

test_active_children_project_independent_of_home_captain_hold() {
  local home mate fakebin json
  home=$(make_home underway-hold-parent)
  : > "$home/data/secondmates.md"
  mate="$TMP_ROOT/underway-hold-home"
  make_valid_secondmate_home busy-hold "$mate"
  append_secondmate_registry "$home" busy-hold "$mate"
  fakebin=$(make_fakebin "$home")

  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
EOF
  seed_working_child "$mate" child-a "first live child" ""
  seed_working_child "$mate" child-b "second live child"
  cat >> "$mate/data/backlog.md" <<'EOF'

## Queued
- [ ] release-call - Choose release route (repo: sample) (kind: captain) (hold: pick route A or B) (hold-kind: captain)

## Done
EOF
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.in_flight[].id] | sort) == ["busy-hold/child-a", "busy-hold/child-b"]
      and ([.in_flight[].state] | unique) == ["working"]
      and ([.in_flight[].repo] | unique) == ["sample"]
      and ([.in_flight[] | select(.id == "busy-hold")] | length) == 0
      and ([.decisions_open[] | select(.id == "busy-hold/release-call"
        and .verb == "captain-hold")] | length) == 1
      and (.secondmates | any(.id == "busy-hold" and .state == "captain_decision"))
  ' >/dev/null || fail "a captain hold hid active children from Underway: $json"

  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] release-call - Choose release route (repo: sample) (kind: captain) (hold: pick route A or B) (hold-kind: captain)

## Done
EOF
  rm -f "$mate/state/child-a.meta" "$mate/state/child-a.status" \
    "$mate/state/child-b.meta" "$mate/state/child-b.status"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.in_flight[] | select(.id | startswith("busy-hold/"))] | length) == 0
      and ([.decisions_open[] | select(.id == "busy-hold/release-call")] | length) == 1
      and (.secondmates | any(.id == "busy-hold" and .state == "captain_decision"))
  ' >/dev/null || fail "a hold-only home invented Underway rows: $json"

  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
EOF
  seed_working_child "$mate" child-a "first live child"
  seed_working_child "$mate" child-b "second live child"
  cat >> "$mate/data/backlog.md" <<'EOF'

## Queued

## Done
EOF
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.in_flight[].id] | sort) == ["busy-hold/child-a", "busy-hold/child-b"]
      and ([.decisions_open[] | select(.owner == "busy-hold")] | length) == 0
      and (.secondmates | any(.id == "busy-hold" and .state == "active_child_work"))
  ' >/dev/null || fail "active-children-only Underway projection changed: $json"
  pass "active children reach Underway independently of a home captain hold"
}

test_nameless_legacy_summary_uses_its_durable_identifier() {
  local parent remote_home fakebin json
  parent=$(make_home nameless-legacy-summary)
  make_remote_ledger_fleet "$parent" 1
  remote_home="$TMP_ROOT/remote-ledger-home-1"
  fakebin=$(make_remote_ledger_ssh "$parent/remote-ssh")
  jq '
    .active_children = [
      {id:"legacy-child",kind:"ship",state:"working",repo:null,
       source:"remote-ledger",doing:"running review"},
      {id:"blank-name-child",kind:"ship",state:"working",repo:null,name:" \t ",
       source:"remote-ledger",doing:"running tests"}
    ]
    | .counts.active_children = 2
    | .state = "active_child_work"
  ' "$remote_home/state/home-summary.json" > "$remote_home/state/legacy-summary.json"
  mv "$remote_home/state/legacy-summary.json" "$remote_home/state/home-summary.json"

  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100) \
    || fail "nameless legacy summary bearings failed"
  printf '%s' "$json" | jq -e '
    (.in_flight | any(.id == "ledger-1/legacy-child"
      and .name == "ledger-1/legacy-child"
      and .doing == "running review"
      and .name != .doing))
    and (.in_flight | any(.id == "ledger-1/blank-name-child"
      and .name == "ledger-1/blank-name-child"
      and .doing == "running tests"
      and .name != .doing))
  ' >/dev/null || fail "a blank legacy child name was not replaced by its id: $json"
  pass "blank legacy summary names use their durable identifier"
}

test_newest_filed_gates_are_selected_before_snapshot_bounds() {
  local home mate fakebin json i
  home=$(make_home newest-before-bounds)
  : > "$home/data/secondmates.md"
  printf '## In flight\n\n## Queued\n' > "$home/data/backlog.md"
  i=1
  while [ "$i" -le 20 ]; do
    printf -- '- [ ] old-%02d - Older gate %02d (repo: sample) (kind: ship) (since 2026-06-%02d)\n' \
      "$i" "$i" "$i" >> "$home/data/backlog.md"
    i=$((i + 1))
  done
  printf -- '- [ ] newest - Newest gate (repo: sample) (kind: ship) (since 2026-07-01)\n\n## Done\n' \
    >> "$home/data/backlog.md"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.gates | length) == 20 and .gates[0].id == "newest"
      and (.gates | any(.id == "old-01") | not)
  ' >/dev/null || fail "the bearings gate bound dropped the newest filed row: $json"

  mate="$TMP_ROOT/newest-before-bounds-mate"
  make_valid_secondmate_home bounded-mate "$mate"
  : > "$home/data/backlog.md"
  append_secondmate_registry "$home" bounded-mate "$mate"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] mate-eligible - Eligible remote gate (repo: sample) (kind: ship) (since 2026-07-08)
- [ ] mate-call-one - Newer captain call (repo: sample) (kind: captain) (hold: choose one) (hold-kind: captain) (since 2026-07-10)
- [ ] mate-call-two - Newest captain call (repo: sample) (kind: captain) (hold: choose two) (hold-kind: captain) (since 2026-07-11)

## Done
EOF
  json=$(FM_SNAPSHOT_SECONDMATE_QUEUED=2 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    [.gates[].id] == ["mate-eligible"]
      and (.decisions_open | any(.id == "bounded-mate/mate-call-one"))
      and (.decisions_open | any(.id == "bounded-mate/mate-call-two"))
  ' >/dev/null || fail "captain calls crowded eligible Charted work out of the bound: $json"
  pass "newest filed gates are selected before snapshot bounds"
}

# A captain scanning Underway must be able to tell WHICH task a row is, and the
# board orders Charted Next by the durable filed date, so both facts have to come
# out of fleet state rather than being invented at render time.
test_underway_and_gate_rows_carry_the_durable_name_and_filed_date() {
  local home mate fakebin json
  home=$(make_home durable-name-filed)
  : > "$home/data/secondmates.md"
  mate="$TMP_ROOT/durable-name-home"
  make_valid_secondmate_home named-mate "$mate"
  append_secondmate_registry "$home" named-mate "$mate"
  mkdir -p "$home/projects/main-wt"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] main-ship - Rename the fleet board rows (repo: firstmate) (kind: ship) (since 2026-07-09)

## Queued
- [ ] newer-gate - Filed later (repo: firstmate) (kind: ship) (since 2026-07-10)
- [ ] older-gate - Filed earlier (repo: firstmate) (kind: ship) (since 2026-07-01)
- [ ] undated-gate - Filed before dates were recorded (repo: firstmate) (kind: ship)

## Done
EOF
  fm_write_meta "$home/state/main-ship.meta" \
    "window=firstmate:fm-main-ship" "worktree=$home/projects/main-wt" "project=firstmate" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$home/state" main-ship busy
  printf 'working: no-mistakes review round 2\n' > "$home/state/main-ship.status"

  printf '## In flight\n' > "$mate/data/backlog.md"
  printf -- '- [ ] mate-child - Tighten the ledger contract (repo: sample) (kind: ship) (since 2026-07-08)\n' \
    >> "$mate/data/backlog.md"
  printf '\n## Queued\n\n## Done\n' >> "$mate/data/backlog.md"
  mkdir -p "$mate/projects/mate-child"
  fm_write_meta "$mate/state/mate-child.meta" \
    "window=firstmate:fm-mate-child" "worktree=$mate/projects/mate-child" "project=sample" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$mate/state" mate-child busy
  printf 'working: waiting on the pipeline\n' > "$mate/state/mate-child.status"

  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.in_flight | any(.id == "main-ship"
      and .name == "Rename the fleet board rows"
      and (.doing | type == "string") and (.doing | length) > 0
      and .doing != .name))
      and (.in_flight | any(.id == "named-mate/mate-child"
        and .name == "Tighten the ledger contract"
        and (.doing | type == "string") and (.doing | length) > 0
        and .doing != .name))
      and (.gates | any(.id == "newer-gate" and .filed == "2026-07-10"))
      and (.gates | any(.id == "older-gate" and .filed == "2026-07-01"))
      and (.gates | any(.id == "undated-gate" and .filed == null))
  ' >/dev/null || fail "durable Underway names or gate filed dates are missing: $json"
  pass "Underway rows carry the durable task name and gates carry their filed date"
}

test_gate_text_carries_the_full_gate_title_and_reason() {
  local home mate fakebin json full_json toon long_title blockers mate_title mate_reason
  home=$(make_home gate-text)
  : > "$home/data/secondmates.md"
  long_title="Make the Already packed with serial pack-screen warning readable on the smallest handheld scanner"
  blockers="blocker-alpha-123456789012345678901234567890,blocker-beta-123456789012345678901234567890,blocker-gamma-123456789012345678901234567890"
  cat > "$home/data/backlog.md" <<EOF
## In flight

## Queued
- [ ] long-gate - $long_title (repo: firstmate) (kind: ship) (since 2026-07-10)
- [ ] long-hold - Choose the scanner warning route blocked-by: $blockers (repo: firstmate) (kind: captain) (hold: waiting on the scanner vendor to confirm which firmware ships next quarter) (hold-kind: captain)

## Done
EOF
  # A secondmate's queued text crosses its home-summary handoff before the
  # projection sees it, so it must arrive just as whole as a main-home gate.
  mate="$TMP_ROOT/gate-text-home"
  make_valid_secondmate_home text-mate "$mate"
  append_secondmate_registry "$home" text-mate "$mate"
  mate_title="Amend the DC app guardrail to permit agent builds and runs inside the isolated simulator lane on every supported handheld scanner model"
  mate_reason="waiting on the scanner vendor to confirm which firmware ships next quarter and whether the simulator lane image can be redistributed to every agent home before the next release window opens"
  mate_title="$mate_title, then repeat the same guardrail amendment for the warehouse tablet lane, the receiving dock kiosk lane, the returns bench lane, the cycle count lane, and the outbound staging lane so that every agent build and run path stays inside an isolated simulator with no access to production devices, production credentials, the shared signing keys, or the release notarization accounts that the captain alone controls"
  mate_reason="$mate_reason, and until legal confirms that the redistributed image may include the vendor debugging symbols, the proprietary scanner driver bundle, the calibration fixtures, and the firmware update tooling that the simulator lane needs to reproduce field failures faithfully on every handheld scanner model the warehouse fleet still runs"
  cat > "$mate/data/backlog.md" <<EOF
## In flight

## Queued
- [ ] mate-long-hold - $mate_title (repo: sample) (kind: captain) (hold: $mate_reason) (hold-kind: captain) (hold-until: 2026-08-01) (since 2026-07-09)

## Done
EOF
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e --arg title "$long_title" '
    (.gates | any(.id == "long-gate" and (.title | endswith("…"))
      and (.title | length) < ($title | length)))
      and (.gates | any(.id == "long-hold" and (.reason | endswith("…"))))
      and all(.gates[]; has("title_full") | not)
      and all(.gates[]; has("reason_full") | not)
      and (.omitted | any(.reveal == "--fields gate-text"))
  ' >/dev/null || fail "the default digest gates lost their compact bounds: $json"

  full_json=$(run "$home" "$fakebin" --json --fields gate-text)
  printf '%s' "$full_json" | jq -e --arg title "$long_title" --arg blockers "$blockers" '
    (.gates | any(.id == "long-gate" and .title_full == $title
      and (.title | endswith("…"))))
      and (.gates | any(.id == "long-hold"
        and .reason_full == ("blocked-by " + $blockers
          + ": waiting on the scanner vendor to confirm which firmware ships next quarter")))
      and (.omitted | any(.reveal == "--fields gate-text") | not)
  ' >/dev/null || fail "--fields gate-text did not carry the full gate title and reason: $full_json"
  printf '%s' "$full_json" | jq -e --arg title "$mate_title" --arg reason "$mate_reason" '
    ($title | length) > 500 and ($reason | length) > 500
      and (.gates | any(.id == "mate-long-hold" and .owner == "text-mate"
        and .title_full == $title
        and .reason_full == ("until 2026-08-01: " + $reason)))
  ' >/dev/null || fail "a secondmate gate lost its full title or reason: $full_json"
  toon=$(run "$home" "$fakebin" --fields gate-text)
  assert_contains "$toon" "$long_title" "TOON did not carry the full gate title"
  pass "--fields gate-text carries each gate's full title and reason while the digest stays bounded"
}

test_mixed_secondmate_roles_partial_state_and_captain_readiness() {
  local home fakebin hibit wheel sshhip ha canonical json
  home=$(make_home mixed-domain-regressions)
  : > "$home/data/secondmates.md"
  hibit="$TMP_ROOT/mixed-hibit-home"
  wheel="$TMP_ROOT/mixed-wheel-home"
  sshhip="$TMP_ROOT/mixed-sshhip-home"
  ha="$TMP_ROOT/mixed-ha-home"
  make_valid_secondmate_home hibit "$hibit"
  make_valid_secondmate_home wheel "$wheel"
  make_valid_secondmate_home sshhip "$sshhip"
  make_valid_secondmate_home home-assistant "$ha"
  append_secondmate_registry "$home" hibit "$hibit"
  append_secondmate_registry "$home" wheel "$wheel"
  append_secondmate_registry "$home" sshhip "$sshhip"
  append_secondmate_registry "$home" home-assistant "$ha"

  mkdir -p "$hibit/projects/worker" "$wheel/projects/worker" "$sshhip/projects/child" "$ha/projects/prep"
  cat > "$hibit/data/backlog.md" <<'EOF'
## In flight
- [ ] dogfood-program - Long-lived dogfood program (repo: hibit) (kind: program)
- [ ] hibit-worker - Finalize progress (repo: hibit) (kind: ship)

## Queued

## Done
EOF
  fm_write_meta "$hibit/state/hibit-worker.meta" \
    "window=firstmate:fm-hibit-worker" "worktree=$hibit/projects/worker" "project=hibit" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$hibit/state" hibit-worker busy
  printf 'working: finalizing progress\n' > "$hibit/state/hibit-worker.status"

  cat > "$wheel/data/backlog.md" <<'EOF'
## In flight
- [ ] production-observation - Observe production (repo: wheelhouse) (kind: scout) (hold: documented no live worker) (hold-kind: external)
- [ ] wheel-worker - Initial triage (repo: wheelhouse) (kind: ship)

## Queued

## Done
EOF
  fm_write_meta "$wheel/state/wheel-worker.meta" \
    "window=firstmate:fm-wheel-worker" "worktree=$wheel/projects/worker" "project=wheelhouse" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$wheel/state" wheel-worker busy
  printf 'working: active validation\n' > "$wheel/state/wheel-worker.status"

  cat > "$sshhip/data/backlog.md" <<'EOF'
## In flight
- [ ] unreadable-child - Submit App Store build (repo: sshhip) (kind: ship)

## Queued
- [ ] reviewer-decision - Choose reviewer remediation (repo: sshhip) (kind: captain) (hold: choose reviewer remediation A or B) (hold-kind: captain)

## Done
- [x] prior-release - Prior release (repo: sshhip) (kind: ship) (done 2026-07-21)
EOF
  fm_write_meta "$sshhip/state/unreadable-child.meta" \
    "window=firstmate:dead-sshhip-child" "worktree=$sshhip/projects/child" "project=sshhip" \
    "harness=codex" "kind=ship" "mode=no-mistakes"

  cat > "$ha/data/backlog.md" <<'EOF'
## In flight
- [ ] prep - Prepare canary (repo: home-assistant) (kind: ship)

## Queued
- [ ] security - Security review (repo: home-assistant) (kind: ship)
- [ ] captain-run - Run captain canary blocked-by: prep blocked-by: security (repo: home-assistant) (kind: captain) (hold: captain runs canary) (hold-kind: captain)

## Done
EOF
  fm_write_meta "$ha/state/prep.meta" \
    "window=firstmate:fm-prep" "worktree=$ha/projects/prep" "project=home-assistant" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$ha/state" prep busy
  printf 'working: preparing canary\n' > "$ha/state/prep.status"

  fakebin=$(make_fakebin "$home")
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    (.secondmate_current.records[] | select(.id == "hibit")
      | .current.state == "active_child_work"
        and [.active_children[].id] == ["hibit-worker"]
        and ([.endpoints[].id] | index("dogfood-program") | not))
      and (.secondmate_current.records[] | select(.id == "wheel")
        | .current.state == "active_child_work"
          and [.active_children[].id] == ["wheel-worker"]
          and [.queued[].id] == ["production-observation"]
          and [.holds[].id] == ["production-observation"])
      and (.secondmate_current.records[] | select(.id == "sshhip")
        | .current.state == "unknown"
          and (.current.reason | contains("child current state unavailable: unreadable-child"))
          and .provenance.selected == "structured-home"
          and .provenance.summary_valid == false
          and .provenance.trust == "partial-structured"
          and .invalidity == {kind:"child_current_unavailable",ids:["unreadable-child"]}
          and [.decisions_open[].id] == ["reviewer-decision"]
          and [.holds[].id] == ["reviewer-decision"]
          and [.queued[].id] == ["reviewer-decision"]
          and [.landed[].id] == ["prior-release"]
          and [.endpoints[].id] == ["unreadable-child"]
          and .counts.decisions_open == 1
          and .counts.holds == 1
          and .counts.queued == 1
          and .counts.landed == 1
          and .counts.endpoints == 1)
      and (.secondmate_landed.partial | length) == 1
      and (.secondmate_landed.partial[0] | endswith("/mixed-sshhip-home"))
      and (.secondmate_landed.unreadable | length) == 0
      and (.secondmate_current.records[] | select(.id == "home-assistant")
        | .current.state == "active_child_work"
          and .decisions_open == []
          and [.active_children[].id] == ["prep"]
          and (.queued[] | select(.id == "captain-run")
            | .blocked_by_ids == ["prep", "security"]
              and .unresolved_blocker_ids == ["prep", "security"]
              and .captain_actionable == false))
  ' >/dev/null || fail "canonical mixed-domain classification was wrong: $canonical"
  json=$(run "$home" "$fakebin" --json --fields bodies --all-landed)
  printf '%s' "$json" | jq -e '
    ([.in_flight[].id] | sort) == ["hibit/hibit-worker", "home-assistant/prep", "wheel/wheel-worker"]
      and (.decisions_open | any(.id == "sshhip/reviewer-decision"))
      and (.decisions_open | any(.id == "home-assistant/captain-run") | not)
      and (.gates | any(.id == "production-observation" and .owner == "wheel"
        and .reason == "documented no live worker"))
      and (.gates | any(.id == "captain-run" and .owner == "home-assistant"
        and .blocked_by == "prep,security"))
      and (.secondmates | any(.id == "sshhip" and .state == "unknown"
        and (.reason | contains("unreadable-child"))))
  ' >/dev/null || fail "end-to-end mixed-domain projection was wrong: $json"

  sed '/unreadable-child/a\
- [ ] ordinary-orphan - Unowned release task (repo: sshhip) (kind: ship)' \
    "$sshhip/data/backlog.md" > "$sshhip/data/backlog.next"
  mv "$sshhip/data/backlog.next" "$sshhip/data/backlog.md"
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "sshhip")
    | .current.state == "unknown"
      and (.current.reason | contains("in-flight backlog item has no child metadata: ordinary-orphan"))
      and .provenance.selected == "structured-home"
      and .provenance.trust == "partial-structured"
      and .invalidity == {kind:"orphan_in_flight",ids:["ordinary-orphan"]}
      and [.decisions_open[].id] == ["reviewer-decision"]
      and [.holds[].id] == ["reviewer-decision"]
      and [.queued[].id] == ["reviewer-decision"]
      and [.landed[].id] == ["prior-release"]
      and [.endpoints[].id] == ["unreadable-child"]
  ' >/dev/null || fail "an ordinary orphan discarded a readable home alongside an unknown child: $canonical"
  sed '/ordinary-orphan/d' "$sshhip/data/backlog.md" > "$sshhip/data/backlog.next"
  mv "$sshhip/data/backlog.next" "$sshhip/data/backlog.md"

  sed '/unreadable-child/d' "$sshhip/data/backlog.md" > "$sshhip/data/backlog.next"
  mv "$sshhip/data/backlog.next" "$sshhip/data/backlog.md"
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "sshhip")
    | .current.state == "unknown"
      and (.current.reason | contains("live child state has no in-flight backlog item: unreadable-child=unknown"))
      and .provenance.selected == "structured-home"
      and .provenance.trust == "partial-structured"
      and .invalidity == {kind:"unowned_current",ids:["unreadable-child"]}
      and [.decisions_open[].id] == ["reviewer-decision"]
      and [.holds[].id] == ["reviewer-decision"]
      and [.queued[].id] == ["reviewer-decision"]
      and [.landed[].id] == ["prior-release"]
  ' >/dev/null || fail "an unowned unknown child discarded the readable home: $canonical"
  sed '/## In flight/a\
- [ ] unreadable-child - Submit App Store build (repo: sshhip) (kind: ship)' \
    "$sshhip/data/backlog.md" > "$sshhip/data/backlog.next"
  mv "$sshhip/data/backlog.next" "$sshhip/data/backlog.md"

  fm_write_meta "$wheel/state/production-observation.meta" \
    "window=firstmate:fm-production-observation" "worktree=$wheel/projects/worker" "project=wheelhouse" \
    "harness=claude" "kind=scout" "mode=scout"
  record_claude_state "$wheel/state" production-observation idle
  printf 'paused: observation is deliberately held\n' > "$wheel/state/production-observation.status"
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "wheel")
    | ([.queued[] | select(.id == "production-observation")] | length) == 1
      and ([.holds[] | select(.id == "production-observation")] | length) == 1
      and ([.endpoints[] | select(.id == "production-observation")] | length) == 1
  ' >/dev/null || fail "held metadata plus a real child duplicated or discarded the record: $canonical"

  fm_write_meta "$sshhip/state/unreadable-child.meta" \
    "window=firstmate:fm-unreadable-child" "worktree=$sshhip/projects/child" "project=sshhip" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$sshhip/state" unreadable-child busy
  printf 'working: app store submission restored\n' > "$sshhip/state/unreadable-child.status"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.id == "sshhip" and .state == "captain_decision" and .reason == "-"))
      and ([.decisions_open[] | select(.id == "sshhip/reviewer-decision")] | length) == 1
  ' >/dev/null || fail "restoring the SSHHIP child did not clear only its narrow warning: $json"

  cat > "$ha/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] security - Security review (repo: home-assistant) (kind: ship)
- [ ] captain-run - Run captain canary blocked-by: prep blocked-by: security (repo: home-assistant) (kind: captain) (hold: captain runs canary) (hold-kind: captain)

## Done
- [x] prep - Prepare canary (repo: home-assistant) (kind: ship) (done 2026-07-22)
EOF
  rm "$ha/state/prep.meta" "$ha/state/prep.status"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "home-assistant/captain-run") | not)
      and (.gates | any(.id == "captain-run" and .owner == "home-assistant" and .blocked_by == "security"))
  ' >/dev/null || fail "one remaining Home Assistant blocker became actionable: $json"

  cat > "$ha/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] captain-run - Run captain canary blocked-by: prep blocked-by: security (repo: home-assistant) (kind: captain) (hold: captain runs canary) (hold-kind: captain)

## Done
- [x] prep - Prepare canary (repo: home-assistant) (kind: ship) (done 2026-07-22)
- [x] security - Security review (repo: home-assistant) (kind: ship) (done 2026-07-22)
EOF
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.decisions_open[] | select(.id == "home-assistant/captain-run")] | length) == 1
      and (.gates | any(.id == "captain-run" and .owner == "home-assistant") | not)
  ' >/dev/null || fail "zero Home Assistant blockers did not yield exactly one captain action: $json"

  sed 's/blocked-by: security/blocked-by: missing/' "$ha/data/backlog.md" > "$ha/data/backlog.next"
  mv "$ha/data/backlog.next" "$ha/data/backlog.md"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "home-assistant/captain-run") | not)
      and (.gates | any(.id == "captain-run" and .owner == "home-assistant" and .blocked_by == "missing"))
  ' >/dev/null || fail "a missing Home Assistant blocker was treated as Done: $json"

  sed 's/(kind: program)/(kind: mystery)/' "$hibit/data/backlog.md" > "$hibit/data/backlog.next"
  mv "$hibit/data/backlog.next" "$hibit/data/backlog.md"
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "hibit")
    | .current.state == "active_child_work"
      and (.current.reason | contains("in-flight backlog item has no child metadata: dogfood-program"))
      and .provenance.selected == "structured-home"
      and .provenance.trust == "partial-structured"
      and .invalidity == {kind:"orphan_in_flight",ids:["dogfood-program"]}
      and [.active_children[].id] == ["hibit-worker"]
      and [.endpoints[].id] == ["hibit-worker"]
  ' >/dev/null || fail "an unrecognized worker kind hid the home's live work: $canonical"
  pass "mixed secondmate roles, partial state, and captain readiness project independently"
}

test_main_captain_readiness_matches_secondmate_projection() {
  local home fakebin json
  home=$(make_home main-captain-readiness)
  : > "$home/data/secondmates.md"
  mkdir -p "$home/projects/prep" "$home/projects/observation"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] observation - Held observation (repo: firstmate) (kind: scout) (hold: watch production) (hold-kind: external)
- [ ] prep - Prepare canary (repo: firstmate) (kind: ship)

## Queued
- [ ] review - Security review (repo: firstmate) (kind: ship)
- [ ] captain-run - Run captain canary blocked-by: prep blocked-by: review (repo: firstmate) (kind: captain) (hold: captain runs canary) (hold-kind: captain)

## Done
EOF
  fm_write_meta "$home/state/prep.meta" \
    "window=firstmate:fm-prep" "worktree=$home/projects/prep" "project=firstmate" \
    "harness=codex" "kind=ship" "mode=no-mistakes"
  printf 'working: preparing main canary\n' > "$home/state/prep.status"
  fm_write_meta "$home/state/observation.meta" \
    "window=firstmate:fm-observation" "worktree=$home/projects/observation" "project=firstmate" \
    "harness=codex" "kind=scout" "mode=scout"
  printf 'paused: observation is deliberately held\n' > "$home/state/observation.status"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.in_flight | any(.id == "prep"))
      and (.in_flight | any(.id == "observation") | not)
      and ([.gates[] | select(.id == "observation" and .reason == "watch production")] | length) == 1
      and (.decisions_open | any(.id == "captain-run") | not)
      and (.gates | any(.id == "captain-run" and .blocked_by == "prep,review"))
  ' >/dev/null || fail "main blocked captain action or held-child projection was wrong: $json"

  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] review - Security review (repo: firstmate) (kind: ship)
- [ ] captain-run - Run captain canary blocked-by: prep blocked-by: review (repo: firstmate) (kind: captain) (hold: captain runs canary) (hold-kind: captain)

## Done
- [x] prep - Prepare canary (repo: firstmate) (kind: ship) (done 2026-07-22)
EOF
  rm "$home/state/prep.meta" "$home/state/prep.status" \
    "$home/state/observation.meta" "$home/state/observation.status"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "captain-run") | not)
      and (.gates | any(.id == "captain-run" and .blocked_by == "review"))
  ' >/dev/null || fail "main one-blocker captain action became premature: $json"

  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] captain-run - Run captain canary blocked-by: prep blocked-by: review (repo: firstmate) (kind: captain) (hold: captain runs canary) (hold-kind: captain)

## Done
- [x] prep - Prepare canary (repo: firstmate) (kind: ship) (done 2026-07-22)
- [x] review - Security review (repo: firstmate) (kind: ship) (done 2026-07-22)
EOF
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.decisions_open[] | select(.id == "captain-run")] | length) == 1
      and (.gates | any(.id == "captain-run") | not)
  ' >/dev/null || fail "main zero-blocker captain action was not projected exactly once: $json"
  pass "main and secondmate captain actionability use the same blocker readiness"
}

test_task_teardown_during_metadata_capture_does_not_abort_snapshot() {
  local home fakebin real_cp output snapshot_pid i
  home=$(make_home metadata-teardown-race)
  fakebin=$(make_fakebin "$home")
  real_cp=$(command -v cp)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] a-hold - Stable local worker (repo: firstmate) (kind: ship)

## Queued

## Done
EOF
  fm_write_meta "$home/state/a-hold.meta" \
    "window=fixture:a-hold" "project=firstmate" "harness=claude" "kind=ship" "mode=no-mistakes"
  fm_write_meta "$home/state/z-gone.meta" \
    "window=fixture:z-gone" "project=firstmate" "harness=claude" "kind=ship" "mode=no-mistakes"
  printf 'working: stable fixture\n' > "$home/state/a-hold.status"
  cat > "$fakebin/cp" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    */a-hold.meta)
      : > "$FAKE_CP_STARTED"
      while [ ! -e "$FAKE_CP_RELEASE" ]; do sleep 0.01; done
      break
      ;;
  esac
done
exec "$REAL_CP" "$@"
SH
  chmod +x "$fakebin/cp"

  REAL_CP="$real_cp" FAKE_CP_STARTED="$home/cp-started" FAKE_CP_RELEASE="$home/cp-release" \
    run "$home" "$fakebin" --json > "$home/snapshot.json" &
  snapshot_pid=$!
  i=0
  while [ ! -e "$home/cp-started" ] && [ "$i" -lt 500 ]; do
    sleep 0.01
    i=$((i + 1))
  done
  if [ ! -e "$home/cp-started" ]; then
    kill "$snapshot_pid" 2>/dev/null || true
    wait "$snapshot_pid" 2>/dev/null || true
    fail "snapshot never entered metadata capture"
  fi
  rm -f "$home/state/z-gone.meta"
  : > "$home/cp-release"
  wait "$snapshot_pid" || fail "task teardown aborted the public Bearings snapshot"
  output=$(<"$home/snapshot.json")
  printf '%s' "$output" | jq -e '
    .schema == "fm-bearings.v1"
      and ([.in_flight[].id] | sort) == ["a-hold"]
  ' >/dev/null || fail "snapshot after concurrent teardown was not usable: $output"
  pass "task teardown during metadata capture is omitted without aborting the snapshot"
}

test_current_state_uses_captured_status_observation() {
  local home fakebin real_cp worktree json
  home=$(make_home captured-status-race)
  fakebin=$(make_fakebin "$home")
  real_cp=$(command -v cp)
  worktree="$home/projects/captured-status"
  mkdir -p "$worktree"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] captured-status - Captured status fixture (repo: firstmate) (kind: ship)

## Queued

## Done
EOF
  fm_write_meta "$home/state/captured-status.meta" \
    "window=fixture:captured-status" "worktree=$worktree" "project=firstmate" \
    "harness=claude" "kind=ship" "mode=no-mistakes" "spawn_gen=stable-generation"
  printf 'working: captured state\n' > "$home/state/captured-status.status"
  record_claude_state "$home/state" captured-status idle
  cat > "$fakebin/cp" <<'SH'
#!/usr/bin/env bash
"$REAL_CP" "$@" || exit
for arg in "$@"; do
  if [ "$arg" = "$RACE_STATUS" ] && mkdir "$RACE_ONCE" 2>/dev/null; then
    printf 'needs-decision[new]: appended after capture\n' >> "$RACE_STATUS"
    break
  fi
done
SH
  chmod +x "$fakebin/cp"

  json=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_NOW_EPOCH=1783792800 NET_LOG="$home/net.log" REAL_CP="$real_cp" \
    RACE_ONCE="$home/status-race-once" RACE_STATUS="$home/state/captured-status.status" \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json) \
    || fail "fleet snapshot failed during captured status race"
  printf '%s' "$json" | jq -e '
    .tasks[] | select(.id == "captured-status")
    | .current_state.state == "working"
      and .current_state.source == "status-log"
      and .paths.status_log.last_event.raw == "working: captured state"
      and .hints.pending_decision == false
      and .hints.open_decisions == []
  ' >/dev/null || fail "current state escaped the captured status observation: $json"
  [ "$(tail -n 1 "$home/state/captured-status.status")" = \
      "needs-decision[new]: appended after capture" ] \
    || fail "captured status race fixture did not append the live decision"
  pass "current state and decision hints share one captured status observation"
}

test_relaunched_task_does_not_inherit_reused_endpoint_state() {
  local home fakebin worktree json
  home=$(make_home endpoint-generation-race)
  worktree="$home/projects/generation-race-not-created"
  fakebin=$(make_fakebin "$home")
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] generation-race - Generation identity fixture (repo: firstmate) (kind: ship)

## Queued

## Done
EOF
  fm_write_meta "$home/state/generation-race.meta" \
    "window=fixture:fm-generation-race" "worktree=$worktree" "project=firstmate" \
    "harness=claude" "kind=ship" "mode=no-mistakes" "spawn_gen=old-generation"
  printf 'working: old generation\n' > "$home/state/generation-race.status"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = list-windows ]; then
  if mkdir "$RACE_ONCE" 2>/dev/null; then
    tmp="$RACE_META.tmp.$$"
    cat > "$tmp" <<EOF
window=fixture:fm-generation-race
worktree=$RACE_WORKTREE
project=firstmate
harness=claude
kind=ship
mode=no-mistakes
spawn_gen=new-generation
EOF
    mv "$tmp" "$RACE_META"
    printf 'needs-decision[replacement]: replacement-only decision https://github.com/acme/firstmate/pull/999\n' > "$RACE_STATUS"
    mkdir -p "$(dirname "$RACE_REPORT")"
    printf 'replacement-only report\n' > "$RACE_REPORT"
  fi
  # The old endpoint disappeared while a replacement reused the same target.
  exit 1
fi
exit 0
SH
  chmod +x "$fakebin/tmux"

  json=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_NOW_EPOCH=1783792800 NET_LOG="$home/net.log" \
    RACE_ONCE="$home/relaunch-once" RACE_META="$home/state/generation-race.meta" \
    RACE_STATUS="$home/state/generation-race.status" \
    RACE_REPORT="$home/data/generation-race/report.md" RACE_WORKTREE="$worktree" \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json) \
    || fail "fleet snapshot failed during endpoint generation race"
  printf '%s' "$json" | jq -e '
    .tasks[] | select(.id == "generation-race")
    | .spawn_gen == "old-generation"
      and .current_state.state == "unknown"
      and .endpoint.exists == null
      and .endpoint.agent_alive == "unknown"
      and .endpoint.status == "unknown"
      and .pr.url == null
      and .paths.status_log.present == false
      and .paths.report.present == false
      and .hints.pending_decision == false
      and .hints.open_decisions == []
      and .hints.scout_report_present == false
      and .hints.last_event_text == ""
  ' >/dev/null || fail "replacement live state crossed task generations: $json"
  pass "reused live state is discarded when task generation changes"
}

test_large_local_snapshot_overlaps_local_reads_without_projection_drift() {
  local home fakebin worktree serial parallel parallel_file snapshot_pid i
  local serial_started serial_elapsed parallel_started parallel_elapsed saved
  home=$(make_home large-local-snapshot)
  worktree="$home/projects/shared-worktree"
  fm_git_init_commit "$worktree"
  git -C "$worktree" checkout -qb fm/synthetic-large-local
  fakebin=$(make_fakebin "$home")
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "$*" = "axi status" ] && [ "${FAKE_NM_DELAY:-0}" = 1 ]; then
  [ -z "${FAKE_NM_SIGNAL:-}" ] || : > "$FAKE_NM_SIGNAL"
  sleep 1
fi
exit 0
SH
  chmod +x "$fakebin/no-mistakes"

  {
    printf '## In flight\n'
    i=1
    while [ "$i" -le 5 ]; do
      printf -- '- [ ] local-%s - Synthetic local worker %s (repo: firstmate) (kind: ship)\n' "$i" "$i"
      i=$((i + 1))
    done
    printf '\n## Queued\n\n## Done\n'
    i=1
    while [ "$i" -le 300 ]; do
      printf -- '- [x] history-%s - Historical completed item %s https://github.com/acme/firstmate/pull/%s (repo: firstmate) (kind: ship) (done 2026-01-01)\n' "$i" "$i" "$i"
      i=$((i + 1))
    done
  } > "$home/data/backlog.md"
  i=1
  while [ "$i" -le 5 ]; do
    fm_write_meta "$home/state/local-$i.meta" \
      "window=fixture:local-$i" "worktree=$worktree" "project=firstmate" \
      "harness=claude" "kind=ship" "mode=no-mistakes"
    printf 'working: synthetic fixture\n' > "$home/state/local-$i.status"
    i=$((i + 1))
  done

  serial=$(FAKE_NM_DELAY=0 FM_SNAPSHOT_LOCAL_READ_CONCURRENCY=1 run "$home" "$fakebin" --json)

  # Serialized reads pay every worker's delay end to end while concurrent reads
  # overlap them. Time both runs and compare, because the two pay the same
  # composition overhead: the difference isolates the overlap this change
  # delivers, where an absolute wall-clock budget would instead measure how
  # loaded the host happens to be and flake on a busy runner.
  serial_started=$(date +%s)
  FAKE_NM_DELAY=1 FM_SNAPSHOT_LOCAL_READ_CONCURRENCY=1 \
    run "$home" "$fakebin" --json >/dev/null \
    || fail "serialized local snapshot failed"
  serial_elapsed=$(( $(date +%s) - serial_started ))

  parallel_started=$(date +%s)
  parallel_file="$home/parallel-snapshot.json"
  FAKE_NM_DELAY=1 FAKE_NM_SIGNAL="$home/nm-started" \
    FM_SNAPSHOT_LOCAL_READ_CONCURRENCY=8 \
    run "$home" "$fakebin" --json > "$parallel_file" &
  snapshot_pid=$!
  i=0
  while [ ! -e "$home/nm-started" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  if [ ! -e "$home/nm-started" ]; then
    kill "$snapshot_pid" 2>/dev/null || true
    wait "$snapshot_pid" 2>/dev/null || true
    fail "concurrent local snapshot never began a current-state read"
  fi
  wait "$snapshot_pid" || fail "concurrent local snapshot failed"
  parallel=$(<"$parallel_file")
  parallel_elapsed=$(( $(date +%s) - parallel_started ))
  # Five one-second reads serialize into five seconds and overlap into about
  # one, so at least two of those four seconds must show up as real savings.
  # Serializing the reads again collapses that difference to roughly zero.
  saved=$(( serial_elapsed - parallel_elapsed ))
  [ "$saved" -ge 2 ] \
    || fail "concurrent local reads saved no measurable time (serial ${serial_elapsed}s vs concurrent ${parallel_elapsed}s)"
  [ "$parallel" = "$serial" ] \
    || fail "concurrent local observation changed the fm-bearings.v1 projection"
  printf '%s' "$parallel" | jq -e '
    .schema == "fm-bearings.v1"
      and (.in_flight | length) == 5
      and ([.in_flight[].id] | sort) == ["local-1","local-2","local-3","local-4","local-5"]
      and ([.in_flight[] | select(.id == "local-1" and .kind == "ship")] | length) == 1
  ' >/dev/null || fail "large local snapshot lost a worker row: $parallel"
  pass "large local snapshot overlaps local reads with byte-identical serial and concurrent projections"
}

test_remote_ledgers_share_one_concurrent_budget_and_fall_back_to_cache() {
  local parent fakebin json i remote_home pid collector_pid sleeper_pid duplicate_base cache_file candidate tmp approved_pr
  parent=$(make_home concurrent-remote-ledgers)
  make_remote_ledger_fleet "$parent" 5
  fakebin=$(make_remote_ledger_ssh "$parent/remote-ssh")
  mkdir -p "$parent/ledger-active"
  : > "$parent/ledger-calls.log"
  : > "$parent/ledger-pids.log"

  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100)
  [ "$(wc -l < "$parent/ledger-calls.log" | tr -d ' ')" -eq 5 ] \
    || fail "a healthy snapshot did not issue exactly one remote file read per home"
  printf '%s' "$json" | jq -e '
    (.secondmates | length) == 5
      and all(.secondmates[]; .freshness == "fresh" and .age_seconds == 100)
      and (.decisions_open | any(.id == "ledger-1/remote-parked" and .owner == "ledger-1"))
      and (.gates | all(.id != "remote-parked"))
      and (.gates | any(.id == "remote-aged" and .owner == "ledger-1" and (.reason | startswith("held 40d"))))
  ' >/dev/null || fail "healthy remote ledgers did not project their generated-epoch ages and bucketed holds: $json"

  cache_file=
  remote_home=$(cd "$TMP_ROOT/remote-ledger-home-1" && pwd -P)
  for candidate in "$parent/state/summary-cache"/*.json; do
    if jq -e --arg home "$remote_home" '.home == $home' "$candidate" >/dev/null 2>&1; then
      cache_file=$candidate
      break
    fi
  done
  [ -n "$cache_file" ] || fail "healthy remote read did not populate its summary cache"
  approved_pr="https://github.com/acme/remote/pull/1368"
  mkdir -p "$remote_home/data"
  cat > "$remote_home/data/backlog.md" <<EOF
## In flight

## Queued

## Done
- [x] remote-approved - Captain-approved delivery $approved_pr (repo: firstmate) (kind: ship) (hold-kind: captain) (merged 2026-09-03)
EOF
  write_remote_home_summary "$remote_home" 1000
  tmp="$cache_file.tmp"
  jq 'del(.hold_classifier_schema)' \
    "$cache_file" > "$tmp" && mv "$tmp" "$cache_file"
  tmp="$remote_home/state/home-summary.json.tmp"
  jq 'del(.hold_classifier_schema)' \
    "$remote_home/state/home-summary.json" > "$tmp" && mv "$tmp" "$remote_home/state/home-summary.json"
  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.id == "ledger-1" and .state == "unknown"
      and .provenance == "unknown" and (.reason | contains("no valid cached copy"))))
      and (.omitted | any(.surface == "secondmate home(s) with unreadable structured state: 1"))
  ' >/dev/null || fail "a hold-bearing pre-classifier live and cached summary was not invalidated and disclosed: $json"

  tmp="$cache_file.tmp"
  jq '.decisions_open = [] | .queued = []' "$cache_file" > "$tmp" && mv "$tmp" "$cache_file"
  tmp="$remote_home/state/home-summary.json.tmp"
  jq '.decisions_open = [] | .queued = []' \
    "$remote_home/state/home-summary.json" > "$tmp" && mv "$tmp" "$remote_home/state/home-summary.json"
  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.id == "ledger-1" and .state == "unknown"
      and .provenance == "unknown" and (.reason | contains("no valid cached copy"))))
      and (.omitted | any(.surface == "secondmate home(s) with unreadable structured state: 1"))
  ' >/dev/null || fail "an empty pre-classifier live and cached summary was not invalidated and disclosed: $json"

  write_remote_home_summary "$remote_home" 1000
  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.id == "ledger-1" and .freshness == "fresh"))
      and (.decisions_open | any(.id == "ledger-1/remote-parked" and .owner == "ledger-1"))
      and (.gates | any(.id == "remote-aged" and .owner == "ledger-1"))
  ' >/dev/null || fail "a refreshed current-schema summary did not restore bucketed remote holds: $json"

  duplicate_base="$TMP_ROOT/remote-ledger-home-1/state/home-summary.single"
  cp "$TMP_ROOT/remote-ledger-home-1/state/home-summary.json" "$duplicate_base"
  cat "$duplicate_base" "$duplicate_base" > "$TMP_ROOT/remote-ledger-home-1/state/home-summary.json"
  : > "$parent/ledger-calls.log"
  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100)
  printf '%s' "$json" | jq -e '
    ([.secondmates[] | select(.id == "ledger-1" and .freshness == "cached" and .age_seconds == 100)] | length) == 1
      and ([.secondmates[] | select(.id != "ledger-1" and .freshness == "fresh")] | length) == 4
  ' >/dev/null || fail "a multi-document live ledger bypassed the valid cache: $json"
  [ "$(wc -l < "$parent/ledger-calls.log" | tr -d ' ')" -eq 5 ] \
    || fail "rejecting a multi-document live ledger added remote reads"
  mv "$duplicate_base" "$TMP_ROOT/remote-ledger-home-1/state/home-summary.json"

  : > "$TMP_ROOT/remote-ledger-home-1/state/unbounded-ledger-read"
  : > "$parent/ledger-calls.log"
  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100)
  printf '%s' "$json" | jq -e '
    ([.secondmates[] | select(.id == "ledger-1" and .freshness == "cached")] | length) == 1
      and ([.secondmates[] | select(.id != "ledger-1" and .freshness == "fresh")] | length) == 4
  ' >/dev/null || fail "an unbounded primary ledger stream consumed the shared collector budget: $json"
  [ "$(wc -l < "$parent/ledger-calls.log" | tr -d ' ')" -eq 5 ] \
    || fail "bounding one faulty primary ledger added remote reads"
  rm -f "$TMP_ROOT/remote-ledger-home-1/state/unbounded-ledger-read"

  i=1
  while [ "$i" -le 5 ]; do
    remote_home="$TMP_ROOT/remote-ledger-home-$i"
    : > "$remote_home/state/slow-ledger-read"
    i=$((i + 1))
  done
  : > "$parent/ledger-calls.log"
  : > "$parent/ledger-pids.log"
  rm -f "$parent/ledger-active/overlap-proved" "$parent/ledger-active"/collector-*
  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 2000)
  [ -f "$parent/ledger-active/overlap-proved" ] \
    || fail "five wedged remote reads never overlapped within the shared fifteen-second budget"
  printf '%s' "$json" | jq -e '
    (.secondmates | length) == 5
      and all(.secondmates[]; .freshness == "cached" and .age_seconds == 1000
        and .provenance == "structured-home-cache")
      and ([.omitted[] | select(.surface | contains("served from cached home ledger"))] | length) == 5
  ' >/dev/null || fail "wedged homes did not use and disclose age-labeled cache rows: $json"
  sleep 0.3
  while read -r collector_pid sleeper_pid; do
    for pid in "$collector_pid" "$sleeper_pid"; do
      [ -n "$pid" ] || continue
      if kill -0 "$pid" 2>/dev/null; then
        fail "a cancelled remote ledger collector process survived the total budget (pid $pid)"
      fi
    done
  done < "$parent/ledger-pids.log"

  i=1
  while [ "$i" -le 5 ]; do
    remote_home="$TMP_ROOT/remote-ledger-home-$i"
    remote_home=$(cd "$remote_home" && pwd -P)
    rm -f "$remote_home/state/slow-ledger-read"
    write_remote_home_summary "$remote_home" 1990
    i=$((i + 1))
  done
  : > "$TMP_ROOT/remote-ledger-home-1/state/slow-ledger-read"
  : > "$parent/ledger-calls.log"
  : > "$parent/ledger-pids.log"
  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 2000)
  printf '%s' "$json" | jq -e '
    ([.secondmates[] | select(.freshness == "fresh" and .age_seconds == 10)] | length) == 4
      and ([.secondmates[] | select(.id == "ledger-1" and .freshness == "cached"
        and .age_seconds == 1000 and .provenance == "structured-home-cache")] | length) == 1
      and ([.omitted[] | select(.surface == "secondmate ledger-1 served from cached home ledger")] | length) == 1
  ' >/dev/null || fail "one slow home prevented four fresh rows or hid its cache disclosure: $json"
  [ "$(wc -l < "$parent/ledger-calls.log" | tr -d ' ')" -eq 5 ] \
    || fail "the mixed-speed snapshot made more than one remote read per ledger home"
  pass "remote ledgers collect concurrently under one budget, reuse aged cache, and cancel wedged collectors"
}

test_a_remote_home_without_any_ledger_is_explicitly_unreadable_without_remote_compute() {
  local parent fakebin remote_home json
  parent=$(make_home remote-ledger-missing)
  make_remote_ledger_fleet "$parent" 1
  remote_home="$TMP_ROOT/remote-ledger-home-1"
  rm -f "$remote_home/state/home-summary.json" "$remote_home/state/slow-ledger-read"
  fakebin=$(make_remote_ledger_ssh "$parent/remote-ssh")
  : > "$parent/ledger-calls.log"
  : > "$parent/ledger-pids.log"

  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100)
  printf '%s' "$json" | jq -e '
    (.secondmates | length) == 1
      and .secondmates[0].state == "unknown"
      and .secondmates[0].provenance == "unknown"
      and (.secondmates[0].reason | contains("home ledger is missing, unreadable, or invalid"))
      and (.omitted | any(.surface == "secondmate home(s) with unreadable structured state: 1"))
  ' >/dev/null || fail "a no-ledger remote home was not explicitly disclosed as unreadable: $json"
  [ "$(wc -l < "$parent/ledger-calls.log" | tr -d ' ')" -eq 1 ] \
    || fail "a no-ledger remote home issued more than its single ledger read"
  [ "$(awk -F '\t' 'NR == 1 { print $2 }' "$parent/ledger-calls.log")" = "fm-remote-file.sh" ] \
    || fail "a no-ledger remote home triggered remote summary computation: $(cat "$parent/ledger-calls.log")"
  pass "a missing remote ledger stays explicitly unreadable without remote summary computation"
}

test_full_captain_questions_survive_local_and_secondmate_projection() {
  local home mate fakebin title reason json expanded summary toon target
  home=$(make_home full-captain-questions)
  mate="$TMP_ROOT/full-question-mate"
  make_valid_secondmate_home questions "$mate"
  append_secondmate_registry "$home" questions "$mate"
  title='Choose the rollout scope for the next release while preserving the complete operator question and every explicitly recorded alternative'
  reason='Which route should proceed? A: retain the existing workflow until the staged verification has finished and every downstream dependency has reported its result. B: start the separate migration after the remaining review, preserving the fallback and the complete audit record. C: defer until the final café / 東京 review.'
  for target in "$home" "$mate"; do
    cat > "$target/data/backlog.md" <<EOF
## In flight

## Queued
- [ ] full-call - $title (repo: sample) (kind: captain) (hold: $reason) (hold-kind: captain)
- [ ] dated-call - $title (repo: sample) (kind: captain) (hold: $reason) (hold-kind: captain) (hold-until: 2026-08-01)
- [ ] report-call - Review the proposal (repo: sample) (kind: captain) (hold: data/proposal/report.md) (hold-kind: captain)

## Done
- [x] answered-call - Answered choice (repo: sample) (kind: captain) (done 2026-07-10)
EOF
  done
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e --arg question "$title: $reason" '
    [.decisions_open[] | select(.id == "full-call" or .id == "questions/full-call")]
    | length == 2 and all(.[]; .question == $question and (.summary | length) <= 91)
  ' >/dev/null || fail "full local/secondmate question was lost: $json"
  printf '%s' "$json" | jq -e '
    [.decisions_open[].id] == ["full-call", "report-call", "questions/full-call", "questions/report-call"]
    and ([.decisions_open[] | select(.id | endswith("report-call")) | .question]
      == ["Review the proposal: data/proposal/report.md", "Review the proposal: data/proposal/report.md"])
  ' >/dev/null || fail "question transport changed placement or report-only text: $json"
  summary=$(PATH="$fakebin:$PATH" FM_HOME="$mate" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --secondmate-home-summary)
  printf '%s' "$summary" | jq -e --arg question "$title: $reason" --arg title "$title" --arg reason "$reason" '
    (.decisions_open | any(.id == "full-call" and .question == $question
      and (.summary | length) <= 161 and (.reason | length) <= 161))
    and (.queued | any(.id == "dated-call" and .question == $question
      and .title == $title and .hold_reason == $reason))
  ' >/dev/null || fail "secondmate transport discarded the full question, expanded compact decision fields, or truncated queued text: $summary"
  expanded=$(run "$home" "$fakebin" --json --all-decisions)
  printf '%s' "$expanded" | jq -e --arg question "$title: $reason" '
    [.decisions_open[] | select(.id == "dated-call" or .id == "questions/dated-call")]
    | length == 2 and all(.[]; .question == $question)
  ' >/dev/null || fail "revealed deferred questions were lost: $expanded"
  toon=$(run "$home" "$fakebin" --all-decisions)
  printf '%s' "$toon" | grep -F "$title: $reason" >/dev/null \
    || fail "TOON decision presentation lost the full question: $toon"
  pass "full captain questions survive local and generated secondmate projections"
}

test_supplied_secondmate_questions_and_legacy_optional_fields() {
  local home remote fakebin reason json
  home=$(make_home supplied-question-parent)
  make_remote_ledger_fleet "$home" 1
  remote="$TMP_ROOT/remote-ledger-home-1"
  reason='A: keep all currently supported workflows and their existing contracts while the release verification runs to completion. B: wait for the independent migration and retain the rollback route through its full observation period. C: choose the final Unicode option café / 東京.'
  jq --arg reason "$reason" '
    .decisions_open = [
      {id:"supplied",key:"supplied",verb:"captain-hold",source:"backlog",hold_bucket:"live",
       summary:"Supplied question",reason:$reason},
      {id:"minimal",verb:"captain-hold",source:"backlog",hold_bucket:"live"},
      {id:"report",key:"report",verb:"captain-hold",source:"backlog",hold_bucket:"live",
       summary:"Review report",reason:"data/supplied/report.md"}]
    | .queued = [{id:"queued-only",title:"Deferred supplied question",hold_kind:"captain",
        hold_bucket:"dated",hold_until:"2026-10-01",hold_reason:$reason}]
    | .counts.decisions_open = 3 | .counts.queued = 1
  ' "$remote/state/home-summary.json" > "$remote/state/full-summary.json"
  mv "$remote/state/full-summary.json" "$remote/state/home-summary.json"
  fakebin=$(make_remote_ledger_ssh "$home")
  json=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_SSH_BIN="$fakebin/fake-ssh" \
    FM_TEST_LEDGER_CALL_LOG="$home/ledger-calls.log" FM_SNAPSHOT_NOW_EPOCH=1000 \
    "$BEARINGS" --json --all-decisions)
  printf '%s' "$json" | jq -e --arg reason "$reason" '
    [.decisions_open[].id] == ["ledger-1/supplied", "ledger-1/minimal", "ledger-1/report", "ledger-1/queued-only"]
    and (.decisions_open | any(.id == "ledger-1/supplied" and .question == ("Supplied question: " + $reason)))
    and (.decisions_open | any(.id == "ledger-1/minimal" and .question == "minimal: captain decision pending"))
    and (.decisions_open | any(.id == "ledger-1/report" and .question == "Review report: data/supplied/report.md"))
    and (.decisions_open | any(.id == "ledger-1/queued-only" and .question == ("Deferred supplied question: " + $reason)))
  ' >/dev/null || fail "supplied secondmate question or legacy fallback was lost: $json"
  pass "supplied secondmate questions preserve text with missing optional fields"
}

# The words come from the record the captain-hold writer made, so each call here is
# answered through that writer rather than from a hand-written body.
test_answered_calls_print_their_recorded_words() {
  local home mate fakebin json toon i target
  [ -n "$TASKS_AXI_BIN" ] || fail "tasks-axi is required for the answered-words regression"
  fm_tasks_axi_compatible || {
    echo "skip: installed tasks-axi predates ${FM_TASKS_AXI_MIN}, so the real answers this regression needs are refused"
    return 0
  }
  home=$(make_home answered-words)
  mate="$TMP_ROOT/answered-words-mate"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  make_valid_secondmate_home words "$mate"
  append_secondmate_registry "$home" words "$mate"
  fakebin=$(make_fakebin "$home")

  answer_call() {  # <home> <id> <option> <words>
    run_captain "$1" "$fakebin" hold "$2" --title "Choose $2" \
      --reason "A: Off until checks pass. B: On now." >/dev/null \
      || fail "could not hold $2"
    printf '%s\t%s\t%s\n' "$2" "$3" "$4" \
      | run_captain "$1" "$fakebin" answers --source fixture >/dev/null \
      || fail "could not answer $2"
  }

  answer_call "$home" before-opt-in A "Off until checks pass."
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e 'has("answered") | not' >/dev/null \
    || fail "a home without recorded words must keep its current output: $json"

  touch "$home/config/hold-answer-words" "$mate/config/hold-answer-words"
  answer_call "$home" main-call A "Off until checks pass."
  answer_call "$mate" mate-call B "On now, with a rollback."
  run_captain "$home" "$fakebin" hold open-call --title "Still open" \
    --reason "A: Wait. B: Go." >/dev/null || fail "could not hold open-call"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    .answered == [
      {id:"main-call",what:"Choose main-call",answer:"Off until checks pass.",owner:"(main)"},
      {id:"mate-call",what:"Choose mate-call",answer:"On now, with a rollback.",owner:"words"}]
    and [.decisions_open[].id] == ["open-call"]
    and .landed == []
    and (any(.omitted[]; .surface | startswith("answered")) | not)
  ' >/dev/null || fail "answered calls must carry their recorded words outside open calls: $json"
  toon=$(run "$home" "$fakebin")
  assert_contains "$toon" 'answered[2]{id,what,answer,owner}:' "TOON must carry the answered rows"
  assert_contains "$toon" 'main-call,Choose main-call,Off until checks pass.,(main)' \
    "TOON must print the recorded words"

  # An older answer below a newer record that has none is not the current answer.
  awk '
    /^- \[x\] main-call / { print; print "  Resolution recorded by fm-captain-hold."
      print "  Resolution mode: reconciled"; print ""; print "  Reconciliation evidence:"
      print "  The work already landed."; print ""; next }
    { print }' "$home/data/backlog.md" > "$home/backlog.new"
  mv "$home/backlog.new" "$home/data/backlog.md"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '[.answered[].id] == ["mate-call"]' >/dev/null \
    || fail "a superseded answer must not be reported: $json"

  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    target=$home
    [ $((i % 2)) = 0 ] || target=$mate
    answer_call "$target" "$(printf 'bulk-%02d' "$i")" B "Bulk words $i."
  done
  json=$(FM_BEARINGS_LANDED=4 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    [.answered[].owner] == ["(main)", "words", "(main)", "words"]
    and any(.omitted[]; (.surface | startswith("answered showing 4 of 13, ordered by task date, not release time")) and .reveal == "--all-landed")
  ' >/dev/null || fail "answered calls must be balanced, bounded and disclosed like landed work: $json"
  json=$(FM_BEARINGS_LANDED=4 run "$home" "$fakebin" --json --all-landed)
  printf '%s' "$json" | jq -e '
    (.answered | length) == 13
    and (any(.omitted[]; .surface | startswith("answered")) | not)
  ' >/dev/null || fail "--all-landed must reveal every answered call: $json"

  # The mate published its summary under a cap that the parent read cannot lift.
  PATH="$fakebin:$PATH" FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME=5 refresh_local_secondmate_ledgers "$home"
  json=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-11T18:00:00Z "$BEARINGS" --json --all-landed)
  printf '%s' "$json" | jq -e '
    (.answered | length) == 11
    and any(.omitted[]; (.surface | startswith("answered showing 11 of 13"))
                        and (.reveal | startswith("raise FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME")))
  ' >/dev/null || fail "a cap in the published summary must name the bound that lifts it: $json"

  rm "$home/config/hold-answer-words" "$mate/config/hold-answer-words"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e 'has("answered") | not' >/dev/null \
    || fail "removing the opt-in must restore the default output: $json"
  pass "answered calls print their recorded words, bounded like landed work"
}

test_released_answers_print_until_a_newer_hold() {
  local home mate fakebin json id target
  [ -n "$TASKS_AXI_BIN" ] || fail "tasks-axi is required for the released-answer regression"
  fm_tasks_axi_compatible || {
    echo "skip: installed tasks-axi predates ${FM_TASKS_AXI_MIN}, so the real answers this regression needs are refused"
    return 0
  }
  home=$(make_home released-answers)
  mate="$TMP_ROOT/released-answers-mate"
  make_valid_secondmate_home words "$mate"
  append_secondmate_registry "$home" words "$mate"
  fakebin=$(make_fakebin "$home")
  printf '## In flight\n\n## Queued\n%s\n%s\n\n## Done\n' \
    '- [ ] older-work - Older work (repo: sample) (kind: ship) (since 2026-07-01)' \
    '- [ ] newer-work - Newer work (repo: sample) (kind: ship) (since 2026-07-09)' > "$home/data/backlog.md"
  printf '## In flight\n\n## Queued\n%s\n\n## Done\n' \
    '- [ ] mate-work - Mate work (repo: sample) (kind: ship) (since 2026-07-05)' > "$mate/data/backlog.md"
  touch "$home/config/hold-answer-words" "$mate/config/hold-answer-words"

  for id in older-work newer-work mate-work; do
    target=$home
    [ "$id" != mate-work ] || target=$mate
    run_captain "$target" "$fakebin" hold "$id" --reason "A: Wait. B: Go." >/dev/null \
      || fail "could not hold $id"
    printf 'B / Go with %s.\n' "$id" > "$home/answer"
    run_captain "$target" "$fakebin" answer "$id" --release --decision-file "$home/answer" >/dev/null \
      || fail "could not release $id"
  done
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    .answered == [
      {id:"newer-work",what:"Newer work",answer:"B / Go with newer-work.",owner:"(main)"},
      {id:"mate-work",what:"Mate work",answer:"B / Go with mate-work.",owner:"words"},
      {id:"older-work",what:"Older work",answer:"B / Go with older-work.",owner:"(main)"}]
    and ([.gates[].id] | sort) == ["mate-work", "newer-work", "older-work"]
    and .decisions_open == [] and .landed == []
  ' >/dev/null || fail "released answers must be listed while their work stays queued: $json"

  run_captain "$home" "$fakebin" hold older-work --reason "Which date?" >/dev/null \
    || fail "could not hold older-work again"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    [.answered[].id] == ["newer-work", "mate-work"] and [.decisions_open[].id] == ["older-work"]
  ' >/dev/null || fail "an open hold must not inherit an earlier answer: $json"

  "$TASKS_AXI_BIN" 'done' older-work --file "$home/data/backlog.md" >/dev/null || fail "could not close older-work"
  "$TASKS_AXI_BIN" 'done' newer-work --note "local main" --file "$home/data/backlog.md" >/dev/null || fail "could not land newer-work"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    [.answered[].id] == ["newer-work", "mate-work"] and [.landed[].id] == ["newer-work"]
  ' >/dev/null || fail "a hold closed without an answer must not show the earlier one: $json"
  pass "released answers print beside their unfinished work until a newer hold"
}

test_quoted_answer_lines_are_not_reported_as_answers() {
  local home fakebin json
  [ -n "$TASKS_AXI_BIN" ] || fail "tasks-axi is required for the quoted-answer regression"
  fm_tasks_axi_compatible || {
    echo "skip: installed tasks-axi predates ${FM_TASKS_AXI_MIN}, so the real answers this regression needs are refused"
    return 0
  }
  home=$(make_home quoted-answers)
  fakebin=$(make_fakebin "$home")
  printf '## In flight\n\n## Queued\n%s\n%s\n\n## Done\n' \
    '- [ ] quoted-body - Choose quoted-body (repo: sample) (kind: ship) (since 2026-07-01)
  Notes from the earlier call:
  Selected answer: A / Wait.' \
    '- [ ] plain-work - Choose plain-work (repo: sample) (kind: ship) (since 2026-07-02)
  Selected answer: A / Wait.' > "$home/data/backlog.md"
  touch "$home/config/hold-answer-words"

  release_call() {  # <id> <decision>
    run_captain "$home" "$fakebin" hold "$1" --title "Choose $1" --repo sample --reason "A: Wait. B: Go." >/dev/null \
      || fail "could not hold $1"
    printf '%s\n' "$2" > "$home/answer"
    run_captain "$home" "$fakebin" answer "$1" --release --decision-file "$home/answer" >/dev/null \
      || fail "could not release $1"
  }

  release_call quoted-decision $'The old record said:\nSelected answer: A / Wait.\n\nAnswer: B / Go.'
  release_call no-field $'The old record said:\nSelected answer: A / Wait.\n\nI want to think about it.'
  release_call quoted-body $'No option fits.\nAsk me again next week.'
  release_call plain-work 'B / Go now.'
  release_call ambiguous $'Answer: A / Wait.\nSelected answer: A / Wait.\n\nThat is outdated.\nAnswer: B / Go.'

  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.answered[] | {(.id):.answer}] | add) == {"quoted-decision":"B / Go.","plain-work":"B / Go now."}
  ' >/dev/null || fail "only the recorded field may be reported as the answer: $json"
  pass "quoted answer lines are not reported as answers"
}

# A summary from before the answered field has none, so absence is valid. Any other
# wrong shape must cost only the home that published it.
test_malformed_answers_make_only_their_home_unknown() {
  local parent fakebin bad base json expected answered
  parent=$(make_home malformed-answers)
  make_remote_ledger_fleet "$parent" 2
  fakebin=$(make_remote_ledger_ssh "$parent/remote-ssh")
  bad="$TMP_ROOT/remote-ledger-home-1/state/home-summary.json"
  base="$TMP_ROOT/remote-ledger-home-1/state/older-summary.json"
  cp "$bad" "$base"
  jq '.answered = [{id:"healthy-call",title:"Choose healthy-call",selected_answer:"On now.",completion:{date:"2026-08-30"},since:null},
      {id:"released-call",title:"Choose released-call",selected_answer:"Merge now.",completion:{verb:null,date:null},since:"2026-08-29"},
      {id:"null-completion",title:"Choose null-completion",selected_answer:"Wait.",completion:null,since:"2026-08-28"},
      {id:"no-completion",title:"Choose no-completion",selected_answer:"Skip.",since:"2026-08-27"}]' \
    "$TMP_ROOT/remote-ledger-home-2/state/home-summary.json" > "$parent/healthy.json"
  mv "$parent/healthy.json" "$TMP_ROOT/remote-ledger-home-2/state/home-summary.json"

  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100) \
    || fail "an older summary without answered stopped Bearings"
  printf '%s' "$json" | jq -e '
    all(.secondmates[]; .freshness == "fresh")
      and any(.decisions_open[]; .owner == "ledger-1")
      and .answered == [{id:"healthy-call",what:"Choose healthy-call",answer:"On now.",owner:"ledger-2"},
        {id:"released-call",what:"Choose released-call",answer:"Merge now.",owner:"ledger-2"},
        {id:"null-completion",what:"Choose null-completion",answer:"Wait.",owner:"ledger-2"},
        {id:"no-completion",what:"Choose no-completion",answer:"Skip.",owner:"ledger-2"}]
  ' >/dev/null || fail "an older summary without answered must stay readable: $json"
  expected=$(printf '%s' "$json" | jq -c '[.answered, (.secondmates[], .decisions_open[], .gates[] | select(.id == "ledger-2" or .owner == "ledger-2"))]')

  for answered in '["bad-row"]' '[null]' '[{"selected_answer":"Go."}]' '[{"id":"a"}]' \
    '[{"id":7,"selected_answer":"Go."}]' '[{"id":"a","selected_answer":7}]' \
    '[{"id":"a","selected_answer":"Go."},"bad-row"]' \
    '[{"id":"a","selected_answer":"Go.","completion":"2026-08-30"}]' '[{"id":"a","selected_answer":"Go.","completion":7}]' \
    '[{"id":"a","selected_answer":"Go.","completion":false}]' '[{"id":"a","selected_answer":"Go.","completion":["2026-08-30"]}]' \
    '{"id":"a","selected_answer":"Go."}' '{"a":{"id":"a","selected_answer":"Go."}}' '"bad"' 'null' 'false'; do
    jq --argjson answered "$answered" '.answered = $answered' "$base" > "$bad"
    # Without this the valid copy from the previous read would hide the rejection.
    rm -rf "$parent/state/summary-cache"
    json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100) \
      || fail "answered $answered in one home stopped Bearings for every home"
    printf '%s' "$json" | jq -e --argjson expected "$expected" '
      any(.secondmates[]; .id == "ledger-1" and .state == "unknown" and (.reason | contains("invalid")))
        and (any(.decisions_open[]; .owner == "ledger-1") | not)
        and [.answered, (.secondmates[], .decisions_open[], .gates[] | select(.id == "ledger-2" or .owner == "ledger-2"))] == $expected
    ' >/dev/null || fail "answered $answered must make only its own home unknown: $json"
  done
  pass "malformed answers make only their own home unknown"
}

fm_test_run \
  test_malformed_answers_make_only_their_home_unknown \
  test_quoted_answer_lines_are_not_reported_as_answers \
  test_released_answers_print_until_a_newer_hold \
  test_answered_calls_print_their_recorded_words \
  test_full_captain_questions_survive_local_and_secondmate_projection \
  test_supplied_secondmate_questions_and_legacy_optional_fields \
  test_task_teardown_during_metadata_capture_does_not_abort_snapshot \
  test_current_state_uses_captured_status_observation \
  test_relaunched_task_does_not_inherit_reused_endpoint_state \
  test_large_local_snapshot_overlaps_local_reads_without_projection_drift \
  test_remote_ledgers_share_one_concurrent_budget_and_fall_back_to_cache \
  test_a_remote_home_without_any_ledger_is_explicitly_unreadable_without_remote_compute \
  test_domain_alpha_stale_parent_event_does_not_become_current_work \
  test_gnu_stat_uses_file_formats_without_bsd_fallback_pollution \
  test_parent_activity_evidence_is_bounded_and_disclosed \
  test_active_child_overrides_old_parent_event \
  test_structured_child_decision_reaches_captains_call \
  test_bad_secondmate_homes_never_revive_parent_work \
  test_oversized_secondmate_summary_stays_strict_unknown \
  test_secondmate_and_child_bounds_are_disclosed \
  test_parent_decision_is_untrusted_contradiction_only \
  test_parent_evidence_reconciles_by_verb_and_key \
  test_nonprogressing_child_states_are_explicit \
  test_registry_unavailability_and_bounds_are_explicit \
  test_current_landed_baseline_is_repeatable_and_prior_report_independent \
  test_default_is_bounded_and_local_only \
  test_toon_json_parity \
  test_landed_includes_secondmate_home_merges \
  test_landed_accepts_only_kind_owned_delivery_artifacts \
  test_kind_fallback_matches_tasks_axi_word_boundaries \
  test_landed_preserves_kindless_v1_summary_reports \
  test_landed_default_balances_dominant_and_sparse_homes \
  test_landed_default_refills_capacity_after_sparse_homes_exhaust \
  test_landed_default_uses_deterministic_home_order_when_homes_exceed_cap \
  test_landed_default_preserves_internal_order_for_ties \
  test_landed_default_handles_no_landed_items \
  test_all_landed_keeps_complete_global_order \
  test_landed_bounded_and_disclosed \
  test_live_blocker_is_not_charted_queue_work \
  test_captains_call_anti_leak \
  test_main_orphan_in_flight_is_disclosed_not_invented \
  test_main_unstructured_current_is_disclosed_with_structured_sibling \
  test_main_orphan_counterfactual_meta_clears_inventory_warning \
  test_working_captain_holds_keep_their_bucket_surfaces \
  test_active_children_project_independent_of_home_captain_hold \
  test_nameless_legacy_summary_uses_its_durable_identifier \
  test_newest_filed_gates_are_selected_before_snapshot_bounds \
  test_underway_and_gate_rows_carry_the_durable_name_and_filed_date \
  test_gate_text_carries_the_full_gate_title_and_reason \
  test_mixed_secondmate_roles_partial_state_and_captain_readiness \
  test_main_captain_readiness_matches_secondmate_projection \
  test_completed_scout_report_not_pending \
  test_open_decision_surfaces_end_to_end \
  test_report_pointers_surface \
  test_queued_item_prose_never_hides_it \
  test_include_prs_is_the_only_fetch_path \
  test_include_prs_maps_custom_branch_prefix_to_task \
  test_partial_github_failure_degrades \
  test_perl_fallback_bounds_github_call \
  test_section_caps_and_expansion_flags \
  test_collapsed_captain_call_deferral_and_landed \
  test_undated_hold_phrasing_and_aging_projection \
  test_blocked_deferred_hold_has_concrete_disclosure \
  test_revealed_deferred_holds_show_their_deferral_reason \
  test_pr_repository_cap_and_expansion \
  test_per_repository_pr_cap_is_disclosed \
  test_projection_and_toon_fail_closed
