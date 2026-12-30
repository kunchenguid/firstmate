#!/usr/bin/env bash
# Per-secondmate inheritance exclusions on the local and remote routes.
#
# config/secondmate-accounts/<id>/inherit-exclude in the primary home keeps the
# named inherited items away from that one secondmate. Local propagation, the
# mid-session config push, and the remote sender plus receiver must all honor
# it the same way: an excluded item is never sent, an existing copy is moved
# aside once and the home owns the path afterwards, absence keeps today's
# behavior, and a malformed file refuses without changing anything.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-config-inherit-lib.sh
. "$ROOT/bin/fm-config-inherit-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$ROOT/bin/fm-wake-lib.sh"
# shellcheck source=bin/fm-secondmate-nudge-lib.sh
. "$ROOT/bin/fm-secondmate-nudge-lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-secondmate-inherit-exclude)
fm_git_identity fmtest fmtest@example.invalid

# Two items keep every case small while still covering "kept" and "excluded".
export FM_INHERITABLE_CONFIG="crew-harness crew-dispatch.json"

shared_header() {
  cat <<'EOF'
# Shared captain preferences

This file is main-authoritative in the main firstmate home.
In secondmate homes it is read-only in secondmate homes and must not be edited there.
Route new captain-preference discoveries to the main firstmate through marked status or a document pointer.
EOF
}

new_pair() { # <name> -> "<primary>|<secondmate>"
  local base="$TMP_ROOT/$1"
  mkdir -p "$base/primary/config" "$base/primary/data" "$base/work/config" "$base/work/data"
  printf 'codex\n' > "$base/primary/config/crew-harness"
  printf '{"rules":[{"match":"lab projects"}]}\n' > "$base/primary/config/crew-dispatch.json"
  shared_header > "$base/primary/data/captain-shared.md"
  printf '%s|%s\n' "$base/primary" "$base/work"
}

exclude_for() { # <primary> <id> <line>...
  local primary=$1 id=$2
  shift 2
  mkdir -p "$primary/config/secondmate-accounts/$id"
  printf '%s\n' "$@" > "$primary/config/secondmate-accounts/$id/inherit-exclude"
}

report_status() { # <report> <item>
  awk -F '\t' -v item="$2" '$1 == item { print $2; exit }' "$1"
}

aside_copies() { # <dir> <name>
  find "$1" -maxdepth 1 -name ".$2.excluded.*" | wc -l | tr -d ' '
}

test_absent_file_keeps_full_inheritance() {
  local rec primary work report
  rec=$(new_pair absent)
  primary=${rec%%|*}
  work=${rec#*|}
  report="$TMP_ROOT/absent.report"
  FM_CONFIG_INHERIT_REPORT="$report" propagate_secondmate_inheritance "$primary" "$work" "" "" work \
    || fail "propagation without an exclusion file failed"
  cmp -s "$primary/config/crew-dispatch.json" "$work/config/crew-dispatch.json" || fail "crew-dispatch.json was not inherited"
  cmp -s "$primary/config/crew-harness" "$work/config/crew-harness" || fail "crew-harness was not inherited"
  cmp -s "$primary/data/captain-shared.md" "$work/data/captain-shared.md" || fail "captain-shared.md was not inherited"
  assert_no_grep $'\texcluded\t' "$report" "an absent exclusion file reported an exclusion"
  assert_absent "$work/config/.fm-inherit-crew-dispatch.json.excluded" "an absent exclusion file wrote a marker"
  pass "absent exclusion file keeps today's inheritance"
}

test_local_exclusion_honored_and_existing_copy_converges() {
  local rec primary work report changed
  rec=$(new_pair local)
  primary=${rec%%|*}
  work=${rec#*|}
  propagate_secondmate_inheritance "$primary" "$work" "" "" work || fail "initial propagation failed"
  assert_present "$work/config/crew-dispatch.json" "fixture did not inherit crew-dispatch.json first"
  exclude_for "$primary" work "# keep the primary's routing out of this context" "" \
    config/crew-dispatch.json data/captain-shared.md
  printf 'claude\n' > "$primary/config/crew-harness"
  printf '{"rules":[]}\n' > "$primary/config/crew-dispatch.json"

  report="$TMP_ROOT/local.report"
  FM_CONFIG_INHERIT_REPORT="$report" propagate_secondmate_inheritance "$primary" "$work" "" "" work \
    || fail "propagation with an exclusion failed"
  assert_equals "$(report_status "$report" crew-dispatch.json)" excluded "crew-dispatch.json status"
  assert_equals "$(report_status "$report" data/captain-shared.md)" excluded "captain-shared.md status"
  assert_equals "$(report_status "$report" crew-harness)" pushed "crew-harness status"
  cmp -s "$primary/config/crew-harness" "$work/config/crew-harness" || fail "a kept item stopped converging"
  assert_absent "$work/config/crew-dispatch.json" "the existing excluded copy lingered"
  assert_absent "$work/data/captain-shared.md" "the existing excluded shared file lingered"
  assert_absent "$work/data/.captain-shared.md.inherited" "the shared-file receipt outlived its exclusion"
  assert_equals "$(aside_copies "$work/config" crew-dispatch.json)" 1 "crew-dispatch.json recovery copies"
  assert_equals "$(aside_copies "$work/data" captain-shared.md)" 1 "captain-shared.md recovery copies"
  assert_present "$work/config/.fm-inherit-crew-dispatch.json.excluded" "no exclusion marker was written"
  changed=$(fm_config_reread_changed_items "$report")
  assert_equals "$changed" crew-harness "reread instruction items"
  pass "local exclusion is honored, kept out of rereads, and an existing copy is moved aside"

  printf '{"rules":[{"match":"work projects"}]}\n' > "$work/config/crew-dispatch.json"
  report="$TMP_ROOT/local-owned.report"
  FM_CONFIG_INHERIT_REPORT="$report" propagate_secondmate_inheritance "$primary" "$work" "" "" work \
    || fail "repeat propagation with an exclusion failed"
  assert_grep 'work projects' "$work/config/crew-dispatch.json" "the secondmate's own value was replaced"
  assert_equals "$(aside_copies "$work/config" crew-dispatch.json)" 1 "the secondmate's own value was moved aside"
  assert_equals "$(report_status "$report" crew-dispatch.json)" excluded "repeat crew-dispatch.json status"
  pass "after the first convergence the secondmate home owns an excluded path"

  rm -f "$primary/config/secondmate-accounts/work/inherit-exclude"
  report="$TMP_ROOT/local-reinclude.report"
  FM_CONFIG_INHERIT_REPORT="$report" propagate_secondmate_inheritance "$primary" "$work" "" "" work \
    || fail "propagation after removing the exclusion failed"
  cmp -s "$primary/config/crew-dispatch.json" "$work/config/crew-dispatch.json" || fail "re-inclusion did not converge"
  cmp -s "$primary/data/captain-shared.md" "$work/data/captain-shared.md" || fail "shared file re-inclusion did not converge"
  assert_absent "$work/config/.fm-inherit-crew-dispatch.json.excluded" "re-inclusion kept the marker"
  assert_equals "$(aside_copies "$work/config" crew-dispatch.json)" 2 "re-inclusion did not keep the secondmate's own copy"
  assert_equals "$(report_status "$report" crew-dispatch.json)" pushed "re-included crew-dispatch.json status"
  pass "removing the exclusion resumes inheritance and keeps the secondmate's own copy"
}

test_local_reinclusion_replaces_home_owned_shared_symlink() {
  local rec primary work report
  rec=$(new_pair symlink-reinclude)
  primary=${rec%%|*}
  work=${rec#*|}
  exclude_for "$primary" work data/captain-shared.md
  propagate_secondmate_inheritance "$primary" "$work" "" "" work || fail "propagation with a shared-file exclusion failed"
  printf '# the home keeps its own preferences\n' > "$work/data/own-preferences.md"
  ln -s own-preferences.md "$work/data/captain-shared.md"
  propagate_secondmate_inheritance "$primary" "$work" "" "" work || fail "an excluded home's own symlink was refused"

  rm -f "$primary/config/secondmate-accounts/work/inherit-exclude"
  report="$TMP_ROOT/symlink-reinclude.report"
  FM_CONFIG_INHERIT_REPORT="$report" propagate_secondmate_inheritance "$primary" "$work" "" "" work \
    || fail "ending the exclusion left the home's own symlink blocking inheritance"
  [ ! -L "$work/data/captain-shared.md" ] || fail "ending the exclusion kept the home's own symlink"
  cmp -s "$primary/data/captain-shared.md" "$work/data/captain-shared.md" || fail "the shared file did not converge after re-inclusion"
  assert_absent "$work/data/.fm-inherit-captain-shared.md.excluded" "re-inclusion kept the marker"
  assert_equals "$(report_status "$report" data/captain-shared.md)" pushed "re-included captain-shared.md status"
  assert_grep 'own preferences' "$work/data/own-preferences.md" "ending the exclusion touched the symlink's target"
  pass "ending a shared-file exclusion replaces the home's own symlink and resumes inheritance"
}

test_local_reinclusion_replaces_invalid_home_owned_budget() {
  local rec primary work report kind copies
  local FM_INHERITABLE_CONFIG="crew-harness startup-memory-budget"
  for kind in symlink malformed; do
    rec=$(new_pair "budget-$kind")
    primary=${rec%%|*}
    work=${rec#*|}
    printf '4096\n' > "$primary/config/startup-memory-budget"
    exclude_for "$primary" work config/startup-memory-budget
    propagate_secondmate_inheritance "$primary" "$work" "" "" work || fail "$kind budget exclusion failed"
    case $kind in
    symlink)
      printf '2048\n' > "$work/own-budget"
      ln -s ../own-budget "$work/config/startup-memory-budget"
      copies=0
      ;;
    malformed)
      printf '2048' > "$work/config/startup-memory-budget"
      copies=1
      ;;
    esac
    rm -f "$primary/config/secondmate-accounts/work/inherit-exclude"
    report="$TMP_ROOT/budget-$kind.report"
    FM_CONFIG_INHERIT_REPORT="$report" propagate_secondmate_inheritance "$primary" "$work" "" "" work \
      || fail "ending the exclusion left the home's $kind budget blocking inheritance"
    [ ! -L "$work/config/startup-memory-budget" ] || fail "ending the exclusion kept the home's budget symlink"
    cmp -s "$primary/config/startup-memory-budget" "$work/config/startup-memory-budget" \
      || fail "the budget did not converge over a $kind home value"
    assert_absent "$work/config/.fm-inherit-startup-memory-budget.excluded" "$kind budget re-inclusion kept the marker"
    assert_equals "$(aside_copies "$work/config" startup-memory-budget)" "$copies" "$kind budget recovery copies"
    assert_equals "$(report_status "$report" startup-memory-budget)" pushed "$kind budget status"
  done
  pass "ending a budget exclusion replaces a home-owned symlink or malformed value"
}

test_local_reinclusion_reports_removed_symlinks() {
  local rec primary work report
  rec=$(new_pair symlink-absent)
  primary=${rec%%|*}
  work=${rec#*|}
  exclude_for "$primary" work config/crew-dispatch.json data/captain-shared.md
  propagate_secondmate_inheritance "$primary" "$work" "" "" work || fail "propagation with exclusions failed"
  printf 'own\n' > "$work/own"
  ln -s ../own "$work/config/crew-dispatch.json"
  ln -s ../own "$work/data/captain-shared.md"
  rm -f "$primary/config/secondmate-accounts/work/inherit-exclude" \
    "$primary/config/crew-dispatch.json" "$primary/data/captain-shared.md"
  report="$TMP_ROOT/symlink-absent.report"
  FM_CONFIG_INHERIT_REPORT="$report" propagate_secondmate_inheritance "$primary" "$work" "" "" work \
    || fail "ending exclusions of items the primary lacks failed"
  [ ! -L "$work/config/crew-dispatch.json" ] || fail "the home's config symlink outlived its exclusion"
  [ ! -L "$work/data/captain-shared.md" ] || fail "the home's shared-file symlink outlived its exclusion"
  assert_equals "$(report_status "$report" crew-dispatch.json)" pushed "removed config symlink status"
  assert_equals "$(report_status "$report" data/captain-shared.md)" pushed "removed shared-file symlink status"
  assert_contains "$(fm_config_reread_changed_items "$report")" crew-dispatch.json "removed config symlink reread"
  assert_grep own "$work/own" "ending the exclusion touched the symlink's target"
  pass "ending an exclusion reports a removed home-owned symlink as a change"
}

test_local_reinclusion_waits_for_a_usable_source() {
  local rec primary work report kind
  for kind in directory dangling; do
    rec=$(new_pair "bad-source-$kind")
    primary=${rec%%|*}
    work=${rec#*|}
    exclude_for "$primary" work config/crew-dispatch.json data/captain-shared.md
    propagate_secondmate_inheritance "$primary" "$work" "" "" work || fail "propagation with exclusions failed"
    printf 'own rules\n' > "$work/config/crew-dispatch.json"
    printf 'own preferences\n' > "$work/own-preferences"
    ln -s ../own-preferences "$work/data/captain-shared.md"
    rm -f "$primary/config/secondmate-accounts/work/inherit-exclude" \
      "$primary/config/crew-dispatch.json" "$primary/data/captain-shared.md"
    case $kind in
    directory) mkdir "$primary/config/crew-dispatch.json" "$primary/data/captain-shared.md" ;;
    dangling)
      ln -s missing "$primary/config/crew-dispatch.json"
      ln -s missing "$primary/data/captain-shared.md"
      ;;
    esac
    report="$TMP_ROOT/bad-source-$kind.report"
    if FM_CONFIG_INHERIT_REPORT="$report" propagate_secondmate_inheritance "$primary" "$work" "" "" work 2>/dev/null; then
      fail "a $kind primary source was accepted"
    fi
    assert_equals "$(report_status "$report" crew-dispatch.json)" error "$kind config source status"
    assert_equals "$(report_status "$report" data/captain-shared.md)" error "$kind shared source status"
    assert_grep 'own rules' "$work/config/crew-dispatch.json" "a $kind source cost the home its own rules"
    [ -L "$work/data/captain-shared.md" ] || fail "a $kind source cost the home its own shared-file symlink"
    assert_present "$work/config/.fm-inherit-crew-dispatch.json.excluded" "a $kind source removed the config marker"
    assert_present "$work/data/.fm-inherit-captain-shared.md.excluded" "a $kind source removed the shared-file marker"
  done
  pass "an unusable primary source leaves the home's own copy and marker in place"
}

test_local_refused_shared_reinclusion_keeps_marker() {
  local rec primary work report source
  for source in present absent; do
    rec=$(new_pair "hardlink-$source")
    primary=${rec%%|*}
    work=${rec#*|}
    exclude_for "$primary" work data/captain-shared.md
    propagate_secondmate_inheritance "$primary" "$work" "" "" work || fail "propagation with a shared-file exclusion failed"
    printf 'own preferences\n' > "$work/own-preferences"
    ln "$work/own-preferences" "$work/data/captain-shared.md"
    rm -f "$primary/config/secondmate-accounts/work/inherit-exclude"
    [ "$source" = present ] || rm -f "$primary/data/captain-shared.md"
    report="$TMP_ROOT/hardlink-$source.report"
    if FM_CONFIG_INHERIT_REPORT="$report" propagate_secondmate_inheritance "$primary" "$work" "" "" work \
      2> "$TMP_ROOT/hardlink-$source.err"; then
      fail "a hardlinked shared file was accepted with the primary source $source"
    fi
    assert_grep "unsafe destination" "$TMP_ROOT/hardlink-$source.err" "hardlink refusal with the primary source $source"
    assert_equals "$(report_status "$report" data/captain-shared.md)" error "hardlink status with the primary source $source"
    assert_grep 'own preferences' "$work/data/captain-shared.md" "the refusal changed the home's own shared file"
    assert_present "$work/data/.fm-inherit-captain-shared.md.excluded" "the refusal removed the marker with the primary source $source"

    exclude_for "$primary" work data/captain-shared.md
    report="$TMP_ROOT/hardlink-$source-restored.report"
    FM_CONFIG_INHERIT_REPORT="$report" propagate_secondmate_inheritance "$primary" "$work" "" "" work \
      || fail "restoring the exclusion refused the home's own shared file"
    assert_equals "$(report_status "$report" data/captain-shared.md)" excluded "restored exclusion status"
  done
  pass "a refused shared-file re-inclusion keeps the home's own copy and marker"
}

test_refusal_after_a_valid_line_prints_one_reason() {
  local rec primary work report path reason
  rec=$(new_pair refuse-second-line)
  primary=${rec%%|*}
  work=${rec#*|}
  exclude_for "$primary" work config/crew-dispatch.json config/no-such-item
  path="$primary/config/secondmate-accounts/work/inherit-exclude"
  reason="$path: line 2 names config/no-such-item, which is not an inherited item"
  report="$TMP_ROOT/refuse-second-line.report"
  if FM_CONFIG_INHERIT_REPORT="$report" propagate_secondmate_inheritance "$primary" "$work" "" "" work \
    2> "$TMP_ROOT/refuse-second-line.err"; then
    fail "an unknown item after a valid line was accepted"
  fi
  assert_equals "$(cat "$TMP_ROOT/refuse-second-line.err")" "error: $reason" "refusal after a valid line"
  assert_equals "$(cat "$report")" "secondmate-accounts/work/inherit-exclude"$'\terror\t'"$reason" "refusal report after a valid line"
  pass "a refusal after a valid line prints only its own reason"
}

test_local_refusals_change_nothing() {
  local rec primary work report err case_name
  for case_name in unknown spaced unreadable; do
    rec=$(new_pair "refuse-$case_name")
    primary=${rec%%|*}
    work=${rec#*|}
    case $case_name in
    unknown) exclude_for "$primary" work config/secondmate-harness ;;
    spaced) exclude_for "$primary" work "config/crew-dispatch.json " ;;
    unreadable) mkdir -p "$primary/config/secondmate-accounts/work/inherit-exclude" ;;
    esac
    report="$TMP_ROOT/refuse-$case_name.report"
    if FM_CONFIG_INHERIT_REPORT="$report" propagate_secondmate_inheritance "$primary" "$work" "" "" work \
      2> "$TMP_ROOT/refuse-$case_name.err"; then
      fail "$case_name exclusion file was accepted"
    fi
    err=$(cat "$TMP_ROOT/refuse-$case_name.err")
    assert_contains "$err" "$primary/config/secondmate-accounts/work/inherit-exclude" "$case_name refusal path"
    assert_equals "$(report_status "$report" secondmate-accounts/work/inherit-exclude)" error "$case_name report status"
    [ -z "$(find "$work/config" "$work/data" -mindepth 1)" ] || fail "$case_name refusal changed the secondmate home"
  done
  assert_contains "$(cat "$TMP_ROOT/refuse-unknown.err")" "not an inherited item" "unknown item reason"
  assert_contains "$(cat "$TMP_ROOT/refuse-spaced.err")" "malformed" "malformed line reason"
  assert_contains "$(cat "$TMP_ROOT/refuse-unreadable.err")" "readable regular file" "unreadable file reason"
  pass "unknown, malformed, and unreadable exclusion files refuse without changing the home"
}

new_git_world() { # <name> -> "<root>|<primary>|<secondmate>"
  local w="$TMP_ROOT/$1" c1
  mkdir -p "$w/primary/state" "$w/primary/data" "$w/primary/config"
  touch "$w/primary/state/.last-watcher-beat"
  git init -q -b main "$w/root"
  printf '%s\n' .fm-secondmate-home data/ state/ config/ projects/ > "$w/root/.gitignore"
  printf 'instructions\n' > "$w/root/AGENTS.md"
  mkdir -p "$w/root/bin"
  printf 'echo spawn\n' > "$w/root/bin/fm-spawn.sh"
  git -C "$w/root" add -A
  git -C "$w/root" commit -qm initial
  c1=$(git -C "$w/root" rev-parse HEAD)
  git -C "$w/root" worktree add -q --detach "$w/work" "$c1"
  printf 'work\n' > "$w/work/.fm-secondmate-home"
  mkdir -p "$w/work/data" "$w/work/state" "$w/work/config"
  {
    printf 'window=firstmate:fm-work\n'
    printf 'kind=secondmate\n'
    printf 'home=%s\n' "$w/work"
  } > "$w/primary/state/work.meta"
  printf '%s|%s|%s\n' "$w/root" "$w/primary" "$w/work"
}

test_config_push_honors_exclusion() {
  local rec root primary work out rc
  rec=$(new_git_world push)
  IFS='|' read -r root primary work <<EOF
$rec
EOF
  printf '{"rules":[]}\n' > "$primary/config/crew-dispatch.json"
  exclude_for "$primary" work config/crew-dispatch.json
  out=$(PATH="$BASE_PATH" FM_HOME="$primary" FM_ROOT_OVERRIDE="$root" "$ROOT/bin/fm-config-push.sh" 2>&1) \
    || fail "config push with an exclusion failed: $out"
  assert_contains "$out" "crew-dispatch.json: excluded - excluded for this secondmate" "config push exclusion report"
  assert_not_contains "$out" "config-reread: sent" "an excluded item was announced as changed"
  assert_absent "$work/config/crew-dispatch.json" "config push copied an excluded item"
  pass "fm-config-push honors the exclusion and sends no reread for it"

  printf 'config/no-such-item\n' > "$primary/config/secondmate-accounts/work/inherit-exclude"
  rc=0
  out=$(PATH="$BASE_PATH" FM_HOME="$primary" FM_ROOT_OVERRIDE="$root" "$ROOT/bin/fm-config-push.sh" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "config push accepted a malformed exclusion file"
  assert_contains "$out" "secondmate-accounts/work/inherit-exclude: error" "config push refusal report"
  assert_contains "$out" "not an inherited item" "config push refusal reason"
  pass "fm-config-push refuses a malformed exclusion file"
}

# Local launch: bin/fm-spawn.sh --secondmate against a fake tmux. An exclusion
# that cannot be applied refuses the launch before any agent starts, while an
# ordinary inheritance failure that involves no exclusion still only warns.
make_spawn_tmux() { # <dir> -> fakebin
  local fakebin
  fakebin=$(fm_fakebin "$1")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
window_file="$(dirname "$0")/.spawn-window"
case "${1:-}" in
  display-message) printf 'firstmate\n' ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file" ;;
  new-window)
    previous=
    for arg in "$@"; do [ "$previous" = -n ] && printf '%s\n' "$arg" > "$window_file"; previous=$arg; done
    ;;
  kill-window) : > "$window_file" ;;
  send-keys) printf '%s\n' "$*" >> "$FM_FAKE_LAUNCH_LOG" ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse
  printf '%s\n' "$fakebin"
}

new_spawn_world() { # <name> -> "<base>|<primary>|<secondmate home>"
  local base="$TMP_ROOT/$1" prim sm
  prim="$base/primary"
  sm="$base/lab"
  mkdir -p "$prim/config" "$prim/data/lab" "$prim/state" "$prim/projects" "$sm/bin" "$sm/data" "$sm/config"
  printf 'claude\n' > "$prim/config/crew-harness"
  printf '{"rules":[{"match":"work projects"}]}\n' > "$prim/config/crew-dispatch.json"
  touch "$prim/state/.last-watcher-beat"
  printf 'charter brief\n' > "$prim/data/lab/brief.md"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf 'lab\n' > "$sm/.fm-secondmate-home"
  printf 'charter\n' > "$sm/data/charter.md"
  git -C "$sm" init -q -b main
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
  printf '%s|%s|%s\n' "$base" "$prim" "$sm"
}

spawn_lab() { # <base> <primary> <secondmate home>
  local base=$1 prim=$2 sm=$3 fakebin
  fakebin=$(make_spawn_tmux "$base/fake")
  : > "$base/launch.log"
  mkdir -p "$base/user-home"
  env -u FM_TRACE_CONTEXT FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$prim" HOME="$base/user-home" CLAUDE_CONFIG_DIR='' \
    FM_STATE_OVERRIDE="$prim/state" FM_DATA_OVERRIDE="$prim/data" \
    FM_PROJECTS_OVERRIDE="$prim/projects" FM_CONFIG_OVERRIDE="$prim/config" \
    FM_SPAWN_NO_GUARD=1 CLAUDECODE=1 TMUX="fake,1,0" \
    FM_FAKE_LAUNCH_LOG="$base/launch.log" PATH="$fakebin:$PATH" \
    "$ROOT/bin/fm-spawn.sh" lab "$sm" --secondmate 2>&1
}

test_local_launch_refuses_unapplied_exclusion() {
  local rec base prim sm out rc
  rec=$(new_spawn_world spawn-hardlink)
  IFS='|' read -r base prim sm <<EOF
$rec
EOF
  # A previously inherited copy that is hardlinked cannot be moved aside.
  printf '{"rules":[{"match":"work projects"}]}\n' > "$sm/config/crew-dispatch.json"
  ln "$sm/config/crew-dispatch.json" "$base/dispatch-link"
  exclude_for "$prim" lab config/crew-dispatch.json
  rc=0
  out=$(spawn_lab "$base" "$prim" "$sm") || rc=$?
  [ "$rc" -ne 0 ] || fail "a launch whose exclusion could not be applied succeeded: $out"
  assert_contains "$out" "inheritance exclusion could not be applied" "unapplied exclusion refusal"
  assert_present "$sm/config/crew-dispatch.json" "fixture: the hardlinked copy should remain"
  assert_absent "$sm/config/.fm-inherit-crew-dispatch.json.excluded" "a marker was written for an unapplied exclusion"
  [ ! -s "$base/launch.log" ] || fail "an agent was launched despite the unapplied exclusion: $(cat "$base/launch.log")"
  assert_absent "$prim/state/lab.meta" "a refused launch recorded the secondmate"
  pass "a local secondmate launch refuses when an exclusion cannot be applied"

  rec=$(new_spawn_world spawn-guard)
  IFS='|' read -r base prim sm <<EOF
$rec
EOF
  # The home tracks config/ in git, so the destination guard blocks the
  # move-aside while a previously inherited copy is still in place.
  printf '%s\n' 'projects/' 'state/' 'data/' '.no-mistakes/' > "$sm/.gitignore"
  printf '{"rules":[{"match":"work projects"}]}\n' > "$sm/config/crew-dispatch.json"
  exclude_for "$prim" lab config/crew-dispatch.json
  rc=0
  out=$(spawn_lab "$base" "$prim" "$sm") || rc=$?
  [ "$rc" -ne 0 ] || fail "a launch whose exclusion a destination guard blocked succeeded: $out"
  assert_contains "$out" "inheritance exclusion could not be applied" "guard-blocked exclusion refusal"
  assert_present "$sm/config/crew-dispatch.json" "fixture: the guarded copy should remain"
  [ ! -s "$base/launch.log" ] || fail "an agent was launched despite the guard-blocked exclusion: $(cat "$base/launch.log")"
  assert_absent "$prim/state/lab.meta" "a refused launch recorded the secondmate"
  pass "a local secondmate launch refuses when a destination guard keeps an excluded copy in place"

  rec=$(new_spawn_world spawn-guard-marker)
  IFS='|' read -r base prim sm <<EOF
$rec
EOF
  # The home ignores the item itself but not its exclusion marker, so the guard
  # refuses only the marker while a previously inherited copy is still in place.
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/crew-dispatch.json' '.no-mistakes/' > "$sm/.gitignore"
  printf '{"rules":[{"match":"work projects"}]}\n' > "$sm/config/crew-dispatch.json"
  exclude_for "$prim" lab config/crew-dispatch.json
  rc=0
  out=$(spawn_lab "$base" "$prim" "$sm") || rc=$?
  [ "$rc" -ne 0 ] || fail "a launch whose exclusion marker a destination guard blocked succeeded: $out"
  assert_contains "$out" "inheritance exclusion could not be applied" "marker-only guard refusal"
  assert_present "$sm/config/crew-dispatch.json" "fixture: the copy should remain when its marker is guarded"
  assert_absent "$sm/config/.fm-inherit-crew-dispatch.json.excluded" "a guarded exclusion marker was written"
  [ ! -s "$base/launch.log" ] || fail "an agent was launched despite the guarded exclusion marker: $(cat "$base/launch.log")"
  assert_absent "$prim/state/lab.meta" "a refused launch recorded the secondmate"
  pass "a local secondmate launch refuses when a destination guard refuses only the exclusion marker"

  rec=$(new_spawn_world spawn-guard-empty)
  IFS='|' read -r base prim sm <<EOF
$rec
EOF
  # The same guard with nothing at the excluded path: the exclusion already holds.
  printf '%s\n' 'projects/' 'state/' 'data/' '.no-mistakes/' > "$sm/.gitignore"
  exclude_for "$prim" lab config/crew-dispatch.json
  rc=0
  out=$(spawn_lab "$base" "$prim" "$sm") || rc=$?
  expect_code 0 "$rc" "a guard with no excluded copy present should not refuse the launch: $out"
  assert_absent "$sm/config/crew-dispatch.json" "an excluded item reached a guarded home"
  [ -s "$base/launch.log" ] || fail "the launch with nothing to exclude started no agent"
  pass "a destination guard with no excluded copy present still lets the launch proceed"

  rec=$(new_spawn_world spawn-guard-owned)
  IFS='|' read -r base prim sm <<EOF
$rec
EOF
  # A first launch applies the exclusion while config/ is ignored and writes the marker.
  printf '{"rules":[{"match":"work projects"}]}\n' > "$sm/config/crew-dispatch.json"
  exclude_for "$prim" lab config/crew-dispatch.json
  rc=0
  out=$(spawn_lab "$base" "$prim" "$sm") || rc=$?
  expect_code 0 "$rc" "the first launch applying the exclusion should succeed: $out"
  assert_present "$sm/config/.fm-inherit-crew-dispatch.json.excluded" "the first launch wrote no exclusion marker"
  # The home then owns the path: it tracks its own copy, so the guard now blocks it.
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/*' '!config/crew-dispatch.json' '.no-mistakes/' > "$sm/.gitignore"
  printf '{"rules":[{"match":"lab own projects"}]}\n' > "$sm/config/crew-dispatch.json"
  git -C "$sm" add .gitignore config/crew-dispatch.json
  git -C "$sm" commit -qm "own dispatch rules"
  rm -rf "$prim/state/lab.meta" "$base/fake"
  rc=0
  out=$(spawn_lab "$base" "$prim" "$sm") || rc=$?
  expect_code 0 "$rc" "a guarded home's own copy at an excluded path should not refuse the launch: $out"
  assert_not_contains "$out" "inheritance exclusion could not be applied" "home-owned excluded path"
  [ "$(cat "$sm/config/crew-dispatch.json")" = '{"rules":[{"match":"lab own projects"}]}' ] \
    || fail "the home's own copy at the excluded path was changed"
  [ -s "$base/launch.log" ] || fail "the launch with a home-owned excluded path started no agent"
  pass "a guarded home keeps its own copy at an already excluded path and the launch proceeds"

  rec=$(new_spawn_world spawn-ordinary)
  IFS='|' read -r base prim sm <<EOF
$rec
EOF
  # An ordinary failure on a kept item: the primary's source is not a regular file.
  rm -f "$prim/config/crew-dispatch.json"
  mkdir "$prim/config/crew-dispatch.json"
  rc=0
  out=$(spawn_lab "$base" "$prim" "$sm") || rc=$?
  expect_code 0 "$rc" "an ordinary inheritance failure should not refuse the launch: $out"
  assert_contains "$out" "warning: secondmate lab inheritance failed" "ordinary failure warning"
  [ -s "$base/launch.log" ] || fail "the launch with an ordinary inheritance failure started no agent"
  pass "an ordinary local inheritance failure without an exclusion still only warns"
}

# Remote route: the real sender and receiver across the fake SSH boundary.
REMOTE_PARENT="$TMP_ROOT/remote-parent"
REMOTE_HOME="$TMP_ROOT/remote-work"
mkdir -p "$REMOTE_PARENT/config" "$REMOTE_PARENT/data" "$REMOTE_PARENT/state" "$REMOTE_HOME/config" "$REMOTE_HOME/data"
cat > "$REMOTE_PARENT/data/secondmates.md" <<EOF
- work - Synthetic exclusions (host: lab-host; root: $ROOT; home: $REMOTE_HOME; scope: fixtures; projects: none; added 2026-12-01)
EOF
cat > "$TMP_ROOT/fake-ssh" <<'SH'
#!/usr/bin/env bash
set -eu
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
[ "$1" = lab-host ] && [ "$2" = fm-remote-entrypoint.sh ] || exit 91
shift 2
decode() { perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$1"; }
root=$(decode "$2")
receiver=$(decode "$3")
args=()
while IFS= read -r -d '' arg; do args+=("$arg"); done < <(decode "$4")
[ "${args[0]}" = fm-remote-inherit.sh ] || exit 93
if [ "${FM_FIXTURE_OLD_RECEIVER:-0}" = 1 ] && [ "${args[1]}" = exclude ]; then
  printf 'Usage: fm-remote-inherit.sh put|absent <path> <bytes> <sha256> <generation>\n'
  exit 2
fi
if [ "${FM_FIXTURE_UNDECLARED_RECEIVER:-0}" = 1 ] && [ "${args[1]}" = exclude ]; then
  printf 'error: path is not inherited material: %s\n' "${args[2]}" >&2
  exit 1
fi
exec env FM_HOME="$receiver" FM_INHERITABLE_CONFIG="crew-harness crew-dispatch.json" \
  bash "$root/bin/${args[0]}" "${args[@]:1}"
SH
chmod +x "$TMP_ROOT/fake-ssh"

push_remote() (
  local lock generation
  lock=$(fm_remote_inherit_transaction_lock_path "$REMOTE_PARENT/state" work) || exit 1
  fm_lock_acquire_wait "$lock" || exit 1
  trap 'fm_lock_release "$lock"' EXIT
  generation=$(fm_remote_inherit_generation_next "$REMOTE_PARENT/state" work) || exit 1
  FM_HOME="$REMOTE_PARENT" FM_ROOT_OVERRIDE="$ROOT" FM_SSH_BIN="$TMP_ROOT/fake-ssh" \
    bash "$ROOT/bin/fm-remote-inherit-push.sh" work "$generation"
)

test_remote_exclusion() {
  local out record
  printf 'codex\n' > "$REMOTE_PARENT/config/crew-harness"
  printf '{"rules":[{"match":"lab projects"}]}\n' > "$REMOTE_PARENT/config/crew-dispatch.json"
  out=$(push_remote 2>&1) || fail "remote push without an exclusion file failed: $out"
  assert_contains "$out" "pushed: config/crew-dispatch.json" "absent exclusion file remote push"
  cmp -s "$REMOTE_PARENT/config/crew-dispatch.json" "$REMOTE_HOME/config/crew-dispatch.json" \
    || fail "remote push without an exclusion file did not converge"
  pass "remote route without an exclusion file is unchanged"

  exclude_for "$REMOTE_PARENT" work config/crew-dispatch.json
  printf 'claude\n' > "$REMOTE_PARENT/config/crew-harness"
  out=$(push_remote 2>&1) || fail "remote push with an exclusion failed: $out"
  assert_contains "$out" "excluded: config/crew-dispatch.json" "remote exclusion output"
  assert_contains "$out" "pushed: config/crew-harness" "remote kept item output"
  assert_not_contains "$out" "pushed: config/crew-dispatch.json" "remote push sent an excluded item"
  assert_not_contains "$out" "removed: config/crew-dispatch.json" "remote exclusion was reported as a change"
  assert_absent "$REMOTE_HOME/config/crew-dispatch.json" "remote excluded copy lingered"
  assert_equals "$(aside_copies "$REMOTE_HOME/config" crew-dispatch.json)" 1 "remote recovery copies"
  assert_present "$REMOTE_HOME/config/.fm-inherit-crew-dispatch.json.excluded" "remote marker"
  record=$(sed -n '4p' "$REMOTE_HOME/config/.fm-inherit-crew-dispatch.json.generation")
  assert_equals "$record" absent "remote exclusion generation record"
  pass "remote exclusion is honored and an existing copy is moved aside"

  printf '{"rules":[{"match":"work projects"}]}\n' > "$REMOTE_HOME/config/crew-dispatch.json"
  out=$(push_remote 2>&1) || fail "repeat remote push with an exclusion failed: $out"
  assert_grep 'work projects' "$REMOTE_HOME/config/crew-dispatch.json" "remote push replaced the home's own value"
  assert_equals "$(aside_copies "$REMOTE_HOME/config" crew-dispatch.json)" 1 "remote push moved the home's own value aside"
  pass "remote home owns an excluded path after the first convergence"

  printf '{"rules":[{"match":"dotfiles"}]}\n' > "$TMP_ROOT/home-dispatch.json"
  rm -f "$REMOTE_HOME/config/crew-dispatch.json"
  ln -s "$TMP_ROOT/home-dispatch.json" "$REMOTE_HOME/config/crew-dispatch.json"
  printf 'codex\n' > "$REMOTE_PARENT/config/crew-harness"
  out=$(push_remote 2>&1) || fail "remote push over a home-owned symlink failed: $out"
  assert_contains "$out" "excluded: config/crew-dispatch.json" "remote symlink exclusion output"
  assert_contains "$out" "pushed: config/crew-harness" "remote kept item after a home-owned symlink"
  [ -L "$REMOTE_HOME/config/crew-dispatch.json" ] || fail "remote push replaced the home's own symlink"
  assert_grep 'dotfiles' "$TMP_ROOT/home-dispatch.json" "remote push changed the symlink target"
  pass "remote home may replace an excluded path with a symlink"

  rm -f "$REMOTE_HOME/config/crew-dispatch.json"
  printf '{"rules":[{"match":"work projects"}]}\n' > "$REMOTE_HOME/config/crew-dispatch.json"

  rm -f "$REMOTE_PARENT/config/secondmate-accounts/work/inherit-exclude"
  out=$(push_remote 2>&1) || fail "remote push after removing the exclusion failed: $out"
  assert_contains "$out" "pushed: config/crew-dispatch.json" "remote re-inclusion output"
  cmp -s "$REMOTE_PARENT/config/crew-dispatch.json" "$REMOTE_HOME/config/crew-dispatch.json" \
    || fail "remote re-inclusion did not converge"
  assert_absent "$REMOTE_HOME/config/.fm-inherit-crew-dispatch.json.excluded" "remote re-inclusion kept the marker"
  assert_equals "$(aside_copies "$REMOTE_HOME/config" crew-dispatch.json)" 2 "remote re-inclusion lost the home's own copy"
  pass "remote re-inclusion resumes inheritance and keeps the home's own copy"

  exclude_for "$REMOTE_PARENT" work config/crew-dispatch.json
  push_remote >/dev/null 2>&1 || fail "remote push restoring the exclusion failed"
  ln -s "$TMP_ROOT/home-dispatch.json" "$REMOTE_HOME/config/crew-dispatch.json"
  rm -f "$REMOTE_PARENT/config/secondmate-accounts/work/inherit-exclude"
  mv "$REMOTE_PARENT/config/crew-dispatch.json" "$TMP_ROOT/parent-dispatch.json"
  out=$(push_remote 2>&1) || fail "remote push ending an exclusion of an absent item failed: $out"
  assert_contains "$out" "removed: config/crew-dispatch.json" "remote removed symlink output"
  [ ! -L "$REMOTE_HOME/config/crew-dispatch.json" ] || fail "the remote home's symlink outlived its exclusion"
  mv "$TMP_ROOT/parent-dispatch.json" "$REMOTE_PARENT/config/crew-dispatch.json"
  push_remote >/dev/null 2>&1 || fail "remote push restoring the item failed"
  pass "remote re-inclusion reports a removed home-owned symlink as a change"

  cp "$REMOTE_HOME/config/.fm-inherit-crew-harness.generation" "$TMP_ROOT/remote-record-before"
  exclude_for "$REMOTE_PARENT" work config/crew-dispatch.json config/unknown
  if out=$(push_remote 2>&1); then fail "remote push accepted a malformed exclusion file"; fi
  assert_contains "$out" "$REMOTE_PARENT/config/secondmate-accounts/work/inherit-exclude" "remote refusal path"
  assert_contains "$out" "not an inherited item" "remote refusal reason"
  cmp -s "$TMP_ROOT/remote-record-before" "$REMOTE_HOME/config/.fm-inherit-crew-harness.generation" \
    || fail "remote refusal still sent items"
  assert_present "$REMOTE_HOME/config/crew-dispatch.json" "remote refusal changed the home"
  pass "remote route refuses a malformed exclusion file before sending anything"

  exclude_for "$REMOTE_PARENT" work config/crew-dispatch.json
  if out=$(FM_FIXTURE_OLD_RECEIVER=1 push_remote 2>&1); then fail "an older receiver silently skipped an exclusion"; fi
  assert_contains "$out" "cannot apply the inheritance exclusion of config/crew-dispatch.json" "older receiver refusal"
  assert_present "$REMOTE_HOME/config/crew-dispatch.json" "older receiver refusal changed the item"
  pass "a receiver too old to apply an exclusion refuses rather than keeping the copy silently"

  if out=$(FM_FIXTURE_UNDECLARED_RECEIVER=1 push_remote 2>&1); then
    fail "an exclusion of an item the receiver does not declare was reported as success: $out"
  fi
  assert_not_contains "$out" "unchanged: config/crew-dispatch.json" "undeclared-item exclusion reported unchanged"
  assert_contains "$out" "path is not inherited material: config/crew-dispatch.json" "undeclared-item exclusion refusal"
  assert_present "$REMOTE_HOME/config/crew-dispatch.json" "undeclared-item exclusion refusal changed the item"
  assert_absent "$REMOTE_HOME/config/.fm-inherit-crew-dispatch.json.excluded" "undeclared-item exclusion wrote a marker"
  pass "an exclusion the receiver refuses as undeclared stays an error"
}

test_absent_file_keeps_full_inheritance
test_local_exclusion_honored_and_existing_copy_converges
test_local_reinclusion_replaces_home_owned_shared_symlink
test_local_reinclusion_replaces_invalid_home_owned_budget
test_local_reinclusion_reports_removed_symlinks
test_local_reinclusion_waits_for_a_usable_source
test_local_refused_shared_reinclusion_keeps_marker
test_refusal_after_a_valid_line_prints_one_reason
test_local_refusals_change_nothing
test_config_push_honors_exclusion
test_local_launch_refuses_unapplied_exclusion
test_remote_exclusion
