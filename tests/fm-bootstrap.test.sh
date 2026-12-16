#!/usr/bin/env bash
# Behavior tests for fm-bootstrap.sh reporting and session-start clone refresh bounds.
#
# Bootstrap prints one block or line per actionable problem, optional verbose
# BOOTSTRAP_INFO fact, or completed bootstrap no-action fact and is silent when
# all is well. firstmate consumes the exact 'MISSING: <tool> (install: ...)',
# 'OUTDATED: <tool> (installed: ...; requires ...; upgrade: ...)',
# 'PRESENTATION_UNAVAILABLE: lavish-axi ...', and 'BOOTSTRAP_INFO: ...' lines, so
# those contracts are pinned verbatim. An absent tool reports MISSING while a
# present-but-below-floor tool reports OUTDATED instead. The cases
# are table-driven over the inputs that vary: whether `treehouse get --help`
# advertises --lease and --root or treehouse is absent, which treehouse version
# is on PATH, which (if any) tasks-axi version is on PATH, whether tasks-axi
# update advertises --archive-body, whether its mv help advertises multi-ID
# moves, whether quota-axi is on PATH or which version it reports, whether the
# local backend config opts out of tasks-axi backlog mutations, which
# no-mistakes version is on PATH, which gh-axi version is on PATH, and which
# lavish-axi version is on PATH.
# Dedicated fleet-sync cases pin the computed bootstrap timeout, explicit
# override, blank-env defaulting, partial-output relay, and pre-launch timeout
# scan.
# Dedicated network-phase cases pin FM_BOOTSTRAP_NETWORK as a true partition of
# one run into its local and network halves, and the one-hop tasks-axi
# compatibility handoff that keeps a session start from paying for that verdict
# twice.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-bootstrap-tests)
export FM_BACKEND_CMUX_BUNDLE_BIN="$TMP_ROOT/no-bundled-cmux"

# Hermetic runtime-backend detection. These cases pin the backend per-home via
# config/backend; the dev shell's ambient runtime markers ($TMUX inside tmux,
# HERDR_ENV inside herdr, CMUX_* inside a cmux terminal, PASEO_AGENT_ID inside a
# Paseo agent) must not leak into
# fm_backend_name and flip a default-backend case onto a non-tmux backend. Unset
# them once so the suite resolves the tmux reference backend unless a case says
# otherwise - the same hermeticity discipline as pinning PATH via BASE_PATH.
unset TMUX TMUX_PANE HERDR_ENV HERDR_PANE_ID HERDR_SESSION HERDR_SOCKET_PATH \
  PASEO_AGENT_ID __CFBundleIdentifier \
  CMUX_WORKSPACE_ID CMUX_SURFACE_ID CMUX_SOCKET_PATH CMUX_TAB_ID CMUX_PANEL_ID \
  FM_BACKEND FM_BACKEND_CONFIG_DIR 2>/dev/null || true

# A case that simulates a tool as absent removes it from the fake bin directory,
# which is not enough on its own: bootstrap keeps searching the fallback
# BASE_PATH, so on a host where that tool is really installed in one of those
# directories the case would find the host binary instead of the absence it means
# to pin, and the expected MISSING line would depend on the machine. Every such
# case curates its base path with tests/lib.sh's fm_test_base_path_sans, which
# resolves every other tool as before while hiding the named one. Every other
# case keeps bare BASE_PATH.

# A fake toolchain where every required tool is present and gh is authenticated.
# treehouse's `get --help` advertises --lease and --root only when FM_FAKE_TREEHOUSE_LEASE_HELP=1,
# and --lease alone when it is lease-only.
make_fake_toolchain() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  fm_fake_exit0 "$fakebin" tmux node chrome-devtools-axi
  fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION 0.1.80
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' "${FM_FAKE_GH_AXI_VERSION:-0.1.29}"
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/gh-axi"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = auth ] && [ "${2:-}" = status ]; then
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/gh"
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' "${FM_FAKE_TREEHOUSE_VERSION:-treehouse version v3.1.8 (fake)}"
  exit 0
fi
if [ "${1:-}" = get ] && [ "${2:-}" = --help ]; then
  if [ "${FM_FAKE_TREEHOUSE_LEASE_HELP:-}" = 1 ]; then
    printf '%s\n' 'Usage: treehouse get [--lease] [--lease-holder <holder>] [--root <dir>]'
  elif [ "${FM_FAKE_TREEHOUSE_LEASE_HELP:-}" = lease-only ]; then
    printf '%s\n' 'Usage: treehouse get [--lease] [--lease-holder <holder>]'
  else
    printf '%s\n' 'Usage: treehouse get'
  fi
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/treehouse"
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' "${FM_FAKE_NO_MISTAKES_VERSION:-no-mistakes version v1.46.0 (fake) 2026-06-27T00:02:18Z}"
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/no-mistakes"
  add_tasks_axi "$fakebin" "0.2.6"
  add_quota_axi "$fakebin"
  printf '%s\n' "$fakebin"
}

add_quota_axi() {
  local fakebin=$1
  cat > "$fakebin/quota-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' "${FM_FAKE_QUOTA_AXI_VERSION:-0.1.51}"
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/quota-axi"
}

add_tasks_axi() {
  local fakebin=$1 version=$2 archive_body=${3:-yes} multi_id=${4:-yes} archive_line mv_usage
  archive_line=""
  [ "$archive_body" = yes ] && archive_line='  --archive-body'
  mv_usage='usage: tasks-axi mv <id> [<id>...] --to <path-or-dir>'
  [ "$multi_id" = yes ] || mv_usage='usage: tasks-axi mv <id> --to <path-or-dir>'
  cat > "$fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --version ]; then
  printf '%s\n' '$version'
  exit 0
fi
if [ "\${1:-}" = update ] && [ "\${2:-}" = --help ]; then
  printf '%s\n' 'usage: tasks-axi update <id> [flags]'
  printf '%s\n' '  --body-file <path>'
  [ -z '$archive_line' ] || printf '%s\n' '$archive_line'
  exit 0
fi
if [ "\${1:-}" = mv ] && [ "\${2:-}" = --help ]; then
  printf '%s\n' '$mv_usage'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/tasks-axi"
}

add_real_jq() {
  local fakebin=$1 real_jq
  real_jq=$(command -v jq 2>/dev/null) || fail "jq is required for dispatch profile validation tests"
  cat > "$fakebin/jq" <<SH
#!/usr/bin/env bash
if [ -n "\${FM_TEST_CHILD_ENV_LOG:-}" ]; then
  if [ -n "\${TYPESAFE_API_KEY+x}" ] || [ -n "\${TYPESAFE_API_KEY_PRIVATE+x}" ]; then
    printf 'secret-present\n' >> "\$FM_TEST_CHILD_ENV_LOG"
  else
    printf 'clean\n' >> "\$FM_TEST_CHILD_ENV_LOG"
  fi
fi
exec '$real_jq' "\$@"
SH
  chmod +x "$fakebin/jq"
}

make_fake_fleet_sync_root() {
  local dir=$1 fake_root
  fake_root="$dir/fake-root"
  mkdir -p "$fake_root/bin"
  cat > "$fake_root/bin/fm-fleet-sync.sh" <<'SH'
#!/usr/bin/env bash
[ -z "${FM_FAKE_FLEET_SYNC_STARTED_MARKER:-}" ] || : > "$FM_FAKE_FLEET_SYNC_STARTED_MARKER"
printf '%s\n' 'alpha: synced'
printf '%s\n' 'beta: skipped: no origin remote'
exec perl -e 'sleep 300'
SH
  chmod +x "$fake_root/bin/fm-fleet-sync.sh"
  printf '%s\n' "$fake_root"
}

add_origin_backed_projects() {
  local home=$1 count=$2 i repo
  mkdir -p "$home/projects"
  i=1
  while [ "$i" -le "$count" ]; do
    repo=$(printf '%s/projects/repo-%02d' "$home" "$i")
    git init -q "$repo"
    git -C "$repo" remote add origin "file://$home/remotes/repo-$i.git"
    i=$((i + 1))
  done
}

add_no_origin_projects() {
  local home=$1 count=$2 i repo
  mkdir -p "$home/projects"
  i=1
  while [ "$i" -le "$count" ]; do
    repo=$(printf '%s/projects/local-%02d' "$home" "$i")
    git init -q "$repo"
    i=$((i + 1))
  done
}

snapshot_clone_state() {
  local project=$1 output=$2 head
  {
    if head=$(git -C "$project" symbolic-ref -q HEAD 2>/dev/null); then
      printf 'HEAD=%s\n' "$head"
    else
      printf 'HEAD=%s\n' "$(git -C "$project" rev-parse -q --verify HEAD 2>/dev/null || true)"
    fi
    printf '%s\n' REFS
    git -C "$project" for-each-ref --format='%(refname) %(objectname)'
    printf '%s\n' WORKTREE
    git -C "$project" status --porcelain --untracked-files=all
  } > "$output"
}

run_bootstrap_timeout_case() {
  local home=$1 fake_root=$2 fakebin=$3 override started_marker git_record wait_for_marker
  override=__unset__
  started_marker=${5:-}
  git_record=${6:-}
  wait_for_marker=${7:-0}
  [ "$#" -lt 4 ] || override=$4
  (
    # shellcheck disable=SC2317,SC2329 # Exported and invoked by the bootstrap subprocess.
    sleep() {
      local inc=${1:-1}
      SECONDS=$((SECONDS + inc))
      # Advance fake time quickly, but yield on every tick so the background
      # fleet-sync process can deterministically write its partial output before
      # the simulated timeout kills it, even on a busy full-suite runner.
      command sleep 0.01
    }
    # shellcheck disable=SC2317,SC2329 # Exported and invoked by the bootstrap subprocess.
    git() {
      local tries
      if [ "${FM_FAKE_GIT_WAIT_FOR_FLEET_START:-}" = 1 ] \
        && [ "${1:-}" = -C ] && [[ "${2:-}" == "${FM_HOME:-}/projects/"* ]] \
        && [ -n "${FM_FAKE_FLEET_SYNC_STARTED_MARKER:-}" ]; then
        tries=0
        while [ "$tries" -lt 5 ] && [ ! -e "$FM_FAKE_FLEET_SYNC_STARTED_MARKER" ]; do
          command sleep 0.01
          tries=$((tries + 1))
        done
      fi
      if [ "${1:-}" = -C ] && [[ "${2:-}" == "${FM_HOME:-}/projects/"* ]] \
        && [ -n "${FM_FAKE_GIT_SYNC_STARTED_RECORD:-}" ] \
        && [ -n "${FM_FAKE_FLEET_SYNC_STARTED_MARKER:-}" ] \
        && [ -e "$FM_FAKE_FLEET_SYNC_STARTED_MARKER" ]; then
        printf '%s\n' "$*" >> "$FM_FAKE_GIT_SYNC_STARTED_RECORD"
      fi
      command git "$@"
    }
    export -f sleep
    export -f git
    if [ "$override" = __unset__ ]; then
      PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$fake_root" \
        FM_FAKE_FLEET_SYNC_STARTED_MARKER="$started_marker" \
        FM_FAKE_GIT_SYNC_STARTED_RECORD="$git_record" \
        FM_FAKE_GIT_WAIT_FOR_FLEET_START="$wait_for_marker" \
        FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null
    else
      PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$fake_root" \
        FM_FLEET_SYNC_BOOTSTRAP_TIMEOUT="$override" \
        FM_FAKE_FLEET_SYNC_STARTED_MARKER="$started_marker" \
        FM_FAKE_GIT_SYNC_STARTED_RECORD="$git_record" \
        FM_FAKE_GIT_WAIT_FOR_FLEET_START="$wait_for_marker" \
        FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null
    fi
  )
}

assert_timeout_report() {
  local out=$1 expected_timeout=$2 timing timeout elapsed
  timing=$(printf '%s\n' "$out" | sed -n 's/^FLEET_SYNC: fleet: skipped: bootstrap refresh timed out (timeout=\([0-9][0-9]*\)s elapsed=\([0-9][0-9]*\)s)$/\1 \2/p')
  [ -n "$timing" ] || fail "missing fleet-sync timeout report"
  timeout=${timing%% *}
  elapsed=${timing#* }
  [ "$timeout" -eq "$expected_timeout" ] || fail "expected timeout=${expected_timeout}s, got timeout=${timeout}s"
  [ "$elapsed" -ge "$timeout" ] || fail "expected elapsed >= timeout, got elapsed=${elapsed}s timeout=${timeout}s"
}

# seed_record_hygiene_home <case_dir>: build <case_dir>/home with every record
# inconsistency the hygiene report detects, plus a fake tasks-axi whose list
# calls are appended to <case_dir>/tasks-axi-list.log. Prints the fake bin dir.
seed_record_hygiene_home() {
  local case_dir=$1 fakebin
  mkdir -p "$case_dir/home/config" "$case_dir/home/state" "$case_dir/home/data"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  --version) echo 0.2.6 ;;
  update) echo 'usage: tasks-axi update <id> --body-file <path> --archive-body' ;;
  mv) echo 'usage: tasks-axi mv <id> [<id>...] --to <path-or-dir>' ;;
  list)
    printf '%s\n' "$*" >> "${0%/*}/../tasks-axi-list.log"
    case " $* " in *' --fields id '*) echo 'unsupported extra field: id' >&2; exit 2 ;; esac
    printf 'count: 3\ntasks[1]{id}:\n  missing-record\ntasks[2]{id}:\n  "missing,record",extra\ntasks[3]{id}:\n  nested/task\n'
    ;;
esac
SH
  chmod +x "$fakebin/tasks-axi"
  mkdir -p "$case_dir/home/state/nested"
  printf '%s\n' 'kind=ship' > "$case_dir/home/state/nested/task.meta"
  printf '%s\n' 'failed [at=1]: fixture orphan' > "$case_dir/home/state/orphan.status"
  touch -t 202001010000 "$case_dir/home/state/orphan.status"
  printf '%s\n' 'pr=https://example.test/pull/42' > "$case_dir/home/state/first.meta"
  printf '%s\n' 'pr=https://example.test/pull/99' > "$case_dir/home/state/middle.meta"
  printf '%s\n' 'pr=https://example.test/pull/42' > "$case_dir/home/state/second.meta"
  printf 'kind=ship\nbackend=tmux\n' > "$case_dir/home/state/no-window.meta"
  printf 'backend=tmux\nwindow=outside:window\npr=https://example.test/pull/42\n' > "$case_dir/outside.meta"
  ln -s "$case_dir/outside.meta" "$case_dir/home/state/linked.meta"
  printf '%s\n' "$fakebin"
}

test_record_hygiene_archives_old_orphan_status() {
  local case_dir fakebin out
  case_dir="$TMP_ROOT/record-hygiene"
  fakebin=$(seed_record_hygiene_home "$case_dir")
  : > "$case_dir/home/config/record-hygiene"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_NETWORK=skip FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" 'RECORD_HYGIENE: status log without metadata older than 24 hours: orphan' \
    "bootstrap did not report an old orphan status log"
  assert_contains "$out" 'RECORD_HYGIENE: In-flight backlog row without metadata: missing-record' \
    "bootstrap did not report an In-flight row without a task record"
  assert_contains "$out" 'RECORD_HYGIENE: In-flight backlog row without metadata: missing,record' \
    "bootstrap truncated a comma-containing in-flight ID"
  assert_contains "$out" 'RECORD_HYGIENE: In-flight backlog row without metadata: nested/task' \
    "bootstrap matched a nested metadata path as a top-level record"
  assert_contains "$out" 'RECORD_HYGIENE: metadata has no tab: no-window' \
    "bootstrap did not report metadata without a tab independently of backend state"
  assert_contains "$out" 'RECORD_HYGIENE: duplicate PR https://example.test/pull/42 in records: first, second' \
    "bootstrap did not report duplicate PR references"
  assert_not_contains "$out" 'linked' "bootstrap read symlinked metadata"
  [ -f "$case_dir/home/data/orphan/status.log" ] || fail "bootstrap did not archive the orphan status log"
  [ ! -e "$case_dir/home/state/orphan.status" ] || fail "archived orphan status log remained in state"
  [ ! -e "$case_dir/home/state/.meta-orphan.lock" ] && [ ! -L "$case_dir/home/state/.meta-orphan.lock" ] \
    || fail "successful archive left its metadata lock behind"
  assert_contains "$out" 'RECORD_HYGIENE: duplicate PR https://example.test/pull/42 in records: first, second' \
    "bootstrap lost duplicate PR detection across an intervening metadata record"
  pass "bootstrap archives an old orphan status log and reports interleaved duplicates"
}

snapshot_records() {
  (cd "$1" && find state data ! -type d | LC_ALL=C sort | while IFS= read -r f; do
    if [ -L "$f" ]; then echo "$f -> $(readlink "$f")"; else echo "$f $(cksum < "$f")"; fi
  done)
}

test_record_hygiene_absent_flag_is_inert() {
  local case_dir fakebin out_off out_on before after
  case_dir="$TMP_ROOT/record-hygiene-off"
  fakebin=$(seed_record_hygiene_home "$case_dir")
  touch -t 202001010000 "$case_dir/home/state" "$case_dir/home/data"
  before=$(snapshot_records "$case_dir/home")
  out_off=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_NETWORK=skip FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  after=$(snapshot_records "$case_dir/home")
  assert_not_contains "$out_off" 'RECORD_HYGIENE' "bootstrap reported record hygiene without config/record-hygiene"
  [ "$before" = "$after" ] || fail "bootstrap changed state or data records without config/record-hygiene"
  [ -f "$case_dir/home/state/orphan.status" ] || fail "bootstrap archived an orphan status log without config/record-hygiene"
  ! grep -q in_flight "$case_dir/tasks-axi-list.log" 2>/dev/null \
    || fail "bootstrap read the In-flight backlog for record hygiene without config/record-hygiene"

  # Opting in on the same home changes only the RECORD_HYGIENE lines.
  : > "$case_dir/home/config/record-hygiene"
  out_on=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_NETWORK=skip FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out_on" 'RECORD_HYGIENE: status log without metadata older than 24 hours: orphan' \
    "bootstrap did not report record hygiene once config/record-hygiene was created"
  [ "$out_off" = "$(printf '%s\n' "$out_on" | grep -v '^RECORD_HYGIENE: ' || true)" ] \
    || fail "bootstrap output without config/record-hygiene differs beyond the RECORD_HYGIENE lines"
  pass "bootstrap without config/record-hygiene reports nothing, moves nothing, and reads no backlog for it"
}

test_record_hygiene_watcher_absent_flag_is_inert() {
  local case_dir status
  case_dir="$TMP_ROOT/record-hygiene-watcher-off"
  mkdir -p "$case_dir/home"/{state,data,config}
  printf 'kind=ship\nbackend=tmux\n' > "$case_dir/home/state/hygiene.meta"
  status=0
  FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_LIVE=0 \
    FM_POLL=1 FM_HEARTBEAT=1 FM_HEARTBEAT_MAX=1 FM_CHECK_INTERVAL=999999 \
    FM_RECORD_HYGIENE_TIMEOUT=1 timeout 5 "$ROOT/bin/fm-watch.sh" >"$case_dir/out" 2>"$case_dir/err" || status=$?
  { [ "$status" -eq 0 ] || [ "$status" -eq 124 ]; } \
    || fail "watcher failed without config/record-hygiene (exit=$status)"
  sleep 2
  [ -e "$case_dir/home/state/.last-heartbeat" ] || fail "watcher never reached a heartbeat"
  for marker in .record-hygiene-running .record-hygiene-result .record-hygiene-result.tmp .record-hygiene-last; do
    [ ! -e "$case_dir/home/state/$marker" ] || fail "watcher heartbeat ran record hygiene without config/record-hygiene ($marker)"
  done
  ! grep -q $'\tcheck\trecord-hygiene\t' "$case_dir/home/state/.wake-queue" 2>/dev/null \
    || fail "watcher queued a record hygiene wake without config/record-hygiene"
  pass "watcher heartbeat without config/record-hygiene runs no hygiene scan"
}

test_record_hygiene_reclaims_stale_running_marker() {
  local case_dir status tries
  case_dir="$TMP_ROOT/record-hygiene-stale-marker"
  mkdir -p "$case_dir/home"/{state,data,config}
  : > "$case_dir/home/config/record-hygiene"
  printf '99999999 nonexistent-process-start-time\n' > "$case_dir/home/state/.record-hygiene-running"
  printf 'kind=ship\nbackend=tmux\n' > "$case_dir/home/state/hygiene.meta"
  status=0
  FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_LIVE=0 \
    FM_POLL=1 FM_HEARTBEAT=1 FM_HEARTBEAT_MAX=1 FM_CHECK_INTERVAL=999999 \
    FM_RECORD_HYGIENE_TIMEOUT=1 timeout 30 "$ROOT/bin/fm-watch.sh" >"$case_dir/out" 2>"$case_dir/err" || status=$?
  { [ "$status" -eq 0 ] || [ "$status" -eq 124 ]; } \
    || fail "watcher failed while reclaiming stale hygiene marker (exit=$status)"
  tries=0
  while [ ! -s "$case_dir/home/state/.record-hygiene-last" ] \
      && ! grep -q $'\tcheck\trecord-hygiene\t' "$case_dir/home/state/.wake-queue" 2>/dev/null \
      && [ "$tries" -lt 30 ]; do
    sleep 0.1
    tries=$((tries + 1))
  done
  [ -s "$case_dir/home/state/.record-hygiene-last" ] \
    || grep -q $'\tcheck\trecord-hygiene\t' "$case_dir/home/state/.wake-queue" 2>/dev/null \
    || fail "replacement hygiene worker did not complete within 3s"
  pass "watcher reclaims a stale hygiene marker and starts a worker"
}

test_record_hygiene_watcher_data_is_defined() {
  local case_dir status
  case_dir="$TMP_ROOT/record-hygiene-watcher-data"
  mkdir -p "$case_dir/home"/{state,data,config}
  : > "$case_dir/home/config/record-hygiene"
  status=0
  FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_LIVE=0 \
    FM_POLL=1 FM_HEARTBEAT=1 FM_HEARTBEAT_MAX=1 FM_CHECK_INTERVAL=999999 \
    timeout 5 "$ROOT/bin/fm-watch.sh" >"$case_dir/out" 2>"$case_dir/err" || status=$?
  { [ "$status" -eq 0 ] || [ "$status" -eq 124 ]; } \
    || fail "watcher failed during hygiene check (exit=$status)"
  assert_not_contains "$(cat "$case_dir/err")" 'DATA: unbound variable' \
    "watcher heartbeat called record hygiene without its data directory"
  pass "watcher heartbeat supplies the home data directory to record hygiene"
}

test_record_hygiene_bounds_backlog_read() {
  local case_dir fakebin out
  case_dir="$TMP_ROOT/record-hygiene-timeout"
  mkdir -p "$case_dir/home/config" "$case_dir/home/state" "$case_dir/home/data"
  : > "$case_dir/home/config/record-hygiene"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  --version) echo 0.2.6 ;;
  update) echo 'usage: tasks-axi update <id> --body-file <path> --archive-body' ;;
  mv) echo 'usage: tasks-axi mv <id> [<id>...] --to <path-or-dir>' ;;
  list) sleep 5 ;;
esac
SH
  chmod +x "$fakebin/tasks-axi"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_RECORD_HYGIENE_READ_TIMEOUT=1 FM_BOOTSTRAP_NETWORK=skip \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" 'RECORD_HYGIENE: In-flight backlog read timed out after 1s' \
    "bootstrap did not report a bounded backlog read timeout"
  pass "bootstrap bounds and reports backlog read timeout"
}

# Each row (fields are '^'-separated; the install URL contains a literal '|'):
#   <label>^<lease 1/lease-only/0>^<tasks-axi version or ->^<quota 1/0>^<backend or ->^<mode>^<expect>^<notcontains>
#   mode=empty -> output must be empty (expect/notcontains ignored)
#   mode=exact -> output must equal <expect>
#   mode=grep  -> output must contain <expect> (fixed string); <notcontains> must not appear
test_bootstrap_reporting() {
  local label lease tasks quota backend mode expect notcontains case_dir fakebin base out n archive_body multi_id quota_version
  n=0
  while IFS='^' read -r label lease tasks quota backend mode expect notcontains; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/case-$n"
    mkdir -p "$case_dir/home"
    if [ "$backend" != "-" ]; then
      mkdir -p "$case_dir/home/config"
      printf '%s\n' "$backend" > "$case_dir/home/config/backlog-backend"
    fi
    fakebin=$(make_fake_toolchain "$case_dir")
    base=$BASE_PATH
    if [ "$lease" = absent ]; then
      rm -f "$fakebin/treehouse"
      base=$(fm_test_base_path_sans "$base" treehouse)
    fi
    if [ "$tasks" = "-" ]; then
      rm -f "$fakebin/tasks-axi"
      base=$(fm_test_base_path_sans "$base" tasks-axi)
    else
      archive_body=yes
      multi_id=yes
      case "$tasks" in
        *:noarchive:nomulti)
          archive_body=no
          multi_id=no
          tasks=${tasks%:noarchive:nomulti}
          ;;
        *:nomulti:noarchive)
          archive_body=no
          multi_id=no
          tasks=${tasks%:nomulti:noarchive}
          ;;
        *:noarchive)
          archive_body=no
          tasks=${tasks%:noarchive}
          ;;
        *:nomulti)
          multi_id=no
          tasks=${tasks%:nomulti}
          ;;
      esac
      add_tasks_axi "$fakebin" "$tasks" "$archive_body" "$multi_id"
    fi
    quota_version=0.1.51
    if [ "$quota" = "0" ]; then
      rm -f "$fakebin/quota-axi"
      base=$(fm_test_base_path_sans "$base" quota-axi)
    elif [ "$quota" != "1" ]; then
      quota_version=$quota
    fi
    # FM_ROOT_OVERRIDE points the worktree-tangle check at the non-git home dir so
    # it stays inert: this suite pins tool detection, not the tangle guard, and the
    # ambient checkout (CI runs on a feature branch) must not leak a TANGLE line in.
    out=$(PATH="$fakebin:$base" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP="$lease" FM_FAKE_QUOTA_AXI_VERSION="$quota_version" "$ROOT/bin/fm-bootstrap.sh")
    case "$mode" in
      empty)
        [ -z "$out" ] || fail "$label: expected silence, got: $out" ;;
      exact)
        [ "$out" = "$expect" ] || fail "$label: expected '$expect', got: $out" ;;
      grep)
        printf '%s\n' "$out" | grep -Fx "$expect" >/dev/null || fail "$label: missing '$expect' (got: $out)"
        if [ -n "$notcontains" ]; then
          printf '%s\n' "$out" | grep -F "$notcontains" >/dev/null && fail "$label: unexpected '$notcontains' in: $out"
        fi
        ;;
    esac
  done <<'ROWS'
treehouse --lease support is accepted silently^1^0.2.6^1^manual^empty^^
absent treehouse reports a missing tool^absent^0.2.6^1^-^grep^MISSING: treehouse (install: curl -fsSL https://kunchenguid.github.io/treehouse/install.sh | sh)
treehouse without --lease reports an upgrade^0^0.2.6^1^-^grep^OUTDATED: treehouse (installed: 3.1.8; requires --lease and --root support; upgrade: treehouse update)
treehouse with --lease but without --root reports an upgrade^lease-only^0.2.6^1^-^grep^OUTDATED: treehouse (installed: 3.1.8; requires --lease and --root support; upgrade: treehouse update)
compatible tasks-axi is silent by default^1^0.2.6^1^-^empty^^
missing tasks-axi is required by default^1^-^1^-^exact^MISSING: tasks-axi (install: npm install -g tasks-axi)^
incompatible tasks-axi reports an upgrade by default^1^0.1.0^1^-^exact^OUTDATED: tasks-axi (installed: 0.1.0; requires 0.2.6; upgrade: npm install -g tasks-axi)^
tasks-axi without archive-body reports an upgrade by default^1^0.2.6:noarchive^1^-^exact^OUTDATED: tasks-axi (installed: 0.2.6; requires 0.2.6 with update --archive-body; upgrade: npm install -g tasks-axi)^
tasks-axi without multi-id mv reports an upgrade by default^1^0.2.6:nomulti^1^-^exact^OUTDATED: tasks-axi (installed: 0.2.6; requires 0.2.6 with mv multi-ID; upgrade: npm install -g tasks-axi)^
missing quota-axi is required by default^1^0.2.6^0^manual^exact^MISSING: quota-axi (install: npm install -g quota-axi)^
outdated quota-axi reports an upgrade by default^1^0.2.6^0.1.50^manual^exact^OUTDATED: quota-axi (installed: 0.1.50; requires 0.1.51; upgrade: quota-axi update)^
manual backlog backend still requires missing tasks-axi^1^-^1^manual^exact^MISSING: tasks-axi (install: npm install -g tasks-axi)^
manual backlog backend suppresses tasks-axi availability^1^0.2.6^1^manual^empty^^
ROWS
  pass "bootstrap reports treehouse lease + tasks-axi/quota-axi bootstrap contracts"
}

# A case that simulates a tool as absent must hide that tool from the fallback
# base PATH too, not only from the fake bin directory: on a host where the tool
# really sits in one of those directories the fixture would find the host binary,
# and the pinned MISSING line would silently depend on the machine. The contrast
# below is the proof the fixture is real - the bare fallback resolves the host
# install, the curated fallback does not - so the absent-tool cases in this suite
# stay machine-independent.
test_absent_tool_cases_hide_a_real_install_in_the_base_path() {
  local case_dir fakebin hostbin out
  case_dir="$TMP_ROOT/absent-host-install"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  rm -f "$fakebin/tasks-axi"
  hostbin="$case_dir/hostbin"
  mkdir -p "$hostbin"
  fm_fake_version_tool "$hostbin" tasks-axi FM_FAKE_TASKS_AXI_VERSION 0.2.6

  out=$(PATH="$fakebin:$hostbin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_not_contains "$out" 'MISSING: tasks-axi' \
    "the fixture's host install was not resolvable, so the contrast below would prove nothing"

  out=$(PATH="$fakebin:$(fm_test_base_path_sans "$hostbin:$BASE_PATH" tasks-axi)" \
    FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" 'MISSING: tasks-axi (install: npm install -g tasks-axi)' \
    "a real install in the fallback base path defeated the absent-tool simulation"
  pass "bootstrap: an absent-tool case hides the tool in the fallback base path"
}

test_no_mistakes_min_version() {
  local label version mode installed expect case_dir fakebin base out missing n
  missing='MISSING: no-mistakes (install: curl -fsSL https://raw.githubusercontent.com/kunchenguid/no-mistakes/main/docs/install.sh | sh)'
  n=0
  while IFS='^' read -r label version mode installed; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/no-mistakes-$n"
    mkdir -p "$case_dir/home"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    fakebin=$(make_fake_toolchain "$case_dir")
    base=$BASE_PATH
    if [ "$version" = absent ]; then
      rm -f "$fakebin/no-mistakes"
      base=$(fm_test_base_path_sans "$base" no-mistakes)
    fi
    out=$(PATH="$fakebin:$base" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_FAKE_NO_MISTAKES_VERSION="$version" "$ROOT/bin/fm-bootstrap.sh")
    case "$mode" in
      empty)
        [ -z "$out" ] || fail "$label: expected silence, got: $out" ;;
      missing)
        [ "$out" = "$missing" ] || fail "$label: expected '$missing', got: $out" ;;
      outdated)
        expect="OUTDATED: no-mistakes (installed: $installed; requires 1.46.0; upgrade: no-mistakes update)"
        [ "$out" = "$expect" ] || fail "$label: expected '$expect', got: $out" ;;
    esac
  done <<'ROWS'
minimum no-mistakes version is accepted^no-mistakes version v1.46.0 (fake)^empty^
newer no-mistakes minor is accepted^no-mistakes version v1.47.0 (fake)^empty^
newer no-mistakes major is accepted^no-mistakes version v2.0.0 (fake)^empty^
absent no-mistakes reports a missing tool^absent^missing^
older no-mistakes patch reports an upgrade^no-mistakes version v1.45.4 (fake)^outdated^1.45.4
unparseable no-mistakes version reports an upgrade^no-mistakes development build^outdated^unparseable
ROWS
  pass "bootstrap separates an absent no-mistakes from one below its version floor"
}

test_treehouse_min_version() {
  local label version mode installed expect case_dir fakebin base out n
  n=0
  while IFS='^' read -r label version mode installed; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/treehouse-min-$n"
    mkdir -p "$case_dir/home"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    fakebin=$(make_fake_toolchain "$case_dir")
    base=$BASE_PATH
    out=$(PATH="$fakebin:$base" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_FAKE_TREEHOUSE_VERSION="$version" "$ROOT/bin/fm-bootstrap.sh")
    case "$mode" in
      empty)
        [ -z "$out" ] || fail "$label: expected silence, got: $out" ;;
      outdated)
        expect="OUTDATED: treehouse (installed: $installed; requires 3.0.1; upgrade: treehouse update)"
        [ "$out" = "$expect" ] || fail "$label: expected '$expect', got: $out" ;;
    esac
  done <<'ROWS'
minimum treehouse version is accepted^treehouse version v3.0.1 (fake)^empty^
newer treehouse patch is accepted^treehouse version v3.1.8 (fake)^empty^
newer treehouse major is accepted^treehouse version v4.0.0 (fake)^empty^
older treehouse major reports an upgrade^treehouse version v2.3.0 (fake)^outdated^2.3.0
older treehouse just below the floor reports an upgrade^treehouse version v2.9.9 (fake)^outdated^2.9.9
treehouse 3.0.0 reports an upgrade^treehouse version v3.0.0 (fake)^outdated^3.0.0
unparseable treehouse version reports an upgrade^treehouse development build^outdated^unparseable
ROWS
  pass "bootstrap separates a treehouse below 3.0.1 from one at or above its version floor"
}

test_gh_axi_min_version() {
  local label version mode installed expect case_dir fakebin base out missing n
  missing='MISSING: gh-axi (install: npm install -g gh-axi && gh-axi setup hooks)'
  n=0
  while IFS='^' read -r label version mode installed; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/gh-axi-$n"
    mkdir -p "$case_dir/home/config" "$case_dir/home/projects/github"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    git -C "$case_dir/home/projects/github" init -q
    git -C "$case_dir/home/projects/github" remote add origin https://github.com/example/project.git
    fakebin=$(make_fake_toolchain "$case_dir")
    base=$BASE_PATH
    if [ "$version" = absent ]; then
      rm -f "$fakebin/gh-axi"
      base=$(fm_test_base_path_sans "$base" gh-axi)
    fi
    out=$(PATH="$fakebin:$base" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_FAKE_GH_AXI_VERSION="$version" "$ROOT/bin/fm-bootstrap.sh")
    case "$mode" in
      empty)
        [ -z "$out" ] || fail "$label: expected silence, got: $out" ;;
      missing)
        [ "$out" = "$missing" ] || fail "$label: expected '$missing', got: $out" ;;
      outdated)
        expect="OUTDATED: gh-axi (installed: $installed; requires 0.1.29; upgrade: gh-axi update)"
        [ "$out" = "$expect" ] || fail "$label: expected '$expect', got: $out" ;;
    esac
  done <<'ROWS'
minimum gh-axi version is accepted^0.1.29^empty^
newer gh-axi patch is accepted^0.1.30^empty^
newer gh-axi minor is accepted^0.2.0^empty^
newer gh-axi major is accepted^1.0.0^empty^
absent gh-axi reports a missing tool^absent^missing^
older gh-axi patch reports an upgrade^0.1.19^outdated^0.1.19
much older gh-axi minor reports an upgrade^0.0.9^outdated^0.0.9
unparseable gh-axi version reports an upgrade^gh-axi development build^outdated^unparseable
ROWS
  pass "bootstrap separates an absent gh-axi from one below its version floor"
}

test_lavish_axi_min_version() {
  local label version mode case_dir fakebin base out unavailable upgrade n
  unavailable='PRESENTATION_UNAVAILABLE: lavish-axi (requires >=0.1.77; install: npm install -g lavish-axi && lavish-axi setup hooks) - nonvisual work may proceed with plain-text decisions and reports; install or upgrade before using Lavish'
  upgrade='BOOTSTRAP_INFO: lavish-axi >=0.1.80 enables confirmed board replies; this older compatible version retains the legacy reply path, but upgrade to prevent handing back a board before its reply is accepted'
  n=0
  while IFS='^' read -r label version mode; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/lavish-axi-$n"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    fakebin=$(make_fake_toolchain "$case_dir")
    base=$BASE_PATH
    if [ "$version" = absent ]; then
      rm -f "$fakebin/lavish-axi"
      base=$(fm_test_base_path_sans "$base" lavish-axi)
    fi
    out=$(PATH="$fakebin:$base" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_FAKE_LAVISH_AXI_VERSION="$version" "$ROOT/bin/fm-bootstrap.sh") \
      || fail "$label: optional presentation must not fail bootstrap"
    assert_not_contains "$out" 'MISSING:' "$label: optional presentation must not block nonvisual dispatch"
    case "$mode" in
      empty)
        [ -z "$out" ] || fail "$label: expected silence, got: $out" ;;
      upgrade)
        [ "$out" = "$upgrade" ] || fail "$label: expected '$upgrade', got: $out" ;;
      unavailable)
        [ "$out" = "$unavailable" ] || fail "$label: expected '$unavailable', got: $out" ;;
    esac
  done <<'ROWS'
absent lavish-axi permits text fallback^absent^unavailable
lavish-axi reply feature floor is accepted^0.1.80^empty
older compatible lavish-axi retains boards and recommends upgrade^0.1.79^upgrade
minimum legacy board version is accepted with upgrade advice^0.1.77^upgrade
newer lavish-axi patch is accepted^0.1.81^empty
newer lavish-axi minor is accepted^0.2.0^empty
newer lavish-axi major is accepted^1.0.0^empty
the patch just below the board compatibility floor permits text fallback^0.1.76^unavailable
much older lavish-axi minor permits text fallback^0.0.9^unavailable
unparseable lavish-axi version permits text fallback^lavish-axi development build^unavailable
ROWS
  pass "bootstrap preserves legacy Lavish boards while recommending synchronous reply support"
}

test_tasks_axi_min_version() {
  local label version mode requirement case_dir fakebin base out missing n archive_body multi_id installed requires expect
  missing='MISSING: tasks-axi (install: npm install -g tasks-axi)'
  n=0
  while IFS='^' read -r label version mode requirement; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/tasks-axi-$n"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    fakebin=$(make_fake_toolchain "$case_dir")
    base=$BASE_PATH
    if [ "$version" = absent ]; then
      rm -f "$fakebin/tasks-axi"
      base=$(fm_test_base_path_sans "$base" tasks-axi)
    else
      archive_body=yes
      multi_id=yes
      case "$version" in
        *:noarchive:nomulti)
          archive_body=no
          multi_id=no
          version=${version%:noarchive:nomulti}
          ;;
        *:nomulti:noarchive)
          archive_body=no
          multi_id=no
          version=${version%:nomulti:noarchive}
          ;;
        *:noarchive)
          archive_body=no
          version=${version%:noarchive}
          ;;
        *:nomulti)
          multi_id=no
          version=${version%:nomulti}
          ;;
      esac
      add_tasks_axi "$fakebin" "$version" "$archive_body" "$multi_id"
    fi
    out=$(PATH="$fakebin:$base" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
    case "$mode" in
      empty)
        [ -z "$out" ] || fail "$label: expected silence, got: $out" ;;
      missing)
        [ "$out" = "$missing" ] || fail "$label: expected '$missing', got: $out" ;;
      outdated)
        installed=${requirement%%|*}
        requires=${requirement#*|}
        expect="OUTDATED: tasks-axi (installed: $installed; requires $requires; upgrade: npm install -g tasks-axi)"
        [ "$out" = "$expect" ] || fail "$label: expected '$expect', got: $out" ;;
    esac
  done <<'ROWS'
minimum tasks-axi version is accepted^0.2.6^empty^
newer tasks-axi patch is accepted^0.2.7^empty^
newer tasks-axi minor is accepted^0.3.0^empty^
newer tasks-axi major is accepted^1.0.0^empty^
absent tasks-axi reports a missing tool^absent^missing^
older tasks-axi with features reports an upgrade^0.1.1^outdated^0.1.1|0.2.6
the patch just below the floor reports an upgrade^0.2.5^outdated^0.2.5|0.2.6
unparseable tasks-axi version reports an upgrade^tasks-axi development build^outdated^unparseable|0.2.6
tasks-axi at floor without archive-body reports an upgrade^0.2.6:noarchive^outdated^0.2.6|0.2.6 with update --archive-body
tasks-axi at floor without multi-id reports an upgrade^0.2.6:nomulti^outdated^0.2.6|0.2.6 with mv multi-ID
tasks-axi at floor without archive-body or multi-id names both capabilities^0.2.6:noarchive:nomulti^outdated^0.2.6|0.2.6 with update --archive-body and mv multi-ID
ROWS
  pass "bootstrap separates an absent tasks-axi from one below its floor or feature probe"
}

# These rows exercise the real bootstrap check with a fake quota-axi answering
# --version: absent produces MISSING, below the floor produces OUTDATED, while at
# or above is silent.
test_quota_axi_min_version() {
  local label version mode installed expect case_dir fakebin base out missing n
  missing='MISSING: quota-axi (install: npm install -g quota-axi)'
  n=0
  while IFS='^' read -r label version mode installed; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/quota-axi-$n"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    fakebin=$(make_fake_toolchain "$case_dir")
    base=$BASE_PATH
    if [ "$version" = absent ]; then
      rm -f "$fakebin/quota-axi"
      base=$(fm_test_base_path_sans "$base" quota-axi)
    fi
    out=$(PATH="$fakebin:$base" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_FAKE_QUOTA_AXI_VERSION="$version" "$ROOT/bin/fm-bootstrap.sh")
    case "$mode" in
      empty)
        [ -z "$out" ] || fail "$label: expected silence, got: $out" ;;
      missing)
        [ "$out" = "$missing" ] || fail "$label: expected '$missing', got: $out" ;;
      outdated)
        expect="OUTDATED: quota-axi (installed: $installed; requires 0.1.51; upgrade: quota-axi update)"
        [ "$out" = "$expect" ] || fail "$label: expected '$expect', got: $out" ;;
    esac
  done <<'ROWS'
minimum quota-axi version is accepted^0.1.51^empty^
newer quota-axi patch is accepted^0.1.52^empty^
newer quota-axi minor is accepted^0.2.0^empty^
newer quota-axi major is accepted^1.0.0^empty^
absent quota-axi reports a missing tool^absent^missing^
the patch just below the floor reports an upgrade^0.1.50^outdated^0.1.50
much older quota-axi minor reports an upgrade^0.0.9^outdated^0.0.9
unparseable quota-axi version reports an upgrade^quota-axi development build^outdated^unparseable
ROWS
  pass "bootstrap separates an absent quota-axi from one below its version floor"
}

test_git_is_required_with_supported_install_instruction() {
  local case_dir fakebin bash_env out expected
  case_dir="$TMP_ROOT/git-required"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  bash_env="$case_dir/no-git.bash"
  cat > "$bash_env" <<'SH'
command() {
  if [ "${1:-}" = -v ] && [ "${2:-}" = git ]; then
    return 1
  fi
  builtin command "$@"
}
git() {
  return 127
}
SH

  out=$(PATH="$fakebin:$BASE_PATH" BASH_ENV="$bash_env" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  expected="MISSING: git (install: brew install git  # or the platform's package manager)"
  [ "$out" = "$expected" ] || fail "missing git should report the supported install instruction, got: $out"
  pass "bootstrap requires git with an install instruction"
}

test_orca_backend_gates_orca_tool_only_when_selected() {
  local case_dir fakebin out missing_orca
  missing_orca="MISSING: orca (install: brew install orca  # or the platform's package manager)"

  case_dir="$TMP_ROOT/orca-backend-selected"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' orca > "$case_dir/home/config/backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  out=$(PATH="$fakebin:$(fm_test_base_path_sans "$BASE_PATH" orca)" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "$missing_orca" ] || fail "backend=orca should require only the Orca-specific missing tool, got: $out"

  case_dir="$TMP_ROOT/orca-backend-not-selected"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_not_contains "$out" "MISSING: orca" "bootstrap should not require orca unless backend=orca is selected"
  pass "bootstrap: backend=orca gates the Orca CLI without requiring it on the default backend"
}

# Build a fake toolchain with tmux REMOVED and the named backend session CLI(s)
# plus jq added, so a backend that must NOT require tmux can be proven silent
# with tmux absent. Echoes the fakebin dir. The removed tmux is what makes these
# cases catch the old "everything but orca demands tmux" bug: with the buggy
# TOOLS list a herdr/zellij/cmux home would report MISSING: tmux here.
make_fake_toolchain_no_tmux() {  # <case-dir> <extra-cli...>
  local dir=$1 fakebin
  shift
  fakebin=$(make_fake_toolchain "$dir")
  rm -f "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" jq "$@"
  printf '%s\n' "$fakebin"
}

test_session_provider_backends_do_not_require_tmux() {
  local backend cli case_dir fakebin out
  # herdr/zellij/cmux are session providers only: they require their own CLI, jq,
  # and treehouse, never tmux. With all genuine deps present and tmux absent,
  # bootstrap must be silent.
  while IFS='^' read -r backend cli; do
    [ -n "$backend" ] || continue
    case_dir="$TMP_ROOT/$backend-no-tmux"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    printf '%s\n' "$backend" > "$case_dir/home/config/backend"
    fakebin=$(make_fake_toolchain_no_tmux "$case_dir" "$cli")
    out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      REX_BIN_DIR="$case_dir/no-rex-bin-dir" FM_BACKEND_REX_BUNDLE_BIN="$case_dir/no-rex" \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
    [ -z "$out" ] || fail "backend=$backend with tmux absent but its own deps present should be silent, got: $out"
  done <<'ROWS'
herdr^herdr
zellij^zellij
cmux^cmux
rex^rex
tern^tern
ROWS
  pass "bootstrap: session-provider backends require their own CLI + jq + treehouse, never tmux"
}

test_session_provider_backends_gate_own_cli_not_tmux() {
  local backend cli case_dir fakebin out missing
  # With the backend's OWN session CLI absent (and tmux also absent), bootstrap
  # must fail closed on the genuine dep and never substitute a false tmux demand.
  while IFS='^' read -r backend cli; do
    [ -n "$backend" ] || continue
    case_dir="$TMP_ROOT/$backend-missing-cli"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    printf '%s\n' "$backend" > "$case_dir/home/config/backend"
    # Toolchain has jq + treehouse but NOT the session CLI and NOT tmux.
    fakebin=$(make_fake_toolchain_no_tmux "$case_dir")
    out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_BACKEND_PASEO_BUNDLE_BIN="$case_dir/no-paseo" REX_BIN_DIR="$case_dir/no-rex-bin-dir" \
      FM_BACKEND_REX_BUNDLE_BIN="$case_dir/no-rex" FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
    case "$backend" in
      herdr) missing="MISSING_MANUAL: herdr (instructions: https://herdr.dev)" ;;
      paseo) missing="MISSING_MANUAL: paseo (instructions: https://paseo.sh)" ;;
      rex) missing="MISSING_MANUAL: rex (instructions: https://www.superlogical.com/rex)" ;;
      tern) missing="MISSING_MANUAL: tern (instructions: https://stencil.so/tern)" ;;
      *) missing="MISSING: $cli" ;;
    esac
    assert_contains "$out" "$missing" "backend=$backend must fail closed on its own missing session CLI"
    case "$backend" in
      herdr|paseo|rex|tern)
        assert_not_contains "$out" "MISSING: $backend (install:" \
          "backend=$backend must not advertise manual guidance as an executable install command"
        ;;
    esac
    assert_not_contains "$out" "MISSING: tmux" "backend=$backend must not demand tmux when its own CLI is missing"
  done <<'ROWS'
herdr^herdr
zellij^zellij
cmux^cmux
paseo^paseo
rex^rex
tern^tern
ROWS
  pass "bootstrap: a session-provider backend gates its own CLI, never a false tmux requirement"
}

test_herdr_install_requires_manual_action() {
  local out status
  out=$("$ROOT/bin/fm-bootstrap.sh" install herdr 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "install herdr should fail instead of evaluating its manual-install hint"
  [ "$out" = "error: herdr requires manual installation (instructions: https://herdr.dev)" ] \
    || fail "install herdr should return actionable manual-install guidance, got: $out"
  pass "bootstrap: Herdr manual-install guidance is never executed as a shell command"
}

test_forge_provider_cli_policy_and_auth_host() {
  local case_dir fakebin out project calls

  case_dir="$TMP_ROOT/forge-github-enterprise"
  project="$case_dir/home/projects/enterprise"
  mkdir -p "$project" "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  git -C "$project" init -q
  git -C "$project" remote add origin https://github.enterprise.example/team/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  calls="$case_dir/gh.calls"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_GH_CALLS:?}"
exit 1
SH
  chmod +x "$fakebin/gh"
  : > "$calls"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_GH_CALLS="$calls" FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "FORGE_UNSUPPORTED: enterprise (host: github.enterprise.example)" ] \
    || fail "an unconfigured GitHub Enterprise host must remain unsupported, got: $out"
  [ ! -s "$calls" ] || fail "an unconfigured GitHub Enterprise host must not invoke GitHub auth"
  printf '%s\n' github.enterprise.example > "$case_dir/home/config/github-hosts"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_GH_CALLS="$calls" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "NEEDS_GH_AUTH: github.enterprise.example" ] \
    || fail "GitHub Enterprise auth must preserve its host, got: $out"
  [ "$(cat "$calls")" = "auth status --hostname github.enterprise.example" ] \
    || fail "GitHub Enterprise auth must be scoped to its host, got: $(cat "$calls")"

  case_dir="$TMP_ROOT/forge-gitlab-stale-gh-axi"
  project="$case_dir/home/projects/gitlab"
  mkdir -p "$project" "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  git -C "$project" init -q
  git -C "$project" remote add origin https://gitlab.example/team/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  rm -f "$fakebin/gh" "$fakebin/gh-axi"
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --version ] && printf '%s\n' 0.0.1
SH
  chmod +x "$fakebin/gh-axi"
  cat > "$fakebin/glab" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/glab"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_GITLAB_HOSTS=gitlab.example FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "GitLab-only homes must ignore stale gh-axi, got: $out"

  case_dir="$TMP_ROOT/forge-local-stale-gh-axi"
  mkdir -p "$case_dir/home/config" "$case_dir/home/projects"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --version ] && printf '%s\n' 0.0.1
SH
  chmod +x "$fakebin/gh-axi"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "local/no-project homes must ignore stale gh-axi, got: $out"

  case_dir="$TMP_ROOT/forge-ssh-github-config"
  project="$case_dir/home/projects/github-ssh"
mkdir -p "$project" "$case_dir/home/config" "$case_dir/home/.ssh"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
printf '%s\n' 'Host github.com' '  HostName github.com' > "$case_dir/home/.ssh/config"
  git -C "$project" init -q
  git -C "$project" remote add origin git@github.com:example/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  calls="$case_dir/gh.calls"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_GH_CALLS:?}"
[ "${1:-}" = auth ] && [ "${2:-}" = status ] && [ "${4:-}" = github.com ] && exit 0
exit 1
SH
  chmod +x "$fakebin/gh"
out=$(PATH="$fakebin:$BASE_PATH" HOME="$case_dir/home" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_GH_CALLS="$calls" FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$(cat "$calls")" = "auth status --hostname github.com" ] \
    || fail "GitHub SSH origin must authenticate against canonical host, got: $(cat "$calls")"
  [ -z "$out" ] || fail "recognized GitHub SSH host must keep canonical auth host, got: $out"

  case_dir="$TMP_ROOT/forge-overlapping-host-lists"
  project="$case_dir/home/projects/overlap"
  mkdir -p "$project" "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' forge.example > "$case_dir/home/config/github-hosts"
  git -C "$project" init -q
  git -C "$project" remote add origin https://forge.example/team/project.git
  out=$(HOME="$case_dir/home" FM_HOME="$case_dir/home" FM_PROJECTS_OVERRIDE="$case_dir/home/projects" \
    FM_GITLAB_HOSTS=forge.example \
    bash -c '. "$1"; fm_forge_detect_provider "$2"' _ \
    "$ROOT/bin/fm-forge-lib.sh" "$project")
  [ "$out" = unknown ] || fail "an overlapping provider host must classify as unknown, got: $out"

  case_dir="$TMP_ROOT/forge-space-project-id"
  project="$case_dir/home/projects/project with spaces"
  mkdir -p "$project" "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  git -C "$project" init -q
  git -C "$project" remote add origin https://github.com/example/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  calls="$case_dir/gh.calls"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_GH_CALLS:?}"
exit 1
SH
  chmod +x "$fakebin/gh"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_GH_CALLS="$calls" FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$(wc -l < "$calls" | tr -d ' ')" = 1 ] \
    || fail "a space-containing project ID must produce one GitHub auth check, got: $(cat "$calls")"
  [ "$out" = "NEEDS_GH_AUTH: github.com" ] \
    || fail "space-containing project IDs must retain one GitHub auth diagnostic, got: $out"

  mkdir -p "$case_dir/home/projects/github-two"
  git -C "$case_dir/home/projects/github-two" init -q
  git -C "$case_dir/home/projects/github-two" remote add origin https://github.com/example/other.git
  : > "$calls"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_GH_CALLS="$calls" FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$(wc -l < "$calls" | tr -d ' ')" = 1 ] \
    || fail "same-host auth checks must be deduplicated, got: $(cat "$calls")"
  [ "$out" = "NEEDS_GH_AUTH: github.com" ] \
    || fail "same-host GitHub projects must retain one auth diagnostic, got: $out"
  pass "bootstrap applies provider-specific CLI and host-scoped auth policy"
}

test_forge_ssh_effective_destination_controls_provider_and_auth() {
  local case_dir fakebin out project calls

  case_dir="$TMP_ROOT/forge-ssh-effective-destination"
  project="$case_dir/home/projects/redirected"
  mkdir -p "$project" "$case_dir/home/config" "$case_dir/home/.ssh"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' 'Host github.com' '  HostName review.example' > "$case_dir/home/.ssh/config"
  git -C "$project" init -q
  git -C "$project" remote add origin git@github.com:example/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  calls="$case_dir/gh.calls"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_GH_CALLS:?}"
exit 0
SH
  chmod +x "$fakebin/gh"
  out=$(PATH="$fakebin:$BASE_PATH" HOME="$case_dir/home" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_GH_CALLS="$calls" FM_BOOTSTRAP_DETECT_ONLY=1 \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "FORGE_UNSUPPORTED: redirected (host: review.example)" ] \
    || fail "an SSH redirect away from GitHub must fail closed, got: $out"
  [ ! -s "$calls" ] \
    || fail "an unsupported effective SSH host must not invoke GitHub auth, got: $(cat "$calls")"
  pass "bootstrap uses the effective SSH destination for provider and auth boundaries"
}

test_forge_custom_git_ssh_command_controls_provider_and_auth() {
  local case_dir fakebin out project custom tilde tilde_custom backslash_custom calls token option ssh_command status

  case_dir="$TMP_ROOT/forge-custom-git-ssh-command"
  tilde=$(printf '\176')
  project="$case_dir/home/projects/custom-ssh"
  custom="$case_dir/custom.conf"
  mkdir -p "$project" "$case_dir/home/config" "$case_dir/home/.ssh/ssh.d"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' 'Include ssh.d/aliases' > "$custom"
  printf '%s\n' 'Include nested.conf' > "$case_dir/home/.ssh/ssh.d/aliases"
  printf '%s\n' 'Host github.com' '  HostName review.example' > "$case_dir/home/.ssh/nested.conf"
  git -C "$project" init -q
  git -C "$project" remote add origin git@github.com:example/project.git
  git -C "$project" config core.sshCommand "ssh -F $custom"
  fakebin=$(make_fake_toolchain "$case_dir")
  calls="$case_dir/gh.calls"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_GH_CALLS:?}"
exit 0
SH
  chmod +x "$fakebin/gh"
  out=$(PATH="$fakebin:$BASE_PATH" HOME="$case_dir/home" FM_HOME="$case_dir/home" \
    FM_ROOT_OVERRIDE="$case_dir/home" FM_FAKE_GH_CALLS="$calls" FM_BOOTSTRAP_DETECT_ONLY=1 \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "FORGE_UNSUPPORTED: custom-ssh (host: review.example)" ] \
    || fail "core.sshCommand must determine the effective provider host, got: $out"
  [ ! -s "$calls" ] \
    || fail "core.sshCommand resolving to an unsupported host must not invoke GitHub auth, got: $(cat "$calls")"
  printf '%s\n' 'Match user git' '  HostName review.example' > "$custom"
  set +e
  out=$(HOME="$case_dir/home" bash -c \
    '. "$1"; fm_forge_resolve_host git@github.com:example/project.git 1 "$2"' _ \
    "$ROOT/bin/fm-forge-lib.sh" "$project")
  status=$?
  set +e
  [ "$status" -ne 0 ] && [ -z "$out" ] \
    || fail "custom SSH configs must reject unsupported Match context"
  printf '%s\n' 'Host github.com' '  HostName review.example' > "$custom"
  git -C "$project" config core.sshCommand "ssh -F$custom"
  out=$(HOME="$case_dir/home" bash -c \
    '. "$1"; fm_forge_resolve_host git@github.com:example/project.git 1 "$2"' _ \
    "$ROOT/bin/fm-forge-lib.sh" "$project")
  [ "$out" = review.example ] || fail "attached literal SSH config paths must remain supported, got: $out"
  tilde_custom="$case_dir/home/.ssh/custom.conf"
  mkdir -p "${tilde_custom%/*}"
  printf '%s\n' 'Host github.com' '  HostName review.example' > "$tilde_custom"
  git -C "$project" config core.sshCommand "ssh -F ${tilde}/.ssh/custom.conf"
  out=$(HOME="$case_dir/home" bash -c \
    '. "$1"; fm_forge_resolve_host git@github.com:example/project.git 1 "$2"' _ \
    "$ROOT/bin/fm-forge-lib.sh" "$project")
  [ "$out" = review.example ] || fail "tilde SSH config paths must remain supported, got: $out"
  printf '%s\n' 'Host github.com' '  HostName review.example' > "$case_dir/home/.ssh/config"
  for ssh_command in \
    "ssh -i ${tilde}/.ssh/id_ed25519 -o IdentitiesOnly=yes" \
    "ssh -i${tilde}/.ssh/id_ed25519 -oIdentitiesOnly=no" \
    "ssh -i ${tilde}/.ssh/id_ed25519 -o IdentitiesOnly=yes -F $custom" \
    "ssh -i${tilde}/.ssh/id_ed25519 -oIdentitiesOnly=no -F$custom"; do
    git -C "$project" config core.sshCommand "$ssh_command"
    out=$(HOME="$case_dir/home" bash -c \
      '. "$1"; fm_forge_resolve_host git@github.com:example/project.git 1 "$2"' _ \
      "$ROOT/bin/fm-forge-lib.sh" "$project")
    [ "$out" = review.example ] || fail "identity-only SSH options must remain supported: $ssh_command"
  done
  for ssh_command in \
    'ssh -o ProxyCommand=none' \
    "ssh -o IdentityFile=${tilde}/.ssh/id_ed25519" \
    'ssh -oIdentitiesOnly=maybe'; do
    git -C "$project" config core.sshCommand "$ssh_command"
    set +e
    out=$(HOME="$case_dir/home" bash -c \
      '. "$1"; fm_forge_resolve_host git@github.com:example/project.git 1 "$2"' _ \
      "$ROOT/bin/fm-forge-lib.sh" "$project")
    status=$?
    set +e
    [ "$status" -ne 0 ] && [ -z "$out" ] \
      || fail "destination-affecting or malformed SSH options must fail closed: $ssh_command"
  done
  backslash_custom="$case_dir/unsafe\\config"
  printf '%s\n' 'Host github.com' '  HostName github.com' > "$backslash_custom"
  ssh_cfg=$(printf '\044SSH_CFG')
  for token in "$ssh_cfg" "${tilde}otheruser/.ssh/config" '%h.conf' "$case_dir/unsafe*.conf" "$backslash_custom"; do
    for option in spaced attached; do
      if [ "$option" = spaced ]; then
        ssh_command="ssh -F $token"
      else
        ssh_command="ssh -F$token"
      fi
      git -C "$project" config core.sshCommand "$ssh_command"
      set +e
      out=$(HOME="$case_dir/home" bash -c \
        '. "$1"; fm_forge_resolve_host git@github.com:example/project.git 1 "$2"' _ \
        "$ROOT/bin/fm-forge-lib.sh" "$project")
      status=$?
      set +e
      [ "$status" -ne 0 ] && [ -z "$out" ] \
        || fail "unsupported SSH config token must fail closed: $option $token"
    done
  done
  pass "bootstrap honors repository core.sshCommand for forge classification"
}

test_forge_ssh_port_boundary() {
  local case_dir project custom out status

  case_dir="$TMP_ROOT/forge-ssh-port-boundary"
  project="$case_dir/home/projects/port-check"
  custom="$case_dir/custom.conf"
  mkdir -p "$project" "$case_dir/home/.ssh"
  printf '%s\n' 'Host github.com' '  HostName github.com' '  Port 22' > "$case_dir/home/.ssh/config"
  printf '%s\n' 'Host github.com' '  HostName github.com' '  Port 22' > "$custom"
  git -C "$project" init -q
  git -C "$project" remote add origin git@github.com:example/project.git
  git -C "$project" config core.sshCommand "ssh -F $custom"
  out=$(HOME="$case_dir/home" bash -c \
    '. "$1"; fm_forge_resolve_host git@github.com:example/project.git 1 "$2"' _ \
    "$ROOT/bin/fm-forge-lib.sh" "$project")
  [ "$out" = github.com ] || fail "explicit default SSH port must remain supported, got: $out"
  git -C "$project" config --unset core.sshCommand || true
  out=$(HOME="$case_dir/home" bash -c \
    '. "$1"; fm_forge_resolve_host git@github.com:example/project.git 1 "$2"' _ \
    "$ROOT/bin/fm-forge-lib.sh" "$project")
  [ "$out" = github.com ] || fail "default SSH port must remain supported, got: $out"
  printf '%s\n' 'Host github.com' '  HostName github.com' '  Port 29418' > "$case_dir/home/.ssh/config"
  set +e
  out=$(HOME="$case_dir/home" bash -c \
    '. "$1"; fm_forge_resolve_host git@github.com:example/project.git 1 "$2"' _ \
    "$ROOT/bin/fm-forge-lib.sh" "$project")
  status=$?
  set +e
  [ "$status" -ne 0 ] && [ -z "$out" ] \
    || fail "non-default default-config SSH port must fail closed"
  printf '%s\n' 'Host github.com' '  HostName github.com' '  Port 29418' > "$custom"
  git -C "$project" config core.sshCommand "ssh -F $custom"
  set +e
  out=$(HOME="$case_dir/home" bash -c \
    '. "$1"; fm_forge_resolve_host git@github.com:example/project.git 1 "$2"' _ \
    "$ROOT/bin/fm-forge-lib.sh" "$project")
  status=$?
  set +e
  [ "$status" -ne 0 ] && [ -z "$out" ] \
    || fail "non-default explicit SSH port must fail closed"
  out=$(HOME="$case_dir/home" bash -c \
    '. "$1"; fm_forge_resolve_host ssh://github.com:22/example/project.git 1 "$2"' _ \
    "$ROOT/bin/fm-forge-lib.sh" "$project")
  [ "$out" = github.com ] || fail "explicit SSH URL port 22 must override config port, got: $out"
  set +e
  out=$(HOME="$case_dir/home" bash -c \
    '. "$1"; fm_forge_resolve_host ssh://github.com:29418/example/project.git 1 "$2"' _ \
    "$ROOT/bin/fm-forge-lib.sh" "$project")
  status=$?
  set +e
  [ "$status" -ne 0 ] && [ -z "$out" ] \
    || fail "non-default explicit SSH URL port must fail closed"
  for url in \
    https://github.com:443/example/project.git \
    http://github.com:80/example/project.git \
    git://github.com:9418/example/project.git \
    git+https://github.com:443/example/project.git \
    git+http://github.com:80/example/project.git; do
    out=$(HOME="$case_dir/home" bash -c \
      '. "$1"; fm_forge_resolve_host "$3" 1 "$2"' _ \
      "$ROOT/bin/fm-forge-lib.sh" "$project" "$url")
    [ "$out" = github.com ] || fail "default URL port must remain supported: $url -> $out"
  done
  for url in \
    https://github.com:8443/example/project.git \
    http://github.com:8080/example/project.git \
    git://github.com:29418/example/project.git \
    git+https://github.com:8443/example/project.git \
    git+http://github.com:8080/example/project.git \
    https://gitlab.com:8443/example/project.git \
    https://gitlab-unlisted.example:8443/example/project.git \
    https://github.com:not-a-port/example/project.git; do
    set +e
    out=$(HOME="$case_dir/home" bash -c \
      '. "$1"; fm_forge_resolve_host "$3" 1 "$2"' _ \
      "$ROOT/bin/fm-forge-lib.sh" "$project" "$url")
    status=$?
    set +e
    [ "$status" -ne 0 ] && [ -z "$out" ] \
      || fail "non-default or invalid URL port must fail closed: $url -> $out"
  done
  out=$(FM_GITLAB_HOSTS=gitlab.example HOME="$case_dir/home" bash -c \
    '. "$1"; fm_forge_resolve_host "$3" 1 "$2"' _ \
    "$ROOT/bin/fm-forge-lib.sh" "$project" \
    https://gitlab.example:8443/example/project.git)
  [ "$out" = gitlab.example ] \
    || fail "an explicitly configured self-hosted GitLab HTTPS port must remain supported: $out"
  for url in \
    https://gitlab.example:000/example/project.git \
    https://gitlab.example:not-a-port/example/project.git; do
    set +e
    out=$(FM_GITLAB_HOSTS=gitlab.example HOME="$case_dir/home" bash -c \
      '. "$1"; fm_forge_resolve_host "$3" 1 "$2"' _ \
      "$ROOT/bin/fm-forge-lib.sh" "$project" "$url")
    status=$?
    set +e
    [ "$status" -ne 0 ] && [ -z "$out" ] \
      || fail "malformed configured GitLab HTTPS port must fail closed: $url -> $out"
  done
  pass "SSH provider classification enforces the supported port boundary"
}

test_forge_explicit_ssh_config_ignores_default_system_config() {
local case_dir custom result system_seen
case_dir="$TMP_ROOT/forge-explicit-ssh-config-boundary"
custom="$case_dir/custom.conf"
system_seen="$case_dir/system-config-read"
mkdir -p "$case_dir"
printf '%s\n' 'Host github.com' ' HostName custom.example' > "$custom"
result=$(HOME="$case_dir/home" bash -c '
. "$1"
custom=$2
system_seen=$3
fm_forge_effective_ssh_command() {
printf "ssh -F %s\\n" "$custom"
}
fm_forge_safe_ssh_config_file() {
case "$1" in
"$custom")
printf "%s\\n" "Host github.com" " HostName custom.example"
;;
/etc/ssh/ssh_config)
: > "$system_seen"
printf "%s\\n" "Host github.com" " HostName system.example"
;;
esac
}
fm_forge_resolve_host git@github.com:team/project.git 1 "$PWD"
' _ "$ROOT/bin/fm-forge-lib.sh" "$custom" "$system_seen")
[ "$result" = custom.example ] \
|| fail "an explicit SSH config must retain its own HostName mapping, got: $result"
[ ! -e "$system_seen" ] \
|| fail "an explicit SSH config must not read the default system SSH config"
pass "explicit SSH configs exclude default system settings"
}
test_forge_custom_ssh_wrapper_fails_closed() {
  local case_dir fakebin out project wrapper marker calls

  case_dir="$TMP_ROOT/forge-custom-ssh-wrapper"
  project="$case_dir/home/projects/wrapped-ssh"
  wrapper="$case_dir/custom-bin/ssh"
  marker="$case_dir/wrapper-ran"
  mkdir -p "$project" "$case_dir/home/config" "${wrapper%/*}"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' '#!/usr/bin/env bash' "printf wrapper-ran > \"\$WRAPPER_MARKER\"" > "$wrapper"
  chmod +x "$wrapper"
  git -C "$project" init -q
  git -C "$project" remote add origin git@github.com:example/project.git
  git -C "$project" config core.sshCommand "$wrapper"
  fakebin=$(make_fake_toolchain "$case_dir")
  calls="$case_dir/gh.calls"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_GH_CALLS:?}"
exit 0
SH
  chmod +x "$fakebin/gh"
  out=$(PATH="$fakebin:$BASE_PATH" HOME="$case_dir/home" FM_HOME="$case_dir/home" \
    FM_ROOT_OVERRIDE="$case_dir/home" WRAPPER_MARKER="$marker" FM_FAKE_GH_CALLS="$calls" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "FORGE_UNSUPPORTED: wrapped-ssh (host: unresolved)" ] \
    || fail "an unverified SSH wrapper must fail closed, got: $out"
  [ ! -e "$marker" ] || fail "provider detection executed an unverified SSH wrapper"
  [ ! -s "$calls" ] || fail "an unverified SSH wrapper must not invoke GitHub auth, got: $(cat "$calls")"
  pass "bootstrap rejects unverified custom SSH executables"
}

test_forge_path_ssh_wrapper_fails_closed() {
  local case_dir fakebin out project wrapper marker calls

  case_dir="$TMP_ROOT/forge-path-ssh-wrapper"
  project="$case_dir/home/projects/path-wrapped-ssh"
  wrapper="$case_dir/custom-bin/ssh"
  marker="$case_dir/path-wrapper-ran"
  mkdir -p "$project" "$case_dir/home/config" "${wrapper%/*}"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' '#!/usr/bin/env bash' "printf wrapper-ran > \"\$PATH_WRAPPER_MARKER\"" \
    > "$wrapper"
  chmod +x "$wrapper"
  git -C "$project" init -q
  git -C "$project" remote add origin git@github.com:example/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  calls="$case_dir/gh.calls"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_GH_CALLS:?}"
exit 0
SH
  chmod +x "$fakebin/gh"
  out=$(PATH="$fakebin:${wrapper%/*}:$BASE_PATH" HOME="$case_dir/home" FM_HOME="$case_dir/home" \
    FM_ROOT_OVERRIDE="$case_dir/home" PATH_WRAPPER_MARKER="$marker" FM_FAKE_GH_CALLS="$calls" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "FORGE_UNSUPPORTED: path-wrapped-ssh (host: unresolved)" ] \
    || fail "an unverified PATH SSH wrapper must fail closed, got: $out"
  [ ! -e "$marker" ] || fail "provider detection executed an unverified PATH SSH wrapper"
  [ ! -s "$calls" ] || fail "an unverified PATH SSH wrapper must not invoke GitHub auth, got: $(cat "$calls")"
  pass "bootstrap rejects unverified PATH SSH executables"
}

test_forge_explicit_ssh_path_ignores_path_wrapper() {
  local case_dir fakebin out project wrapper marker calls verified_ssh

  case_dir="$TMP_ROOT/forge-explicit-ssh-path"
  project="$case_dir/home/projects/explicit-ssh"
  wrapper="$case_dir/custom-bin/ssh"
  marker="$case_dir/explicit-wrapper-ran"
  mkdir -p "$project" "$case_dir/home/config" "${wrapper%/*}"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' '#!/usr/bin/env bash' "printf wrapper-ran > \"\$EXPLICIT_WRAPPER_MARKER\"" > "$wrapper"
  chmod +x "$wrapper"
  if [ -x /usr/bin/ssh ]; then verified_ssh=/usr/bin/ssh
  elif [ -x /bin/ssh ]; then verified_ssh=/bin/ssh
  else fail "no approved absolute SSH executable is available"; fi
  git -C "$project" init -q
  git -C "$project" remote add origin git@github.com:example/project.git
  git -C "$project" config core.sshCommand "$verified_ssh"
  fakebin=$(make_fake_toolchain "$case_dir")
  calls="$case_dir/gh.calls"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_GH_CALLS:?}"
exit 0
SH
  chmod +x "$fakebin/gh"
  out=$(PATH="$fakebin:${wrapper%/*}:$BASE_PATH" HOME="$case_dir/home" FM_HOME="$case_dir/home" \
    FM_ROOT_OVERRIDE="$case_dir/home" EXPLICIT_WRAPPER_MARKER="$marker" FM_FAKE_GH_CALLS="$calls" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "an approved absolute SSH executable must remain usable with a PATH wrapper, got: $out"
  [ "$(cat "$calls")" = "auth status --hostname github.com" ] \
    || fail "explicit SSH executable detection must authenticate against GitHub, got: $(cat "$calls")"
  [ ! -e "$marker" ] || fail "provider detection executed the PATH wrapper instead of the explicit SSH executable"
  pass "approved absolute SSH executables bypass untrusted PATH wrappers"
}

test_forge_effective_remote_rewrites() {
  local case_dir fakebin out project github_calls gitlab_calls

  case_dir="$TMP_ROOT/forge-effective-remote"
  github_calls="$case_dir/github.calls"
  gitlab_calls="$case_dir/gitlab.calls"
  mkdir -p "$case_dir/home/projects/github-alias" "$case_dir/home/projects/gitlab-alias" \
    "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  project="$case_dir/home/projects/github-alias"
  git -C "$project" init -q
  git -C "$project" remote add origin ssh://github-alias.example/team/project.git
  git -C "$project" config url."https://github.com/".insteadOf \
    ssh://github-alias.example/
  project="$case_dir/home/projects/gitlab-alias"
  git -C "$project" init -q
  git -C "$project" remote add origin ssh://gitlab-alias.example/team/project.git
  git -C "$project" config url."https://gitlab.example/".insteadOf \
    ssh://gitlab-alias.example/
  fakebin=$(make_fake_toolchain "$case_dir")
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_GH_CALLS:?}"
exit 0
SH
  chmod +x "$fakebin/gh"
  cat > "$fakebin/glab" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_GLAB_CALLS:?}"
exit 0
SH
  chmod +x "$fakebin/glab"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_GITLAB_HOSTS=gitlab.example FM_FAKE_GH_CALLS="$github_calls" \
    FM_FAKE_GLAB_CALLS="$gitlab_calls" FM_BOOTSTRAP_DETECT_ONLY=1 \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "Git URL aliases rewritten to supported providers must bootstrap cleanly, got: $out"
  [ "$(cat "$github_calls")" = "auth status --hostname github.com" ] \
    || fail "GitHub alias rewrite must authenticate against the effective host, got: $(cat "$github_calls")"
  [ "$(cat "$gitlab_calls")" = "auth status --hostname gitlab.example" ] \
    || fail "GitLab alias rewrite must authenticate against the effective host, got: $(cat "$gitlab_calls")"

  case_dir="$TMP_ROOT/forge-effective-remote-unsupported"
  project="$case_dir/home/projects/rewritten-away"
  github_calls="$case_dir/github.calls"
  mkdir -p "$project" "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  git -C "$project" init -q
  git -C "$project" remote add origin https://github.com/team/project.git
  git -C "$project" config url."https://unsupported.example/".insteadOf \
    https://github.com/
  fakebin=$(make_fake_toolchain "$case_dir")
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_GH_CALLS:?}"
exit 0
SH
  chmod +x "$fakebin/gh"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_GH_CALLS="$github_calls" FM_BOOTSTRAP_DETECT_ONLY=1 \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "FORGE_UNSUPPORTED: rewritten-away (host: unsupported.example)" ] \
    || fail "a GitHub URL rewritten to an unsupported host must fail closed, got: $out"
  [ ! -s "$github_calls" ] \
    || fail "an unsupported effective host must not invoke GitHub auth, got: $(cat "$github_calls")"
  pass "bootstrap classifies Git remotes by their effective insteadOf destination"
}

test_forge_ssh_user_config_precedes_system_config() {
  local case_dir result system_result

  case_dir="$TMP_ROOT/forge-ssh-config-precedence"
  mkdir -p "$case_dir/home/.ssh"
  result=$(PATH="$BASE_PATH" HOME="$case_dir/home" \
    bash -c '
      . "$1"
      fm_forge_safe_ssh_config_file() {
        case "$1" in
          "$HOME/.ssh/config")
            printf "%s\n" "Host conflicting-alias" "HostName user.example" "Host unrelated"
            ;;
          /etc/ssh/ssh_config)
            printf "%s\n" "HostName system.example"
            ;;
        esac
      }
      fm_forge_resolve_host git@conflicting-alias:team/project.git 1
    ' _ "$ROOT/bin/fm-forge-lib.sh")
  system_result=$(PATH="$BASE_PATH" HOME="$case_dir/home" \
    bash -c '
. "$1"
fm_forge_safe_ssh_config_file() {
case "$1" in
"$HOME/.ssh/config")
printf "%s\n" "Host conflicting-alias" "HostName user.example" "Host unrelated"
;;
/etc/ssh/ssh_config)
printf "%s\n" "HostName system.example"
;;
esac
}
fm_forge_resolve_host git@system-default:team/project.git 1
' _ "$ROOT/bin/fm-forge-lib.sh")
  [ "$result" = user.example ] \
    || fail "user SSH HostName must win over the system value, got: $result"
  [ "$system_result" = system.example ] \
    || fail "a trailing user Host block must not suppress system global HostName, got: $system_result"
  pass "forge SSH resolution preserves user-before-system precedence"
}


test_forge_provider_bootstrap_contracts() {
  local case_dir fakebin out project project_two before after before_two after_two

  case_dir="$TMP_ROOT/forge-unknown"
  project="$case_dir/home/projects/mystery"
  mkdir -p "$project" "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  git -C "$project" init -q
  git -C "$project" remote add origin https://code.example/team/project.git
  project_two="$case_dir/home/projects/mystery-two"
  mkdir -p "$project_two"
  git -C "$project_two" init -q
  git -C "$project_two" remote add origin https://other.example/team/project.git
  before="$case_dir/unknown-before"
  after="$case_dir/unknown-after"
  before_two="$case_dir/unknown-two-before"
  after_two="$case_dir/unknown-two-after"
  snapshot_clone_state "$project" "$before"
  snapshot_clone_state "$project_two" "$before_two"
  fakebin=$(make_fake_toolchain "$case_dir")
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  snapshot_clone_state "$project" "$after"
  snapshot_clone_state "$project_two" "$after_two"
  assert_contains "$out" "FORGE_UNSUPPORTED: mystery (host: code.example)" \
    "the first unsupported project must retain its diagnostic"
  assert_contains "$out" "FORGE_UNSUPPORTED: mystery-two (host: other.example)" \
    "the second unsupported project must retain its diagnostic"
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 2 ] \
    || fail "unsupported projects must be reported once each, got: $out"
  cmp -s "$before" "$after" || fail "bootstrap mutated an unsupported-origin clone"
  cmp -s "$before_two" "$after_two" || fail "bootstrap mutated the second unsupported-origin clone"

  case_dir="$TMP_ROOT/forge-malformed-binding"
  project="$case_dir/home/projects/malformed"
  mkdir -p "$project" "$case_dir/home/config" "$case_dir/home/data"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' '- malformed [no-mistakes forge=gitub] - malformed binding (added 2026-09-15)' \
    > "$case_dir/home/data/projects.md"
  git -C "$project" init -q
  git -C "$project" remote add origin https://github.com/example/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "FORGE_UNSUPPORTED: malformed (host: github.com)" ] \
    || fail "malformed forge binding must fail closed instead of inferring GitHub, got: $out"

  case_dir="$TMP_ROOT/forge-nested-directory"
  project="$case_dir/home/projects/not-a-clone"
  mkdir -p "$project/nested" "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  git -C "$case_dir/home" init -q
  git -C "$case_dir/home" remote add origin https://github.com/example/parent.git
  fakebin=$(make_fake_toolchain "$case_dir")
  rm -f "$fakebin/gh" "$fakebin/gh-axi"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "nested directories must not inherit parent forge requirements, got: $out"

  case_dir="$TMP_ROOT/forge-https-ignores-ssh-config"
  project="$case_dir/home/projects/github-project"
  mkdir -p "$project" "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  git -C "$project" init -q
  git -C "$project" remote add origin https://github.com/example/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  cat > "$fakebin/ssh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' 'hostname ssh.github.com'
SH
  chmod +x "$fakebin/ssh"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "HTTPS origin must ignore SSH hostname rewriting, got: $out"

  case_dir="$TMP_ROOT/forge-https-unknown-ignores-ssh-config"
  project="$case_dir/home/projects/unknown-project"
  mkdir -p "$project" "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  git -C "$project" init -q
  git -C "$project" remote add origin https://code.example/team/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  cat > "$fakebin/ssh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' 'hostname github.com'
SH
  chmod +x "$fakebin/ssh"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "FORGE_UNSUPPORTED: unknown-project (host: code.example)" ] \
    || fail "HTTPS unknown origin must not inherit SSH provider classification, got: $out"

  case_dir="$TMP_ROOT/forge-scp-no-user"
  project="$case_dir/home/projects/github-project"
  mkdir -p "$project" "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  git -C "$project" init -q
  git -C "$project" remote add origin github.com:example/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "scp origin without a user must resolve as GitHub, got: $out"

  case_dir="$TMP_ROOT/forge-local-origin"
  project="$case_dir/home/projects/local-project"
  mkdir -p "$project" "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  git -C "$project" init -q
  git -C "$project" remote add origin "file://$case_dir/local-upstream.git"
  fakebin=$(make_fake_toolchain "$case_dir")
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "file origin must remain local and bootstrap silently, got: $out"
  git -C "$project" remote set-url origin subdir/repo.git
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "relative origin must remain local and bootstrap silently, got: $out"
  git -C "$project" remote set-url origin 'C:/mirrors/upstream.git'
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "Windows drive-letter origin must remain local and bootstrap silently, got: $out"
  git -C "$project" remote set-url origin 'C:\mirrors\upstream.git'
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "Windows backslash origin must remain local and bootstrap silently, got: $out"
  git -C "$project" remote set-url origin "git+file://$case_dir/local-upstream.git"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "git+file origin must remain local and bootstrap silently, got: $out"

  case_dir="$TMP_ROOT/forge-local-only-remote"
  project="$case_dir/home/projects/local-project"
  mkdir -p "$project" "$case_dir/home/config" "$case_dir/home/data"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' '- local-project [local-only] - local work (added 2026-08-27)' > "$case_dir/home/data/projects.md"
  git -C "$project" init -q
  git -C "$project" remote add origin https://github.com/example/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  rm -f "$fakebin/gh" "$fakebin/gh-axi"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "local-only projects must not require forge tooling or auth, got: $out"

  case_dir="$TMP_ROOT/forge-upstream-only"
  project="$case_dir/home/projects/upstream-only"
  mkdir -p "$project" "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  git -C "$project" init -q
  git -C "$project" remote add upstream https://github.com/example/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  rm -f "$fakebin/gh" "$fakebin/gh-axi"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "a non-origin remote must not create forge requirements, got: $out"

  case_dir="$TMP_ROOT/forge-gitlab"
  project="$case_dir/home/projects/gitlab-project"
  mkdir -p "$project" "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  git -C "$project" init -q
  git -C "$project" remote add origin https://user@gitlab.example:8443/team/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_GITLAB_HOSTS=gitlab.example FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" "MISSING: glab (install: brew install glab  # or the platform's package manager)" \
    "GitLab remote with userinfo and port must require installable glab"
  assert_contains "$out" "NEEDS_GLAB_AUTH: gitlab.example:8443" \
    "GitLab remote without glab must still surface the deferred auth diagnostic"

  cat > "$fakebin/glab" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$fakebin/glab"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_GITLAB_HOSTS=gitlab.example FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "NEEDS_GLAB_AUTH: gitlab.example:8443" ] \
    || fail "GitLab auth diagnostic must retain the normalized host, got: $out"

  calls="$case_dir/glab.calls"
  cat > "$fakebin/glab" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_GLAB_CALLS:?}"
case "$*" in
  "config get api_host --host gitlab.example")
    printf '%s\n' "${FM_FAKE_GLAB_API_HOST:-gitlab.example}"
    ;;
  "config get api_protocol --host gitlab.example")
    printf '%s\n' "${FM_FAKE_GLAB_API_PROTOCOL:-https}"
    ;;
  "auth status --hostname gitlab.example")
    [ "${FM_FAKE_GLAB_AUTH:-fail}" = ok ]
    ;;
  *)
    exit 1
    ;;
esac
SH
  chmod +x "$fakebin/glab"
  : > "$calls"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_GITLAB_HOSTS=gitlab.example FM_FAKE_GLAB_CALLS="$calls" \
    FM_FAKE_GLAB_API_HOST=gitlab.example:8443 FM_FAKE_GLAB_API_PROTOCOL=https \
    FM_FAKE_GLAB_AUTH=ok FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "matching GitLab custom authority must authenticate, got: $out"
  assert_contains "$(cat "$calls")" "config get api_host --host gitlab.example" \
    "custom GitLab auth must verify the configured API host"
  assert_contains "$(cat "$calls")" "config get api_protocol --host gitlab.example" \
    "custom GitLab auth must verify the configured API protocol"
  assert_contains "$(cat "$calls")" "auth status --hostname gitlab.example" \
    "custom GitLab auth must use the hostname as the instance key"
  assert_not_contains "$(cat "$calls")" "auth status --hostname gitlab.example:8443" \
    "custom GitLab auth must not pass host:port as the instance key"

  : > "$calls"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_GITLAB_HOSTS=gitlab.example FM_FAKE_GLAB_CALLS="$calls" \
    FM_FAKE_GLAB_API_HOST=gitlab.example FM_FAKE_GLAB_API_PROTOCOL=https \
    FM_FAKE_GLAB_AUTH=fail FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "NEEDS_GLAB_AUTH: gitlab.example:8443" ] \
    || fail "mismatched GitLab custom authority must fail closed, got: $out"
  assert_not_contains "$(cat "$calls")" "auth status" \
    "mismatched GitLab custom authority must not probe auth"

  git -C "$project" remote set-url origin https://gitlab.example/team/project.git
  : > "$calls"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_GITLAB_HOSTS=gitlab.example FM_FAKE_GLAB_CALLS="$calls" FM_FAKE_GLAB_AUTH=ok \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "default GitLab authority must authenticate normally, got: $out"
  [ "$(cat "$calls")" = "auth status --hostname gitlab.example" ] \
    || fail "default GitLab auth must skip custom-authority probing, got: $(cat "$calls")"

  case_dir="$TMP_ROOT/forge-network-only-mixed"
  project="$case_dir/home/projects/unknown"
  github_project="$case_dir/home/projects/github"
  mkdir -p "$project" "$github_project" "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  git -C "$project" init -q
  git -C "$project" remote add origin https://code.example/team/project.git
  git -C "$github_project" init -q
  git -C "$github_project" remote add origin https://github.com/example/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$fakebin/gh"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_NETWORK=only FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" "FORGE_UNSUPPORTED: unknown (host: code.example)" \
    "network-only bootstrap must fail closed for unknown origins"
  assert_contains "$out" "NEEDS_GH_AUTH: github.com" \
    "an unknown origin must not suppress GitHub auth remediation in a mixed home"

  pass "bootstrap keeps origin-only local semantics and owns forge remediation"
}

test_forge_provider_explicit_gerrit_binding() {
  local case_dir fakebin out project
  case_dir="$TMP_ROOT/forge-gerrit-binding"
  project="$case_dir/home/projects/gerrit-project"
  mkdir -p "$project" "$case_dir/home/config" "$case_dir/home/data"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' '- gerrit-project [no-mistakes forge=gerrit] - review project (added 2026-09-15)' \
    > "$case_dir/home/data/projects.md"
  git -C "$project" init -q
  git -C "$project" remote add origin ssh://review.example:29418/team/project
  fakebin=$(make_fake_toolchain "$case_dir")
  rm -f "$fakebin/gh" "$fakebin/gh-axi"
  fm_fake_exit0 "$fakebin" jq
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" "MISSING: gerrit-axi (install: npm install -g gerrit-axi)" \
    "explicit Gerrit binding must require gerrit-axi"
  fm_fake_exit0 "$fakebin" gerrit-axi
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "explicit Gerrit binding must avoid GitHub auth and unsupported diagnostics, got: $out"
  pass "bootstrap honors explicit Gerrit provider bindings"
}

test_forge_provider_no_origin_binding_and_refusal() {
  local case_dir fakebin out project

  case_dir="$TMP_ROOT/forge-gerrit-no-origin"
  project="$case_dir/home/projects/gerrit-no-origin"
  mkdir -p "$project" "$case_dir/home/config" "$case_dir/home/data"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' '- gerrit-no-origin [no-mistakes forge=gerrit] - review project (added 2026-09-15)' \
    > "$case_dir/home/data/projects.md"
  git -C "$project" init -q
  fakebin=$(make_fake_toolchain "$case_dir")
  rm -f "$fakebin/gh" "$fakebin/gh-axi"
  fm_fake_exit0 "$fakebin" jq
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" "MISSING: gerrit-axi (install: npm install -g gerrit-axi)" \
    "a no-origin Gerrit binding must still require gerrit-axi"
  assert_not_contains "$out" "FORGE_UNSUPPORTED" \
    "a no-origin Gerrit binding must not lose its provider identity"

  case_dir="$TMP_ROOT/forge-local-only-no-origin"
  project="$case_dir/home/projects/local-only-no-origin"
  mkdir -p "$project" "$case_dir/home/config" "$case_dir/home/data"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' '- local-only-no-origin [local-only forge=gerrit] - local work (added 2026-09-15)' \
    > "$case_dir/home/data/projects.md"
  git -C "$project" init -q
  fakebin=$(make_fake_toolchain "$case_dir")
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "FLEET_SYNC: local-only-no-origin: skipped: registry entry does not resolve to a delivery posture (run bin/fm-project-mode.sh local-only-no-origin for the refusal)" ] \
    || fail "a no-origin local-only forge refusal must remain observable, got: $out"
  pass "bootstrap preserves no-origin forge bindings and refusals"
}

test_forge_provider_explicit_legacy_bindings() {
  local case_dir fakebin out forgejo external
  case_dir="$TMP_ROOT/forge-legacy-bindings"
  forgejo="$case_dir/home/projects/forgejo-project"
  external="$case_dir/home/projects/external-project"
  mkdir -p "$forgejo" "$external" "$case_dir/home/config" "$case_dir/home/data"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' '- forgejo-project [no-mistakes forge=forgejo] - review project (added 2026-09-15)' > "$case_dir/home/data/projects.md"
  printf '%s\n' '- external-project [direct-PR forge=external] - review project (added 2026-09-15)' >> "$case_dir/home/data/projects.md"
  git -C "$forgejo" init -q
  git -C "$forgejo" remote add origin https://forge.example/team/project.git
  git -C "$external" init -q
  git -C "$external" remote add origin https://review.example/team/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  rm -f "$fakebin/gh" "$fakebin/gh-axi"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "MISSING: tea (install: brew install tea  # or the platform's package manager)" ] \
    || fail "explicit Forgejo binding must require tea, got: $out"
  assert_not_contains "$out" "gh" \
    "explicit Forgejo and external bindings must not require GitHub tooling or auth"
  assert_not_contains "$out" "FORGE_UNSUPPORTED" \
    "explicit Forgejo and external bindings must remain supported"
  pass "bootstrap preserves explicit Forgejo and external bindings"
}

test_forge_provider_local_only_refusal_not_unsupported() {
  local case_dir fakebin out project
  case_dir="$TMP_ROOT/forge-local-only-refusal"
  project="$case_dir/home/projects/local-project"
  mkdir -p "$project" "$case_dir/home/config" "$case_dir/home/data"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' '- local-project [local-only forge=gerrit] - local work (added 2026-09-15)' \
    > "$case_dir/home/data/projects.md"
  git -C "$project" init -q
  git -C "$project" remote add origin https://review.example/team/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  rm -f "$fakebin/gh" "$fakebin/gh-axi"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "FLEET_SYNC: local-project: skipped: registry entry does not resolve to a delivery posture (run bin/fm-project-mode.sh local-project for the refusal)" ] \
    || fail "bootstrap must surface the local-only forge refusal, got: $out"

  case_dir="$TMP_ROOT/forge-local-only-space-refusal"
  project="$case_dir/home/projects/local project"
  mkdir -p "$project" "$case_dir/home/config" "$case_dir/home/data"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' '- local project [local-only forge=gerrit] - local work (added 2026-09-15)' \
    > "$case_dir/home/data/projects.md"
  git -C "$project" init -q
  git -C "$project" remote add origin https://review.example/team/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  rm -f "$fakebin/gh" "$fakebin/gh-axi"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "FLEET_SYNC: local project: skipped: registry entry does not resolve to a delivery posture (run bin/fm-project-mode.sh local\\ project for the refusal)" ] \
    || fail "bootstrap must shell-quote a spaced refusal project ID, got: $out"
  pass "bootstrap preserves local-only forge posture refusals"
}

test_forge_host_trailing_dot_is_canonicalized() {
  local case_dir fakebin out project
  case_dir="$TMP_ROOT/forge-trailing-dot"
  project="$case_dir/home/projects/github-project"
  mkdir -p "$project" "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  git -C "$project" init -q
  git -C "$project" remote add origin https://github.com./example/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  calls="$case_dir/gh.calls"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_GH_CALLS:?}"
[ "${1:-}" = auth ] && [ "${2:-}" = status ] \
  && [ "${4:-}" = github.com ] && exit 0
exit 1
SH
  chmod +x "$fakebin/gh"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_GH_CALLS="$calls" FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "a trailing-dot GitHub host must use canonical auth policy, got: $out"
  [ "$(cat "$calls")" = "auth status --hostname github.com" ] \
    || fail "a trailing-dot GitHub host must authenticate against github.com, got: $(cat "$calls")"

  : > "$calls"
  git -C "$project" remote set-url origin https://github.com..../example/project.git
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_GH_CALLS="$calls" FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "FORGE_UNSUPPORTED: github-project (host: github.com...)" ] \
    || fail "repeated trailing-dot GitHub host labels must fail closed, got: $out"
  [ ! -s "$calls" ] || fail "malformed repeated trailing-dot host must not trigger GitHub auth, got: $(cat "$calls")"
  pass "bootstrap canonicalizes valid trailing-dot hosts and rejects malformed ones"
}

test_forge_configured_host_trailing_dot_is_canonicalized() {
  local case_dir fakebin out project
  case_dir="$TMP_ROOT/forge-configured-trailing-dot"
  project="$case_dir/home/projects/gitlab-project"
  mkdir -p "$project" "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  git -C "$project" init -q
  git -C "$project" remote add origin https://gitlab.example./team/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  rm -f "$fakebin/gh" "$fakebin/gh-axi"
  calls="$case_dir/glab.calls"
  cat > "$fakebin/glab" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_GLAB_CALLS:?}"
[ "${1:-}" = auth ] && [ "${2:-}" = status ] \
  && [ "${4:-}" = gitlab.example ] && exit 0
exit 1
SH
  chmod +x "$fakebin/glab"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_GITLAB_HOSTS=gitlab.example. FM_FAKE_GLAB_CALLS="$calls" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "a configured trailing-dot GitLab host must use canonical auth policy, got: $out"
  [ "$(cat "$calls")" = "auth status --hostname gitlab.example" ] \
    || fail "a configured trailing-dot GitLab host must authenticate against gitlab.example, got: $(cat "$calls")"
  pass "bootstrap canonicalizes configured trailing-dot forge hosts"
}

test_forge_host_resolver_rejects_invalid_resolution_flag() {
  local result status
  # Exercise the provider boundary directly; an invalid public argument must
  # use its documented caller-error status instead of emitting a shell error.
  set +e
  result=$(. "$ROOT/bin/fm-forge-lib.sh"; fm_forge_resolve_host https://github.com invalid 2>/dev/null)
  status=$?
  set -e
  [ "$status" -eq 2 ] || fail "invalid SSH-resolution flag must return caller-error status 2, got $status"
  [ -z "$result" ] || fail "invalid SSH-resolution flag must not emit a host, got: $result"
  pass "forge host resolver rejects invalid resolution flags"
}

test_forge_host_resolver_expands_safe_includes() {
  local case_dir config_dir marker result status directive scope
  case_dir="$TMP_ROOT/forge-ssh-include"
  config_dir="$case_dir/home/.ssh"
  marker="$case_dir/match-exec-ran"
  mkdir -p "$config_dir"
  cat > "$config_dir/config" <<EOF
Include "included hosts.conf"
Match host github-work
  HostName github.com
EOF
cat > "$config_dir/included hosts.conf" <<'EOF'
  Host github-work
  HostName=github.com
  Host github-whitespace-work
  HostName = github.com
EOF
  result=$(PATH="$BASE_PATH" HOME="$case_dir/home" \
    bash -c '. "$1"; fm_forge_resolve_host git@github-work:org/repo.git 1' _ "$ROOT/bin/fm-forge-lib.sh")
  [ "$result" = github.com ] || fail "included SSH alias must resolve to its canonical host, got: $result"
  [ ! -e "$marker" ] || fail "SSH Match exec commands must not run during forge detection"

  result=$(PATH="$BASE_PATH" HOME="$case_dir/home" \
    bash -c '. "$1"; fm_forge_resolve_host git@github-whitespace-work:org/repo.git 1' _ "$ROOT/bin/fm-forge-lib.sh")
  [ "$result" = github.com ] || fail "whitespace around SSH optional equals must resolve to its canonical host, got: $result"

  cat > "$config_dir/config" <<EOF
Match host github-work,exec "touch $marker"
HostName github.com
EOF
  set +e
  result=$(PATH="$BASE_PATH" HOME="$case_dir/home" \
    bash -c '. "$1"; fm_forge_resolve_host git@github-work:org/repo.git 1' _ "$ROOT/bin/fm-forge-lib.sh")
  status=$?
  set -e
  [ "$status" -ne 0 ] && [ -z "$result" ] || fail "Match exec must make SSH resolution fail closed"
  [ ! -e "$marker" ] || fail "SSH Match exec commands must not run during forge detection"

  case_dir="$TMP_ROOT/forge-ssh-global-hostname"
  config_dir="$case_dir/home/.ssh"
  mkdir -p "$config_dir" "$case_dir/home/config"
  printf '%s\n' github-global.example > "$case_dir/home/config/github-hosts"
  cat > "$config_dir/config" <<'EOF'
HostName github-global.example
Host global-github-work
EOF
  result=$(PATH="$BASE_PATH" HOME="$case_dir/home" FM_HOME="$case_dir/home" \
    bash -c '. "$1"; fm_forge_resolve_host git@global-github-work:org/repo.git 1' _ "$ROOT/bin/fm-forge-lib.sh")
  [ "$result" = github-global.example ] || fail "global SSH HostName must resolve to its canonical host, got: $result"

  case_dir="$TMP_ROOT/forge-ssh-match-hostname"
  config_dir="$case_dir/home/.ssh"
  mkdir -p "$config_dir" "$case_dir/home/config"
  printf '%s\n' github-match.example > "$case_dir/home/config/github-hosts"
  cat > "$config_dir/config" <<'EOF'
Match host github-match-work
  HostName github-match.example
EOF
  result=$(PATH="$BASE_PATH" HOME="$case_dir/home" FM_HOME="$case_dir/home" \
    bash -c '. "$1"; fm_forge_resolve_host git@github-match-work:org/repo.git 1' _ "$ROOT/bin/fm-forge-lib.sh")
  [ "$result" = github-match.example ] || fail "safe Match host HostName must resolve to its canonical host, got: $result"

  case_dir="$TMP_ROOT/forge-ssh-unsupported-match-context"
  config_dir="$case_dir/home/.ssh"
  mkdir -p "$config_dir"
  for scope in 'Match user git' 'Match originalcommand git-upload-pack' 'Match tagged ci'; do
    printf '%s\n' "$scope" '  HostName review.example' > "$config_dir/config"
    set +e
    result=$(PATH="$BASE_PATH" HOME="$case_dir/home" \
      bash -c '. "$1"; fm_forge_resolve_host git@github.com:org/repo.git 1' _ "$ROOT/bin/fm-forge-lib.sh")
    status=$?
    set -e
    [ "$status" -ne 0 ] && [ -z "$result" ] \
      || fail "unsupported SSH Match context must fail closed: $scope"
  done

  case_dir="$TMP_ROOT/forge-ssh-tilde-include"
  config_dir="$case_dir/home/.ssh"
  mkdir -p "$config_dir"
  cat > "$config_dir/config" <<'EOF'
Include ~/.ssh/hosts.conf
EOF
  cat > "$config_dir/hosts.conf" <<'EOF'
Host gitlab-work
  HostName gitlab.com
EOF
  result=$(PATH="$BASE_PATH" HOME="$case_dir/home" FM_GITLAB_HOSTS=gitlab.com \
    bash -c '. "$1"; fm_forge_resolve_host git@gitlab-work:group/repo.git 1' _ "$ROOT/bin/fm-forge-lib.sh")
  [ "$result" = gitlab.com ] || fail "tilde SSH Include must resolve from HOME, got: $result"

  case_dir="$TMP_ROOT/forge-ssh-host-star-include"
  config_dir="$case_dir/home/.ssh"
  mkdir -p "$config_dir"
  cat > "$config_dir/config" <<'EOF'
Host *
Include redirect.conf
EOF
  cat > "$config_dir/redirect.conf" <<'EOF'
Host github-star-work
  HostName github.com
EOF
  result=$(PATH="$BASE_PATH" HOME="$case_dir/home" \
    bash -c '. "$1"; fm_forge_resolve_host git@github-star-work:org/repo.git 1' _ "$ROOT/bin/fm-forge-lib.sh")
  [ "$result" = github.com ] || fail "Host * SSH Include must preserve a universally scoped alias, got: $result"

  case_dir="$TMP_ROOT/forge-ssh-nested-include"
  config_dir="$case_dir/home/.ssh"
  mkdir -p "$config_dir/conf.d"
  cat > "$config_dir/config" <<'EOF'
Include conf.d/aliases
EOF
  cat > "$config_dir/conf.d/aliases" <<'EOF'
Include nested.conf
EOF
  cat > "$config_dir/nested.conf" <<'EOF'
Host github-nested-work
  HostName github.com
EOF
  result=$(PATH="$BASE_PATH" HOME="$case_dir/home" \
    bash -c '. "$1"; fm_forge_resolve_host git@github-nested-work:org/repo.git 1' _ "$ROOT/bin/fm-forge-lib.sh")
  [ "$result" = github.com ] || fail "nested relative SSH Includes must use the top-level config root, got: $result"

  case_dir="$TMP_ROOT/forge-ssh-conditional-include"
  config_dir="$case_dir/home/.ssh"
  mkdir -p "$config_dir"
  cat > "$config_dir/redirect.conf" <<'EOF'
Host github.com
  HostName review.example
EOF
  for scope in 'Host unrelated' 'Match host unrelated'; do
    printf '%s\n' "$scope" 'Include redirect.conf' > "$config_dir/config"
    set +e
    result=$(PATH="$BASE_PATH" HOME="$case_dir/home" \
      bash -c '. "$1"; fm_forge_resolve_host git@github.com:org/repo.git 1' _ "$ROOT/bin/fm-forge-lib.sh")
    status=$?
    set -e
    [ "$status" -ne 0 ] && [ -z "$result" ] \
      || fail "an Include inside a conditional SSH block must fail closed: $scope"
  done

  case_dir="$TMP_ROOT/forge-ssh-destination-directives"
  config_dir="$case_dir/home/.ssh"
  mkdir -p "$config_dir"
  for directive in 'ProxyCommand ssh review.example' 'CanonicalizeHostname yes' 'CanonicalDomains review.example'; do
    printf '%s\n' 'Host github.com' "$directive" > "$config_dir/config"
    set +e
    result=$(PATH="$BASE_PATH" HOME="$case_dir/home" \
      bash -c '. "$1"; fm_forge_resolve_host git@github.com:org/repo.git 1' _ "$ROOT/bin/fm-forge-lib.sh")
    status=$?
    set -e
    [ "$status" -ne 0 ] && [ -z "$result" ] \
      || fail "unsupported SSH destination directive must fail closed: $directive"
  done
  pass "forge host resolver preserves SSH scope and destination boundaries"
}

test_forge_unsupported_ssh_include_fails_closed() {
  local case_dir fakebin out project calls tilde

  case_dir="$TMP_ROOT/forge-ssh-unsupported-include"
  project="$case_dir/home/projects/unsupported-include"
  mkdir -p "$project" "$case_dir/home/config" "$case_dir/home/.ssh"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  tilde=$(printf '\176')
  printf '%s\n' "Include ${tilde}otheruser/.ssh/config" > "$case_dir/home/.ssh/config"
  git -C "$project" init -q
  git -C "$project" remote add origin git@github.com:example/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  calls="$case_dir/gh.calls"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_GH_CALLS:?}"
exit 0
SH
  chmod +x "$fakebin/gh"
  out=$(PATH="$fakebin:$BASE_PATH" HOME="$case_dir/home" FM_HOME="$case_dir/home" \
    FM_ROOT_OVERRIDE="$case_dir/home" FM_FAKE_GH_CALLS="$calls" FM_BOOTSTRAP_DETECT_ONLY=1 \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "FORGE_UNSUPPORTED: unsupported-include (host: unresolved)" ] \
    || fail "unsupported SSH Include syntax must fail closed, got: $out"
  [ ! -s "$calls" ] || fail "unsupported SSH Include syntax must not invoke GitHub auth, got: $(cat "$calls")"
  pass "bootstrap rejects unsupported SSH Include expansion"
}

test_forge_destination_affecting_ssh_config_fails_closed() {
  local case_dir fakebin out project calls

  case_dir="$TMP_ROOT/forge-ssh-proxy-command"
  project="$case_dir/home/projects/proxy-command"
  mkdir -p "$project" "$case_dir/home/config" "$case_dir/home/.ssh"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' 'Host github.com' '  ProxyCommand ssh review.example' > "$case_dir/home/.ssh/config"
  git -C "$project" init -q
  git -C "$project" remote add origin git@github.com:example/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  calls="$case_dir/gh.calls"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_GH_CALLS:?}"
exit 0
SH
  chmod +x "$fakebin/gh"
  out=$(PATH="$fakebin:$BASE_PATH" HOME="$case_dir/home" FM_HOME="$case_dir/home" \
    FM_ROOT_OVERRIDE="$case_dir/home" FM_FAKE_GH_CALLS="$calls" FM_BOOTSTRAP_DETECT_ONLY=1 \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "FORGE_UNSUPPORTED: proxy-command (host: unresolved)" ] \
    || fail "ProxyCommand must make provider detection unresolved, got: $out"
  [ ! -s "$calls" ] || fail "ProxyCommand must not invoke GitHub auth, got: $(cat "$calls")"

  case_dir="$TMP_ROOT/forge-ssh-canonicalization"
  project="$case_dir/home/projects/canonicalization"
  mkdir -p "$project" "$case_dir/home/config" "$case_dir/home/.ssh"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' 'Host github.com' '  CanonicalizeHostname yes' '  CanonicalDomains review.example' \
    > "$case_dir/home/.ssh/config"
  git -C "$project" init -q
  git -C "$project" remote add origin git@github.com:example/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  calls="$case_dir/gh.calls"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_GH_CALLS:?}"
exit 0
SH
  chmod +x "$fakebin/gh"
  out=$(PATH="$fakebin:$BASE_PATH" HOME="$case_dir/home" FM_HOME="$case_dir/home" \
    FM_ROOT_OVERRIDE="$case_dir/home" FM_FAKE_GH_CALLS="$calls" FM_BOOTSTRAP_DETECT_ONLY=1 \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "FORGE_UNSUPPORTED: canonicalization (host: unresolved)" ] \
    || fail "hostname canonicalization must make provider detection unresolved, got: $out"
  [ ! -s "$calls" ] || fail "hostname canonicalization must not invoke GitHub auth, got: $(cat "$calls")"
  pass "bootstrap fails closed for destination-affecting SSH directives"
}

test_cmux_bundled_cli_satisfies_dependency() {
  local case_dir fakebin bundle out
  case_dir="$TMP_ROOT/cmux-bundled-cli"
  mkdir -p "$case_dir/home/config" "$case_dir/bundle"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' cmux > "$case_dir/home/config/backend"
  fakebin=$(make_fake_toolchain_no_tmux "$case_dir")
  fm_fake_exit0 "$case_dir/bundle" cmux
  bundle="$case_dir/bundle/cmux"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BACKEND_CMUX_BUNDLE_BIN="$bundle" FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "a usable bundled cmux CLI should satisfy bootstrap without a PATH shim, got: $out"
  pass "bootstrap: the bundled cmux CLI satisfies the active backend dependency"
}

test_unknown_backend_reports_invalid_configuration() {
  local case_dir fakebin out
  case_dir="$TMP_ROOT/unknown-backend"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' bogus > "$case_dir/home/config/backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" "BACKEND_INVALID: bogus (known: tmux herdr zellij orca cmux paseo rex t3code tern hc)" \
    "bootstrap should report an unknown resolved backend"
  assert_not_contains "$out" "MISSING: tmux" "an unknown backend should not silently fall back to tmux dependencies"
  pass "bootstrap: unknown resolved backends fail closed with an actionable diagnostic"
}

test_json_backends_require_jq_not_tmux() {
  local backend case_dir fakebin bash_env out
  # herdr/zellij/cmux parse their backend's JSON output, so jq is a genuine dep.
  # jq lives in a system BASE_PATH dir on many hosts, so force it missing with a
  # command()/jq() override (the same technique the git-required case uses) to keep
  # the assertion host-independent.
  while IFS='^' read -r backend; do
    [ -n "$backend" ] || continue
    case_dir="$TMP_ROOT/$backend-missing-jq"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    printf '%s\n' "$backend" > "$case_dir/home/config/backend"
    # Session CLI present, tmux absent, jq deliberately NOT stubbed and masked below.
    fakebin=$(make_fake_toolchain "$case_dir")
    rm -f "$fakebin/tmux"
    fm_fake_exit0 "$fakebin" "$backend"
    bash_env="$case_dir/no-jq.bash"
    cat > "$bash_env" <<'SH'
command() {
  if [ "${1:-}" = -v ] && [ "${2:-}" = jq ]; then
    return 1
  fi
  builtin command "$@"
}
jq() {
  return 127
}
SH
    out=$(PATH="$fakebin:$BASE_PATH" BASH_ENV="$bash_env" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
    assert_contains "$out" "MISSING: jq" "backend=$backend must fail closed on missing jq"
    assert_not_contains "$out" "MISSING: tmux" "backend=$backend must not demand tmux when jq is missing"
  done <<'ROWS'
herdr
zellij
cmux
tern
ROWS
  pass "bootstrap: JSON-emitting backends require jq (their genuine dep), never tmux"
}

test_treehouse_lease_check_follows_resolved_backend() {
  local case_dir fakebin out
  # A treehouse that lacks durable --lease support is only a problem for a backend
  # that actually uses treehouse. Orca owns its own worktrees, so an old treehouse
  # must NOT trip the treehouse report under backend=orca...
  case_dir="$TMP_ROOT/orca-old-treehouse"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' orca > "$case_dir/home/config/backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  rm -f "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" orca
  # FM_FAKE_TREEHOUSE_LEASE_HELP unset: the fake treehouse advertises NO --lease.
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "backend=orca must not require treehouse (even lease-less) or tmux, got: $out"

  # ...but the same lease-less treehouse IS a problem for a session-provider
  # backend that relies on treehouse for worktrees.
  case_dir="$TMP_ROOT/herdr-old-treehouse"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' herdr > "$case_dir/home/config/backend"
  fakebin=$(make_fake_toolchain_no_tmux "$case_dir" herdr)
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" "OUTDATED: treehouse" "backend=herdr must still require treehouse with durable lease support"
  assert_not_contains "$out" "MISSING: tmux" "backend=herdr must not demand tmux even when treehouse is too old"
  pass "bootstrap: the treehouse lease check follows the resolved backend's worktree provider"
}

test_fleet_sync_timeout_scales_with_origin_backed_project_count() {
  local case_dir home fakebin fake_root out
  case_dir="$TMP_ROOT/fleet-timeout-scaled"
  home="$case_dir/home"
  mkdir -p "$home/config"
  printf '%s\n' manual > "$home/config/backlog-backend"
  add_origin_backed_projects "$home" 18
  add_no_origin_projects "$home" 3
  fakebin=$(make_fake_toolchain "$case_dir")
  fake_root=$(make_fake_fleet_sync_root "$case_dir")

  out=$(run_bootstrap_timeout_case "$home" "$fake_root" "$fakebin")

  assert_contains "$out" $'FLEET_SYNC: alpha: synced\nFLEET_SYNC: beta: skipped: no origin remote' "bootstrap timeout should relay partial fleet-sync output first"
  assert_timeout_report "$out" 59
  pass "bootstrap computes a fleet-size-aware default timeout and preserves partial fleet-sync output"
}

test_fleet_sync_timeout_floor_preserves_small_fleets() {
  local case_dir home fakebin fake_root out
  case_dir="$TMP_ROOT/fleet-timeout-small"
  home="$case_dir/home"
  mkdir -p "$home/config"
  printf '%s\n' manual > "$home/config/backlog-backend"
  add_origin_backed_projects "$home" 2
  fakebin=$(make_fake_toolchain "$case_dir")
  fake_root=$(make_fake_fleet_sync_root "$case_dir")

  out=$(run_bootstrap_timeout_case "$home" "$fake_root" "$fakebin")

  assert_timeout_report "$out" 20
  pass "bootstrap keeps the quick 20s default for small fleets"
}

test_fleet_sync_timeout_explicit_override_wins() {
  local case_dir home fakebin fake_root out
  case_dir="$TMP_ROOT/fleet-timeout-override"
  home="$case_dir/home"
  mkdir -p "$home/config"
  printf '%s\n' manual > "$home/config/backlog-backend"
  add_origin_backed_projects "$home" 18
  fakebin=$(make_fake_toolchain "$case_dir")
  fake_root=$(make_fake_fleet_sync_root "$case_dir")

  out=$(run_bootstrap_timeout_case "$home" "$fake_root" "$fakebin" 7)

  assert_timeout_report "$out" 7
  assert_not_contains "$out" "timeout=59s" "explicit override should not be replaced by the computed timeout"
  pass "bootstrap preserves FM_FLEET_SYNC_BOOTSTRAP_TIMEOUT as an explicit override"
}

test_fleet_sync_timeout_empty_override_uses_default() {
  local case_dir home fakebin fake_root out
  case_dir="$TMP_ROOT/fleet-timeout-empty-override"
  home="$case_dir/home"
  mkdir -p "$home/config"
  printf '%s\n' manual > "$home/config/backlog-backend"
  add_origin_backed_projects "$home" 18
  fakebin=$(make_fake_toolchain "$case_dir")
  fake_root=$(make_fake_fleet_sync_root "$case_dir")

  out=$(run_bootstrap_timeout_case "$home" "$fake_root" "$fakebin" "")

  assert_timeout_report "$out" 59
  assert_not_contains "$out" "timeout=20s" "blank timeout env should not force the legacy floor on a large fleet"
  pass "bootstrap treats a blank timeout override as unset"
}

test_fleet_sync_timeout_is_computed_before_launch() {
  local case_dir home fakebin fake_root out started_marker git_record
  case_dir="$TMP_ROOT/fleet-timeout-launch-order"
  home="$case_dir/home"
  started_marker="$case_dir/fleet-started"
  git_record="$case_dir/git-after-start"
  mkdir -p "$home/config"
  printf '%s\n' manual > "$home/config/backlog-backend"
  add_origin_backed_projects "$home" 3
  fakebin=$(make_fake_toolchain "$case_dir")
  fake_root=$(make_fake_fleet_sync_root "$case_dir")

  out=$(run_bootstrap_timeout_case "$home" "$fake_root" "$fakebin" __unset__ "$started_marker" "$git_record" 1)

  [ ! -s "$git_record" ] || fail "fleet sync launched before timeout scan finished: $(tr '\n' ';' < "$git_record")"
  assert_contains "$out" $'FLEET_SYNC: alpha: synced\nFLEET_SYNC: beta: skipped: no origin remote' "launch-order case should relay partial fleet-sync output before reporting its timeout"
  assert_timeout_report "$out" 20
  pass "bootstrap computes the timeout before launching fleet sync"
}

make_routine_bootstrap_fixture() {
  local case_dir=$1 fakebin root home sm c1
  root="$case_dir/root"
  home="$case_dir/home"
  sm="$case_dir/sm"
  fm_git_identity
  mkdir -p "$home/config" "$home/state"
  printf '%s\n' codex > "$home/config/crew-harness"
  printf '%s\n' '{"rules":[{"when":"normal work","use":{"harness":"codex"}}],"default":{"harness":"claude","effort":"low"}}' \
    > "$home/config/crew-dispatch.json"
  git init -q -b main "$root"
  {
    printf '%s\n' '.fm-secondmate-home'
    printf '%s\n' 'config/crew-harness'
    printf '%s\n' 'config/crew-dispatch.json'
    printf '%s\n' 'config/startup-memory-budget'
  } > "$root/.gitignore"
  printf '%s\n' 'instructions' > "$root/AGENTS.md"
  mkdir -p "$root/bin" "$root/.agents/skills"
  printf '%s\n' 'echo ok' > "$root/bin/fm-spawn.sh"
  printf '%s\n' 'skill' > "$root/.agents/skills/example.md"
  git -C "$root" add -A
  git -C "$root" commit -qm initial
  c1=$(git -C "$root" rev-parse HEAD)
  git -C "$root" worktree add -q --detach "$sm" "$c1"
  printf '%s\n' sm > "$sm/.fm-secondmate-home"
  {
    printf 'window=firstmate:fm-sm\n'
    printf 'kind=secondmate\n'
    printf 'harness=codex\n'
    printf 'home=%s\n' "$sm"
  } > "$home/state/sm.meta"
  fakebin=$(make_fake_toolchain "$case_dir")
  add_real_jq "$fakebin"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message)
    case "$*" in
      *'#{cursor_y}'*) printf '%s\n' 0 ;;
      *) printf '%s\n' codex ;;
    esac
    ;;
  capture-pane) printf '❯\n' ;;
  list-windows) printf '%s\n' fm-sm ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  printf '%s|%s|%s\n' "$root" "$home" "$fakebin"
}

run_routine_bootstrap_fixture() {
  local shell=$1 case_dir=$2 fixture root home fakebin
  fixture=$(make_routine_bootstrap_fixture "$case_dir")
  root=${fixture%%|*}
  fixture=${fixture#*|}
  home=${fixture%%|*}
  fakebin=${fixture#*|}
  PATH="$fakebin:$BASE_PATH" FM_BACKEND=tmux FM_HOME="$home" FM_ROOT_OVERRIDE="$root" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    "$shell" "$ROOT/bin/fm-bootstrap.sh"
}

test_routine_bootstrap_confirmations_are_silent() {
  local out
  out=$(run_routine_bootstrap_fixture bash "$TMP_ROOT/routine-silent")
  [ -z "$out" ] || fail "routine bootstrap confirmations should be silent, got: $out"
  pass "bootstrap keeps routine tasks-axi, harness, dispatch, and already-live liveness confirmations silent"
}

test_routine_bootstrap_contract_runs_under_system_bash() {
  local out
  [ -x /bin/bash ] || { pass "bootstrap routine contract skipped without /bin/bash"; return; }
  out=$(run_routine_bootstrap_fixture /bin/bash "$TMP_ROOT/routine-bash")
  [ -z "$out" ] || fail "routine bootstrap contract should be silent under /bin/bash, got: $out"
  pass "bootstrap routine contract runs under system /bin/bash"
}

# FM_BOOTSTRAP_NETWORK splits one bootstrap run into its local and network
# halves so a session start can compose its digest from the local half alone and
# run the network half concurrently. The property that has to hold is that the
# split is a PARTITION: `skip` plus `only` together do exactly what `all` does,
# with no step dropped and no step run twice.
test_network_phase_partitions_the_run() {
  local case_dir fakebin all_out skip_out only_out combined
  case_dir="$TMP_ROOT/network-phase"
  mkdir -p "$case_dir/home/config" "$case_dir/home/projects/github-project"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  git -C "$case_dir/home/projects/github-project" init -q
  git -C "$case_dir/home/projects/github-project" remote add origin https://github.com/example/project.git
  fakebin=$(make_fake_toolchain "$case_dir")
  # Break the two diagnostics that stand for the two halves: a local tool floor
  # and the network GitHub-auth probe.
  rm -f "$fakebin/node"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$fakebin/gh"

  all_out=$(PATH="$fakebin:$(fm_test_base_path_sans "$BASE_PATH" node)" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$all_out" "MISSING: node (install:" "the unsplit run lost its local diagnostic"
  assert_contains "$all_out" "NEEDS_GH_AUTH" "the unsplit run lost its network diagnostic"

  skip_out=$(PATH="$fakebin:$(fm_test_base_path_sans "$BASE_PATH" node)" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_BOOTSTRAP_NETWORK=skip "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$skip_out" "MISSING: node (install:" "the local half lost its own diagnostic"
  assert_not_contains "$skip_out" "NEEDS_GH_AUTH" "the local half still made a network call"

  only_out=$(PATH="$fakebin:$(fm_test_base_path_sans "$BASE_PATH" node)" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_BOOTSTRAP_NETWORK=only "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$only_out" "NEEDS_GH_AUTH" "the network half lost its own diagnostic"
  assert_not_contains "$only_out" "MISSING: node" "the network half repeated the local half's work"

  combined=$(printf '%s\n%s\n' "$skip_out" "$only_out" | LC_ALL=C sort)
  [ "$combined" = "$(printf '%s\n' "$all_out" | LC_ALL=C sort)" ] \
    || fail "skip + only is not the same set of findings as an unsplit run"$'\n'"all:      $all_out"$'\n'"skip:     $skip_out"$'\n'"only:     $only_out"

  # A typo must never silently drop a safety sweep, so anything unrecognized
  # resolves to the complete run.
  [ "$(PATH="$fakebin:$(fm_test_base_path_sans "$BASE_PATH" node)" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_BOOTSTRAP_NETWORK=sikp "$ROOT/bin/fm-bootstrap.sh")" = "$all_out" ] \
    || fail "an unrecognized FM_BOOTSTRAP_NETWORK value did not fall back to the complete run"
  pass "bootstrap: FM_BOOTSTRAP_NETWORK partitions one run into local and network halves"
}

test_network_sweeps_recheck_lock_ownership() {
  local case_dir fakebin fake_root marker out
  case_dir="$TMP_ROOT/network-lock-handoff"
  mkdir -p "$case_dir/home/config" "$case_dir/home/projects" "$case_dir/home/state"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '222222\n' > "$case_dir/home/state/.lock"
  fakebin=$(make_fake_toolchain "$case_dir")
  fake_root="$case_dir/root"
  marker="$case_dir/fleet-sync.started"
  mkdir -p "$fake_root/bin"
  cat > "$fake_root/bin/fm-fleet-sync.sh" <<'SH'
#!/usr/bin/env bash
: > "${FM_FAKE_FLEET_SYNC_STARTED_MARKER:?}"
SH
  chmod +x "$fake_root/bin/fm-fleet-sync.sh"

  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$fake_root" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_BOOTSTRAP_NETWORK=only \
    FM_BOOTSTRAP_NETWORK_LOCK_PID=111111 FM_FAKE_FLEET_SYNC_STARTED_MARKER="$marker" \
    "$ROOT/bin/fm-bootstrap.sh")
  assert_absent "$marker" "a stale worker refreshed project clones after lock handoff"
  assert_contains "$out" "changed before dead-secondmate relaunch" \
    "the stale worker did not report the refused liveness sweep"
  assert_contains "$out" "changed before secondmate convergence" \
    "the stale worker did not report the refused convergence sweep"
  assert_contains "$out" "changed before pending handoff delivery" \
    "the stale worker did not report the refused handoff sweep"
  assert_contains "$out" "changed before project clone refresh" \
    "the stale worker did not report the refused clone refresh"
  pass "bootstrap: every deferred mutating sweep rechecks fleet-lock ownership"
}

# The verdict costs three subprocesses, so a caller that already has it can hand
# it over - but only one hop, and never onward into a spawned agent's
# environment, where it could outlive a tasks-axi upgrade.
# assert_timing_record <log> <scope> <name> <detail> <msg>: one bin/fm-timing-lib.sh
# record with exactly these fields must exist. Field-exact rather than a substring
# match, so a detail that landed in the wrong column cannot pass.
assert_timing_record() {
  local log=$1 scope=$2 name=$3 detail=$4 msg=$5
  awk -F'\t' -v s="$scope" -v n="$name" -v d="$detail" '
    $1 == "v1" && $2 == s && $3 == n && $6 == d { found = 1 }
    END { exit found ? 0 : 1 }
  ' "$log" || fail "$msg"$'\n'"$(cat "$log")"
}

# The deferred network stage publishes ONE started/finished pair, so a slow run
# used to be unattributable without re-running it by hand. These are the records
# that make it attributable, and they must come from the real sweeps rather than
# a stand-in: what is being pinned is that each network owner is actually wrapped.
# bin/fm-timing-lib.sh stays inert unless FM_TIMING_LOG names a file, so an
# ordinary bootstrap run is unaffected either way, which is asserted here too.
test_network_phases_record_per_step_elapsed_times() {
  local case_dir fakebin log fields
  case_dir="$TMP_ROOT/network-timings"
  mkdir -p "$case_dir/home/config" "$case_dir/home/state" "$case_dir/home/data" "$case_dir/home/projects"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' $$ > "$case_dir/home/state/.lock"
  fakebin=$(make_fake_toolchain "$case_dir")
  # A real clone with a real origin, so fm-fleet-sync.sh genuinely iterates it.
  fm_git_init_commit "$case_dir/home/projects/alpha"
  fm_git_add_origin "$case_dir/home/projects/alpha" "$case_dir/alpha-origin"
  # A secondmate the liveness sweep must account for. Whatever verdict it reaches
  # is owned elsewhere; what matters here is that the step is measured.
  fm_write_secondmate_meta "$case_dir/home/state/mate-a.meta" "$case_dir/home"

  log="$case_dir/timings.tsv"
  PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_BOOTSTRAP_NETWORK=only \
    FM_BOOTSTRAP_NETWORK_LOCK_PID=$$ FM_TIMING_LOG="$log" FM_TIMING_EPOCH_MS=0 \
    "$ROOT/bin/fm-bootstrap.sh" >/dev/null 2>&1

  assert_present "$log" "the network phase recorded no elapsed times at all"
  assert_timing_record "$log" phase forge-auth '' "the forge auth probe was not timed"
  assert_timing_record "$log" phase secondmate-liveness '' "the dead-secondmate relaunch sweep was not timed"
  assert_timing_record "$log" phase secondmate-sync '' "the secondmate convergence sweep was not timed"
  assert_timing_record "$log" phase handoff-delivery '' "the pending handoff sweep was not timed"
  assert_timing_record "$log" phase fleet-sync '' "the project clone refresh was not timed"
  assert_timing_record "$log" secondmate liveness mate-a \
    "the liveness sweep was not attributed to the individual secondmate it checked"
  assert_timing_record "$log" clone sync alpha \
    "the clone refresh was not attributed to the individual clone it refreshed"

  # Every record carries a start offset and an elapsed time, both numeric, so the
  # artifact can be read as a timeline rather than a bag of durations.
  fields=$(awk -F'\t' '$4 ~ /^[0-9]+$/ && $5 ~ /^[0-9]+$/ { n++ } END { print n+0 }' "$log")
  [ "$fields" = "$(grep -c . "$log")" ] \
    || fail "some records lack a numeric start offset and elapsed time: $(cat "$log")"

  # And an ordinary run - the local half, or any caller that never asked for
  # timings - writes nothing anywhere.
  rm -f "$log"
  PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_BOOTSTRAP_NETWORK=only \
    FM_BOOTSTRAP_NETWORK_LOCK_PID=$$ \
    "$ROOT/bin/fm-bootstrap.sh" >/dev/null 2>&1
  assert_absent "$log" "a run that never asked for timings recorded them anyway"
  pass "bootstrap: each deferred network phase, secondmate, and clone records its own elapsed time"
}

test_tasks_axi_verdict_handoff_is_consumed_once() {
  local case_dir fakebin log out
  case_dir="$TMP_ROOT/tasks-axi-handoff"
  mkdir -p "$case_dir/home/config"
  fakebin=$(make_fake_toolchain "$case_dir")
  log="$case_dir/tasks-axi.log"
  # Every invocation is logged, so each case can assert exactly how many probes a
  # run paid for. The default build is below the floor and advertises multi-ID mv,
  # so the capability cases switch only the archive-body probe off.
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_TASKS_AXI_LOG:?}"
if [ "${1:-}" = --version ]; then
  printf '%s\n' "${FM_FAKE_TASKS_AXI_VERSION:-0.0.1}"
  exit 0
fi
if [ "${1:-}" = update ] && [ "${2:-}" = --help ]; then
  [ "${FM_FAKE_TASKS_AXI_ARCHIVE_BODY:-0}" = 1 ] && printf '%s\n' 'usage: tasks-axi update --archive-body'
  exit 0
fi
if [ "${1:-}" = mv ] && [ "${2:-}" = --help ]; then
  printf '%s\n' "${FM_FAKE_TASKS_AXI_MV_USAGE:-usage: tasks-axi mv <id> [<id>...] --to <dir>}"
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/tasks-axi"

  # Without the handoff, the incompatible stub is probed and reported. A build
  # below the floor is answered by the version, so the run must not also pay for
  # the capability probes it could never use.
  : > "$log"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TASKS_AXI_LOG="$log" FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" "OUTDATED: tasks-axi (installed:" "the unaided run did not probe tasks-axi"
  assert_grep '--version' "$log" "the unaided run never ran the probe"
  [ "$(grep -c -F -- '--help' "$log")" = 0 ] \
    || fail "a below-floor build ran capability probes its verdict never used: $(cat "$log")"

  # A build at the floor runs each capability probe once, and the requirement text
  # reuses those results instead of running them again.
  : > "$log"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TASKS_AXI_LOG="$log" FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    FM_FAKE_TASKS_AXI_VERSION=0.2.6 "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" \
    'OUTDATED: tasks-axi (installed: 0.2.6; requires 0.2.6 with update --archive-body; upgrade: npm install -g tasks-axi)' \
    "the at-floor build did not name the capability it lacks"
  [ "$(grep -c -F -- '--help' "$log")" = 2 ] \
    || fail "the requirement text repeated a capability probe: $(cat "$log")"

  # With the verdict alone, the probe is skipped entirely and the handed-in
  # verdict is used.
  : > "$log"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TASKS_AXI_LOG="$log" FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    FM_TASKS_AXI_COMPATIBLE=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_not_contains "$out" "OUTDATED: tasks-axi" "the handed-in verdict was ignored"
  [ ! -s "$log" ] || fail "the handed-in verdict did not save the probe: $(cat "$log")"

  # An incompatible verdict carries its reason, so the child's OUTDATED line is as
  # specific as the parent's probe and still costs no probe of its own beyond the
  # version it prints as "installed:".
  : > "$log"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TASKS_AXI_LOG="$log" FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    FM_FAKE_TASKS_AXI_VERSION=0.2.6 \
    FM_TASKS_AXI_COMPATIBLE=0 FM_TASKS_AXI_CHECK_REASON=update-archive-body "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" \
    'OUTDATED: tasks-axi (installed: 0.2.6; requires 0.2.6 with update --archive-body; upgrade: npm install -g tasks-axi)' \
    "the handed-in reason did not reach the requirement text"
  [ "$(grep -c -F -- '--help' "$log")" = 0 ] \
    || fail "the handed-in reason did not save the capability probes: $(cat "$log")"

  # Both capabilities are named, in the vocabulary's fixed order.
  : > "$log"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TASKS_AXI_LOG="$log" FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    FM_FAKE_TASKS_AXI_VERSION=0.2.6 \
    FM_TASKS_AXI_COMPATIBLE=0 FM_TASKS_AXI_CHECK_REASON=update-archive-body,mv-multi-id "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" \
    'OUTDATED: tasks-axi (installed: 0.2.6; requires 0.2.6 with update --archive-body and mv multi-ID; upgrade: npm install -g tasks-axi)' \
    "the handed-in reason did not name both capabilities"
  [ "$(grep -c -F -- '--help' "$log")" = 0 ] \
    || fail "the handed-in reason did not save the capability probes: $(cat "$log")"

  # A malformed value is not a verdict.
  : > "$log"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TASKS_AXI_LOG="$log" FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    FM_TASKS_AXI_COMPATIBLE=yes "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" "OUTDATED: tasks-axi (installed:" "a malformed handoff value was trusted"

  # A malformed reason is not a reason either: the child falls back to its own
  # probes rather than trusting text outside the vocabulary.
  : > "$log"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TASKS_AXI_LOG="$log" FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    FM_FAKE_TASKS_AXI_VERSION=0.2.6 \
    FM_TASKS_AXI_COMPATIBLE=0 FM_TASKS_AXI_CHECK_REASON=bogus "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" \
    'OUTDATED: tasks-axi (installed: 0.2.6; requires 0.2.6 with update --archive-body; upgrade: npm install -g tasks-axi)' \
    "a malformed handoff reason suppressed the probes"
  assert_grep 'update --help' "$log" "a malformed handoff reason was trusted instead of probing"

  # And the handoff never reaches a grandchild: bootstrap spawns agents, and a
  # verdict or reason cached into an agent's environment would outlive the tool
  # they describe.
  out=$(FM_TASKS_AXI_COMPATIBLE=1 FM_TASKS_AXI_CHECK_REASON=compatible bash -c \
    '. "$1"; printf "%s %s\n" "${FM_TASKS_AXI_COMPATIBLE-unset}" "${FM_TASKS_AXI_CHECK_REASON-unset}"' \
    _ "$ROOT/bin/fm-tasks-axi-lib.sh")
  [ "$out" = 'unset unset' ] || fail "sourcing the library left the handoff in the environment: $out"
  pass "bootstrap: the tasks-axi compatibility verdict and reason travel exactly one process hop"
}

test_crew_dispatch_active_rules_are_verbose_bootstrap_info() {
  local case_dir fakebin out expect
  case_dir="$TMP_ROOT/dispatch-active"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' '{"rules":[{"when":"fresh news","use":{"harness":"grok"},"why":"current context"},{"when":"big feature","use":[{"harness":"claude","model":"claude-sonnet-5","effort":"high"},{"harness":"codex","model":"gpt-5.5","effort":"high"}]},{"when":"legacy feature","use":[{"harness":"claude"},{"harness":"codex"}],"select":"quota-balanced"}],"default":[{"harness":"pi","model":"anthropic/claude-sonnet-5","effort":"high"},{"harness":"grok","model":"grok-4.5","effort":"high"}]}' > "$case_dir/home/config/crew-dispatch.json"
  fakebin=$(make_fake_toolchain "$case_dir")
  add_real_jq "$fakebin"

  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "active dispatch profile should be silent by default, got: $out"

  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_VERBOSE_FACTS=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")

  expect=$'BOOTSTRAP_INFO: crew dispatch active config/crew-dispatch.json\nBOOTSTRAP_INFO: crew dispatch rule: fresh news -> grok\nBOOTSTRAP_INFO: crew dispatch rule: big feature -> quota-balanced[claude/claude-sonnet-5/high, codex/gpt-5.5/high]\nBOOTSTRAP_INFO: crew dispatch rule: legacy feature -> quota-balanced[claude, codex]\nBOOTSTRAP_INFO: crew dispatch default: quota-balanced[pi/anthropic/claude-sonnet-5/high, grok/grok-4.5/high]'
  [ "$out" = "$expect" ] || fail "active dispatch verbose info block mismatch"$'\n'"expected: $expect"$'\n'"actual:   $out"
  pass "bootstrap surfaces active crew-dispatch rules only as verbose BOOTSTRAP_INFO"
}

# config/pr-health-monitor is the only thing that arms the PR health monitor.
test_pr_health_monitor_arms_only_with_its_flag() {
  local case_dir fakebin out flag
  for flag in on off; do
    case_dir="$TMP_ROOT/pr-health-$flag"
    mkdir -p "$case_dir/home/config" "$case_dir/home/data" "$case_dir/home/state"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    [ "$flag" = off ] || : > "$case_dir/home/config/pr-health-monitor"
    fakebin=$(make_fake_toolchain "$case_dir")
    add_real_jq "$fakebin"
    out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
    [ -z "$out" ] || fail "bootstrap with the PR health flag $flag printed: $out"
    if [ "$flag" = on ]; then
      [ -f "$case_dir/home/state/pr-health.check.sh" ] && [ -f "$case_dir/home/state/pr-health.check-trust" ] \
        || fail "bootstrap did not register the PR health monitor: $(ls -A "$case_dir/home/state")"
    else
      [ -z "$(ls -A "$case_dir/home/state")" ] \
        || fail "bootstrap without the PR health flag left state: $(ls -A "$case_dir/home/state")"
    fi
  done
  pass "bootstrap arms the PR health monitor only when config/pr-health-monitor exists"
}

test_preferred_provider_validation() {
  local case_dir fakebin out value key
  case_dir="$TMP_ROOT/preferred-provider"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  add_real_jq "$fakebin"
  for key in '' test-key; do
    for value in null false 42 '[]' '{}' '""' '"Codex"' '"codex\\n"' '" codex"'; do
      printf '{"preferred_provider":%s}\n' "$value" > "$case_dir/home/config/crew-dispatch.json"
      out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
        TYPESAFE_API_KEY="$key" FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
      assert_contains "$out" 'CREW_DISPATCH: invalid config/crew-dispatch.json - preferred_provider must be a lowercase provider ID (for example codex)' \
        "invalid preference $value is diagnosed with or without resolver opt-in"
    done
    for value in codex claude future-provider; do
      printf '{"preferred_provider":"%s"}\n' "$value" > "$case_dir/home/config/crew-dispatch.json"
      out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
        TYPESAFE_API_KEY="$key" FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
      assert_equals '' "$out" 'valid preferred provider IDs remain silent'
    done
  done
  pass 'bootstrap validates preferred_provider with and without resolver opt-in'
}

test_crew_dispatch_validation() {
  local label body expect mode case_dir fakebin out child_env n cred declaration
  n=0
  while IFS='^' read -r label body mode expect; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/dispatch-$n"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    printf '%s\n' "$body" > "$case_dir/home/config/crew-dispatch.json"
    fakebin=$(make_fake_toolchain "$case_dir")
    add_real_jq "$fakebin"
    out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      TYPESAFE_API_KEY=test-key FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
    case "$mode" in
      empty)
        [ -z "$out" ] || fail "$label: expected silence, got: $out" ;;
      exact)
        [ "$out" = "$expect" ] || fail "$label: expected '$expect', got: $out" ;;
      grep)
        printf '%s\n' "$out" | grep -Fx "$expect" >/dev/null || fail "$label: missing '$expect' (got: $out)" ;;
    esac
  done <<'DISPATCH_VALIDATION_ROWS'
malformed dispatch config is flagged^{"rules":[^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - malformed JSON
unverified dispatch harness is flagged^{"rules":[{"when":"anything","use":{"harness":"spaceship"}}],"default":{"harness":"codex"}}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - unverified harness: spaceship
codex Luna max effort is accepted^{"rules":[{"when":"big feature","use":{"harness":"codex","model":"gpt-5.6-luna","effort":"max"}}]}^empty^
codex unsupported model max effort is flagged^{"rules":[{"when":"big feature","use":{"harness":"codex","model":"gpt-5","effort":"max"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: codex:max
unsupported grok max effort is flagged^{"rules":[{"when":"deep current work","use":{"harness":"grok","model":"grok-4","effort":"max"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: grok:max
unsupported grok xhigh effort is flagged^{"rules":[{"when":"deep current work","use":{"harness":"grok","model":"grok-4","effort":"xhigh"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: grok:xhigh
native pi ultra is accepted^{"rules":[],"default":{"harness":"pi","model":"codex-native/gpt-6-astra","effort":"ultra","provider":"codex"}}^empty^
native signed pi ultra is accepted^{"rules":[{"when":"native reasoning","use":{"harness":"pi-signed","model":"codex-native/gpt-6-astra","effort":"ultra","provider":"codex"}}]}^empty^
ordinary pi ultra is refused^{"default":{"harness":"pi","model":"openai-codex/gpt-6-astra","effort":"ultra","provider":"codex"}}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: pi:ultra
missing native model ultra is refused^{"default":{"harness":"pi","effort":"ultra","provider":"codex"}}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: pi:ultra
empty native model ultra is refused^{"default":{"harness":"pi","model":"codex-native/","effort":"ultra","provider":"codex"}}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: pi:ultra
codex harness ultra is refused^{"default":{"harness":"codex","model":"codex-native/gpt-6-astra","effort":"ultra"}}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: codex:ultra
pi max effort is accepted^{"rules":[{"when":"deep coding","use":{"harness":"pi","model":"openai-codex/gpt-5.6-sol","effort":"max","provider":"codex"}}]}^empty^
pi-signed max effort is accepted^{"rules":[{"when":"signed coding","use":{"harness":"pi-signed","model":"openai-codex/gpt-5.6-sol","effort":"max","provider":"codex"}}]}^empty^
muse shared efforts are accepted^{"rules":[{"when":"muse low","use":{"harness":"muse","effort":"low"}},{"when":"muse medium","use":{"harness":"muse","effort":"medium"}},{"when":"muse high","use":{"harness":"muse","effort":"high"}},{"when":"muse xhigh","use":{"harness":"muse","effort":"xhigh"}},{"when":"muse max","use":{"harness":"muse","effort":"max"}}]}^empty^
unsupported muse ultra effort is flagged^{"rules":[{"when":"muse ultra","use":{"harness":"muse","effort":"ultra"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: muse:ultra
agy model profile is accepted^{"rules":[{"when":"agy work","use":{"harness":"agy","model":"gemini-3.8-flash-high"}}]}^empty^
gemini profile with explicit provider is accepted^{"rules":[{"when":"gemini work","use":{"harness":"gemini","model":"gemini-3.8-flash-high","provider":"google"}}]}^empty^
agy low medium high efforts are accepted^{"rules":[{"when":"agy low","use":{"harness":"agy","effort":"low"}},{"when":"agy medium","use":{"harness":"agy","effort":"medium"}},{"when":"agy high","use":{"harness":"agy","effort":"high"}}]}^empty^
unsupported agy xhigh effort is flagged^{"rules":[{"when":"agy xhigh","use":{"harness":"agy","effort":"xhigh"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: agy:xhigh
unsupported agy max effort is flagged^{"rules":[{"when":"agy max","use":{"harness":"agy","effort":"max"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: agy:max
kiro shared efforts are accepted^{"rules":[{"when":"kiro low","use":{"harness":"kiro","effort":"low"}},{"when":"kiro medium","use":{"harness":"kiro","effort":"medium"}},{"when":"kiro high","use":{"harness":"kiro","effort":"high"}},{"when":"kiro xhigh","use":{"harness":"kiro","effort":"xhigh"}},{"when":"kiro max","use":{"harness":"kiro","effort":"max"}}]}^empty^
unsupported kiro ultra effort is flagged^{"rules":[{"when":"kiro ultra","use":{"harness":"kiro","effort":"ultra"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: kiro:ultra
unsupported opencode effort is flagged^{"rules":[{"when":"opencode work","use":{"harness":"opencode","model":"anthropic/claude-sonnet-4-5","effort":"high","provider":"claude"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: opencode:high
kimi model profile is accepted^{"rules":[{"when":"kimi work","use":{"harness":"kimi","model":"kimi-code/k3"}}]}^empty^
unsupported kimi effort is flagged^{"rules":[{"when":"kimi work","use":{"harness":"kimi","model":"kimi-code/k3","effort":"high"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: kimi:high
cursor model profile is accepted^{"rules":[{"when":"cursor work","use":{"harness":"cursor","model":"cursor-grok-4.5-high"}}]}^empty^
unsupported cursor effort is flagged^{"rules":[{"when":"cursor work","use":{"harness":"cursor","model":"cursor-grok-4.5-high","effort":"high"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: cursor:high
array use with quota-balanced is accepted^{"rules":[{"when":"big feature","use":[{"harness":"claude","model":"claude-sonnet-5","effort":"high"},{"harness":"codex","model":"gpt-5.5","effort":"high"}],"select":"quota-balanced"}]}^empty^
top-level shared_quota true is accepted^{"shared_quota":true,"rules":[{"when":"big feature","use":{"harness":"claude"}}]}^empty^
top-level shared_quota false is accepted^{"shared_quota":false,"rules":[{"when":"big feature","use":{"harness":"claude"}}]}^empty^
non-boolean shared_quota is flagged^{"shared_quota":"yes","rules":[{"when":"big feature","use":{"harness":"claude"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - shared_quota must be true or false when present
array use without select is accepted^{"rules":[{"when":"big feature","use":[{"harness":"claude"},{"harness":"codex"}]}]}^empty^
one-element array use is accepted^{"rules":[{"when":"focused feature","use":[{"harness":"claude"}]}]}^empty^
default array is accepted^{"default":[{"harness":"pi","model":"anthropic/claude-sonnet-5"},{"harness":"grok"}]}^empty^
provider-less multi-provider profile remains accepted without opt-in^{"rules":[{"when":"cross-provider work","use":{"harness":"opencode","model":"anthropic/claude-sonnet-4-5"}}],"default":{"harness":"pi","model":"anthropic/claude-sonnet-5"}}^empty^
one-element default array is accepted^{"default":[{"harness":"codex"}]}^empty^
empty array use is flagged^{"rules":[{"when":"big feature","use":[]}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - each rule needs at least one use profile
array profile without harness is flagged^{"rules":[{"when":"big feature","use":[{"model":"gpt-5.5"}]}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - each use profile needs harness
array profile with malformed model is flagged^{"rules":[{"when":"big feature","use":[{"harness":"codex","model":5}]}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - use profile model and effort must be non-empty strings, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present
resolve fields are accepted^{"rules":[{"when":"hard design","approval":"captain","floor":{"scope":"model:fable","min_percent":20,"provider":"claude"},"use":[{"harness":"pi","model":"openai-codex/gpt-5.6-sol","provider":"codex"},{"harness":"codex","model":"gpt-5.6-sol","floor":{"scope":"all_models","min_percent":50}}]}],"default":[{"harness":"pi","model":"kimi-code/k3","provider":"kimi","floor":{"scope":"all_models","min_percent":10}}]}^empty^
rule min_confidence is accepted^{"rules":[{"when":"hard design","min_confidence":0.9,"use":{"harness":"claude"}}]}^empty^
rule min_confidence out of range is flagged^{"rules":[{"when":"hard design","min_confidence":1.2,"use":{"harness":"claude"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - min_confidence must be a number from 0 through 1 when present
non-captain approval is flagged^{"rules":[{"when":"hard design","approval":"firstmate","use":{"harness":"claude"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - approval must be "captain" when present
rule floor without provider is flagged^{"rules":[{"when":"hard design","floor":{"scope":"model:fable","min_percent":20},"use":{"harness":"claude"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - rule floor needs scope, min_percent 0..100, and provider matching ^[a-z0-9]+(-[a-z0-9]+)*\z
rule floor uppercase provider is flagged^{"rules":[{"when":"hard design","floor":{"scope":"model:fable","min_percent":20,"provider":"CLAUDE"},"use":{"harness":"claude"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - rule floor needs scope, min_percent 0..100, and provider matching ^[a-z0-9]+(-[a-z0-9]+)*\z
rule floor out of range is flagged^{"rules":[{"when":"hard design","floor":{"scope":"model:fable","min_percent":120,"provider":"claude"},"use":{"harness":"claude"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - rule floor needs scope, min_percent 0..100, and provider matching ^[a-z0-9]+(-[a-z0-9]+)*\z
empty profile provider is flagged^{"rules":[{"when":"images","use":[{"harness":"pi","model":"openai-codex/gpt-5.6-sol","provider":""}]}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - use profile model and effort must be non-empty strings, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present
whitespace profile provider is flagged^{"rules":[{"when":"images","use":[{"harness":"pi","model":"openai-codex/gpt-5.6-sol","provider":" claude"}]}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - use profile model and effort must be non-empty strings, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present
newline profile provider is flagged^{"rules":[{"when":"images","use":[{"harness":"pi","model":"openai-codex/gpt-5.6-sol","provider":"claude\n"}]}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - use profile model and effort must be non-empty strings, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present
profile floor without scope is flagged^{"rules":[{"when":"images","use":[{"harness":"codex","floor":{"min_percent":50}}]}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - use profile floor needs scope and min_percent 0..100
profile floor provider override is flagged^{"rules":[{"when":"images","use":{"harness":"codex","floor":{"scope":"all_models","min_percent":50,"provider":"claude"}}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - use profile floor needs scope and min_percent 0..100
profile quota_scope empty is flagged^{"rules":[{"when":"images","use":{"harness":"agy","quota_scope":""}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - use profile quota_scope must be a non-empty string when present
default profile quota_scope non-string is flagged^{"default":{"harness":"agy","quota_scope":3}}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - default profile quota_scope must be a non-empty string when present
unknown select is flagged^{"rules":[{"when":"big feature","use":[{"harness":"claude"},{"harness":"codex"}],"select":"mystery"}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - unknown select: mystery
array profile codex max without Luna model is flagged^{"rules":[{"when":"big feature","use":[{"harness":"codex","effort":"max"}]}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: codex:max
empty default array is flagged^{"default":[]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - default needs at least one profile
non-object default array entry is flagged^{"default":["codex"]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - each default profile must be an object
default array profile without harness is flagged^{"default":[{"model":"gpt-5.5"}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - each default profile needs harness
default array malformed effort is flagged^{"default":[{"harness":"codex","effort":3}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - default profile model and effort must be non-empty strings, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present
default profile floor without min_percent is flagged^{"default":[{"harness":"codex","floor":{"scope":"all_models"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - default profile floor needs scope and min_percent 0..100
default profile floor provider override is flagged^{"default":{"harness":"codex","floor":{"scope":"all_models","min_percent":50,"provider":"claude"}}}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - default profile floor needs scope and min_percent 0..100
DISPATCH_VALIDATION_ROWS

  case_dir="$TMP_ROOT/dispatch-opt-in-gate"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  add_real_jq "$fakebin"

  printf '%s\n' '{"rules":[{"when":"legacy malformed model","use":{"harness":"codex","model":5}}]}' > "$case_dir/home/config/crew-dispatch.json"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = 'CREW_DISPATCH: invalid config/crew-dispatch.json - use profile model and effort must be non-empty strings when present' ] \
    || fail "no-key use-profile diagnostic changed from main, got: $out"

  printf '%s\n' '{"default":{"harness":"codex","effort":3}}' > "$case_dir/home/config/crew-dispatch.json"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = 'CREW_DISPATCH: invalid config/crew-dispatch.json - default profile model and effort must be non-empty strings when present' ] \
    || fail "no-key default-profile diagnostic changed from main, got: $out"

  printf '%s\n' '{"rules":[{"when":"legacy metadata","approval":"firstmate","floor":{"scope":"all_models","min_percent":200,"provider":"CLAUDE"},"use":{"harness":"claude","provider":"Anthropic","floor":{"scope":"all_models"}}}]}' > "$case_dir/home/config/crew-dispatch.json"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "resolver-only fields must be ignored without the typed key, got: $out"
  printf '%s\n' 'TYPESAFE_API_KEY=test-key' > "$case_dir/home/.env"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = 'CREW_DISPATCH: invalid config/crew-dispatch.json - use profile model and effort must be non-empty strings, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present' ] \
    || fail "typed .env key must activate resolver-field validation, got: $out"

  rm -f "$case_dir/home/.env"
  printf '%s\n' '{"default":{"harness":"devin","model":"swe-2-medium"}}' > "$case_dir/home/config/crew-dispatch.json"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "no-key bootstrap must accept the verified devin worker adapter, got: $out"
  printf '%s\n' '{"default":{"harness":"cortex","model":"claude-sonnet-5-5"}}' > "$case_dir/home/config/crew-dispatch.json"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "no-key bootstrap must accept the verified cortex worker adapter, got: $out"
  printf '%s\n' '{"rules":[{"when":"small clear task","use":{"harness":"commandcode","model":"deepseek/deepseek-v4.1-flash","effort":"low"}}]}' > "$case_dir/home/config/crew-dispatch.json"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "no-key bootstrap must accept the verified commandcode worker adapter, got: $out"
  printf '%s\n' '{"rules":[{"when":"gemini work","use":{"harness":"gemini","model":"gemini-3.8-flash-high","provider":"google"}}]}' > "$case_dir/home/config/crew-dispatch.json"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = 'CREW_DISPATCH: invalid config/crew-dispatch.json - unverified harness: gemini' ] \
    || fail "no-key bootstrap must preserve its former verified-harness baseline, got: $out"
  printf '%s\n' 'TYPESAFE_API_KEY=test-key' > "$case_dir/home/.env"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "typed resolution should add verified Gemini crewmate routing, got: $out"

  rm -f "$case_dir/home/.env"
  cat > "$fakebin/security" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_TEST_SECURITY_LOG:?}"
printf '%s\n' declared-source-secret
SH
  chmod +x "$fakebin/security"
  : > "$case_dir/security.log"
  cred="$case_dir/home/config/dispatch-credential-sources.json"
  printf '%s\n' '{"typesafe":{"source":"macos-keychain","service":"typesafe-api-key"}}' > "$cred"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_TEST_SECURITY_LOG="$case_dir/security.log" FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "a declared typesafe source should add verified Gemini crewmate routing, got: $out"
  printf '%s\n' '{"rules":[{"when":"hard design","approval":"Captain","use":{"harness":"claude"}}]}' > "$case_dir/home/config/crew-dispatch.json"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_TEST_SECURITY_LOG="$case_dir/security.log" FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = 'CREW_DISPATCH: invalid config/crew-dispatch.json - approval must be "captain" when present' ] \
    || fail "a declared typesafe source must activate resolver-field validation, got: $out"
  printf '%s\n' '{"rules":[{"when":"gemini work","use":{"harness":"gemini","model":"gemini-3.8-flash-high","provider":"google"}}]}' > "$case_dir/home/config/crew-dispatch.json"
  for declaration in \
    '{"openrouter":{"source":"macos-keychain","service":"openrouter-api-key"}}' \
    '{"typesafe":{"source":"macos-keychain","service":"typesafe-api-key","key":"inline"}}'; do
    printf '%s\n' "$declaration" > "$cred"
    out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_TEST_SECURITY_LOG="$case_dir/security.log" FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
    [ "$out" = 'CREW_DISPATCH: invalid config/crew-dispatch.json - unverified harness: gemini' ] \
      || fail "a declaration that is not a valid typesafe source must keep the verified-harness baseline ($declaration), got: $out"
  done
  [ ! -s "$case_dir/security.log" ] || fail "bootstrap must never run the credential tool, got: $(cat "$case_dir/security.log")"
  rm -f "$cred"
  : > "$case_dir/child-env.log"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    TYPESAFE_API_KEY=test-key FM_TEST_CHILD_ENV_LOG="$case_dir/child-env.log" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "environment-key validation should remain silent, got: $out"
  child_env=$(cat "$case_dir/child-env.log")
  [ -n "$child_env" ] || fail "bootstrap child environment probe did not run"
  assert_not_contains "$child_env" 'secret-present' "bootstrap children never inherit the typesafe key"
  pass "bootstrap gates resolver fields and additive harnesses on the typed key or a declared typesafe source"
}

test_treehouse_pool_report_is_read_only_and_classifies_pools() {
  local case_dir home root fakebin registered unregistered other_home_clone missing_date fractional_repo leased_repo many_repo clone_one clone_two bare_repo nested_slot jq_count_file real_jq jq_calls i out
  case_dir="$TMP_ROOT/pool-report"
  home="$case_dir/home"
  root="$case_dir/pools"
  fakebin="$case_dir/bin"
  registered="$home/projects/registered"
  unregistered="$case_dir/unregistered"
  missing_date="$case_dir/missing-date"
  other_home_clone="$case_dir/other-home/projects/repo"
  fractional_repo="$home/projects/fractional"
  leased_repo="$home/projects/leased"
  many_repo="$home/projects/many"
  clone_one="$home/projects/clone-one"
  clone_two="$home/projects/clone-two"
  bare_repo="$case_dir/origin.git"
  nested_slot="$home/projects/parent/nested-slot"
  mkdir -p "$home/projects" "$root/one" "$root/two" "$root/nested" "$root/orphan" "$root/other-home" "$root/project-leftover" "$root/empty-path" "$root/timestamp" "$root/leased" "$root/many" "$other_home_clone" "$missing_date" "$fractional_repo" "$leased_repo" "$many_repo" "$home/projects/parent" "$nested_slot"
  fakebin=$(make_fake_toolchain "$case_dir")
  git init -q "$registered"
  git init -q "$other_home_clone"
  git init -q "$fractional_repo"
  git init -q "$leased_repo"
  git init -q "$many_repo"
  git init -q "$home/projects/parent"
  git -C "$registered" config user.email pool-test@example.invalid
  git -C "$registered" config user.name pool-test
  printf 'fixture\n' > "$registered/README"
  git -C "$registered" add README
  git -C "$registered" commit -qm fixture
  git init -q --bare "$bare_repo"
  git -C "$registered" remote add origin "$bare_repo"
  git -C "$registered" push -q -u origin HEAD
  git clone -q "$bare_repo" "$clone_one"
  git clone -q "$bare_repo" "$clone_two"
  git -C "$clone_one" remote set-url origin 'https://pool-user:pool-password@example.invalid/repo.git'
  git -C "$clone_two" remote set-url origin 'https://pool-user:pool-password@example.invalid/repo.git'
  real_jq=$(command -v jq)
  jq_count_file="$case_dir/jq-count"
  rm -f "$fakebin/treehouse"
  cat > "$fakebin/jq" <<'SH'
#!/usr/bin/env bash
printf '.\n' >> "$FM_TEST_JQ_COUNT"
exec "$FM_TEST_REAL_JQ" "$@"
SH
  chmod +x "$fakebin/jq"
  {
    printf '{"worktrees":['
    for ((i = 0; i < 64; i++)); do
      [ "$i" -eq 0 ] || printf ','
      printf '{"path":"%s"}' "$many_repo"
    done
    printf ']}\n'
  } > "$root/many/treehouse-state.json"
  cat > "$root/one/treehouse-state.json" <<JSON
{"worktrees":[{"path":"$clone_one","created_at":"2020-01-01T00:00:00Z"},{"path":"$clone_one","created_at":"2020-01-01T00:00:00Z"},{"path":"$missing_date"}]}
JSON
  cat > "$root/two/treehouse-state.json" <<JSON
{"worktrees":[{"path":"$clone_two","created_at":"2020-01-01T00:00:00Z"}]}
JSON
  cat > "$root/nested/treehouse-state.json" <<JSON
{"worktrees":[{"path":"$nested_slot","created_at":"2020-01-01T00:00:00Z"}]}
JSON
  cat > "$root/orphan/treehouse-state.json" <<JSON
{"worktrees":[{"path":"$unregistered","created_at":"2020-01-01T00:00:00Z"}]}
JSON
  cat > "$root/other-home/treehouse-state.json" <<JSON
{"worktrees":[{"path":"$other_home_clone","owner_started_at":"2020-01-01T00:00:00Z"}]}
JSON
  cat > "$root/project-leftover/treehouse-state.json" <<'JSON'
{"worktrees":[]}
JSON
  cat > "$root/empty-path/treehouse-state.json" <<'JSON'
{"worktrees":[{"created_at":"2020-01-01T00:00:00Z"}]}
JSON
  cat > "$root/timestamp/treehouse-state.json" <<JSON
{"worktrees":[{"path":"$fractional_repo","created_at":"2026-07-30T23:29:43.458891-06:00"}]}
JSON
  cat > "$root/leased/treehouse-state.json" <<JSON
{"worktrees":[{"path":"$leased_repo","created_at":"2020-01-01T00:00:00Z","leased":true,"lease_id":"lease-1","lease_holder":"secondmate-home","leased_at":"2026-10-01T00:00:00Z"}]}
JSON
  mkdir -p "$home/config"
  : > "$home/config/treehouse-pool-report"
  before=$(find "$root" "$registered" "$bare_repo" "$clone_one" "$clone_two" "$other_home_clone" "$fractional_repo" "$leased_repo" "$many_repo" "$home/projects/parent" -type f -exec shasum -a 256 {} \; | sort)
  : > "$jq_count_file"
  out=$(PATH="$fakebin:$(fm_test_base_path_sans "$BASE_PATH" treehouse)" FM_TEST_JQ_COUNT="$jq_count_file" FM_TEST_REAL_JQ="$real_jq" TREEHOUSE_ROOT="$root" FM_POOL_ORPHAN_DAYS=30 \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_NETWORK=skip \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  jq_calls=$(wc -l < "$jq_count_file")
  after=$(find "$root" "$registered" "$bare_repo" "$clone_one" "$clone_two" "$other_home_clone" "$fractional_repo" "$leased_repo" "$many_repo" "$home/projects/parent" -type f -exec shasum -a 256 {} \; | sort)
  [ "$before" = "$after" ] || fail "pool report modified pool or repository files"
  assert_contains "$out" "unregistered pool $root/orphan" "pool with no existing project repository was not reported"
  assert_not_contains "$out" "unregistered pool $root/other-home" "another home's existing project clone was falsely reported orphaned"
  assert_contains "$out" "unregistered pool $root/nested" "a slot inside a parent repository was mistaken for its own checkout"
  assert_contains "$out" "duplicate-clone pool $root/two (project $clone_two)" "separate clones with one origin were not reported with a local project path"
  assert_not_contains "$out" "pool-user" "duplicate-pool report exposed the origin username"
  assert_not_contains "$out" "pool-password" "duplicate-pool report exposed the origin password"
  assert_not_contains "$out" "duplicate-clone pool $root/many" "sibling slots in one pool were reported as duplicate pools"
  [ "$jq_calls" -le $((64 * 3)) ] || fail "pool scan used $jq_calls jq invocations for 64 slots; expected a linear bound"
  assert_not_contains "$out" "duplicate-clone pool $root/one" "sibling slots in one pool were reported as duplicate pools"
  assert_contains "$out" "test-leftover pool $root/project-leftover" "test leftover pool was not reported"
  assert_not_contains "$out" "unregistered pool $root/project-leftover" "empty worktrees array created a synthetic slot"
  assert_not_contains "$out" "project path unavailable: )" "missing path was treated as a project"
  assert_not_contains "$out" "duplicate-clone pool $root/empty-path" "missing path was resolved from bootstrap's working directory"
  assert_contains "$out" "unowned slot older than 30d: $clone_one" "old created_at Z timestamp was not reported"
  assert_contains "$out" "unowned slot older than 30d: $fractional_repo" "fractional timestamp with offset was not reported"
  assert_not_contains "$out" "unowned slot older than 30d: $missing_date" "missing created_at slot was reported stale"
  assert_not_contains "$out" "unowned slot older than 30d: $leased_repo" "durably leased slot was reported stale"
  pass "bootstrap reports pool orphans, duplicate clones, old unowned slots, and test pools"
}

test_treehouse_pool_report_skips_secondmate_duplicate_clone() {
  local case_dir home root fakebin clone_default clone_mate origin out
  case_dir="$TMP_ROOT/pool-report-secondmate-dup"
  home="$case_dir/home"
  root="$case_dir/pools"
  clone_default="$home/projects/default-clone"
  clone_mate="$case_dir/mate-clone"
  origin="$case_dir/origin.git"
  mkdir -p "$home/config" "$home/projects" \
    "$root/default-pool" "$root/fm-secondmate/mate-id/.treehouse/mate-pool"
  fakebin=$(make_fake_toolchain "$case_dir")
  git init -q "$clone_default"
  git -C "$clone_default" -c user.email=pool-test@example.invalid -c user.name=pool-test \
    commit -q --allow-empty -m fixture
  git init -q --bare "$origin"
  git -C "$clone_default" remote add origin "$origin"
  git -C "$clone_default" push -q -u origin HEAD
  git clone -q "$origin" "$clone_mate"
  cat > "$root/default-pool/treehouse-state.json" <<JSON
{"worktrees":[{"path":"$clone_default","created_at":"2020-01-01T00:00:00Z"}]}
JSON
  cat > "$root/fm-secondmate/mate-id/.treehouse/mate-pool/treehouse-state.json" <<JSON
{"worktrees":[{"path":"$clone_mate","created_at":"2020-01-01T00:00:00Z"}]}
JSON
  : > "$home/config/treehouse-pool-report"
  out=$(PATH="$fakebin:$BASE_PATH" TREEHOUSE_ROOT="$root" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_NETWORK=skip \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_not_contains "$out" "duplicate-clone" \
    "a secondmate pool sharing the default pool's origin was reported as a duplicate clone"
  pass "bootstrap does not report a secondmate pool as a duplicate of the default pool"
}

test_treehouse_pool_report_needs_its_flag() {
  local case_dir home root fakebin real_jq jq_log out baseline
  case_dir="$TMP_ROOT/pool-report-flag-absent"
  home="$case_dir/home"
  root="$case_dir/pools"
  mkdir -p "$home/config" "$root/orphan" "$root/project-leftover"
  printf '%s\n' manual > "$home/config/backlog-backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  real_jq=$(command -v jq)
  jq_log="$case_dir/jq-args"
  cat > "$fakebin/jq" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_JQ_LOG"
exec "$FM_TEST_REAL_JQ" "$@"
SH
  chmod +x "$fakebin/jq"
  cat > "$root/orphan/treehouse-state.json" <<JSON
{"worktrees":[{"path":"$case_dir/missing","created_at":"2020-01-01T00:00:00Z"}]}
JSON
  printf '%s\n' '{"worktrees":[]}' > "$root/project-leftover/treehouse-state.json"
  : > "$jq_log"
  out=$(PATH="$fakebin:$BASE_PATH" FM_TEST_JQ_LOG="$jq_log" FM_TEST_REAL_JQ="$real_jq" TREEHOUSE_ROOT="$root" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  ! grep -qF "$root" "$jq_log" || fail "bootstrap without config/treehouse-pool-report read Treehouse state: $(cat "$jq_log")"
  baseline=$(PATH="$fakebin:$BASE_PATH" FM_TEST_JQ_LOG="$jq_log" FM_TEST_REAL_JQ="$real_jq" TREEHOUSE_ROOT="$case_dir/no-pools" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_not_contains "$out" "TREEHOUSE_POOL_REPORT" "bootstrap printed a pool report without its flag"
  assert_equals "$baseline" "$out" "bootstrap output with Treehouse pools differs from a home with none while the flag is absent"
  : > "$home/config/treehouse-pool-report"
  out=$(PATH="$fakebin:$BASE_PATH" FM_TEST_JQ_LOG="$jq_log" FM_TEST_REAL_JQ="$real_jq" TREEHOUSE_ROOT="$root" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" "TREEHOUSE_POOL_REPORT: test-leftover pool $root/project-leftover" "the same fixture did not report once the flag exists"
  pass "bootstrap reads and reports Treehouse pools only when config/treehouse-pool-report exists"
}

test_record_hygiene_archives_old_orphan_status
test_record_hygiene_old_orphan_skips_held_metadata_lock() {
  local case_dir fakebin lock out
  case_dir="$TMP_ROOT/record-hygiene-lock"
  fakebin=$(seed_record_hygiene_home "$case_dir")
  : > "$case_dir/home/config/record-hygiene"
  lock=$(FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$ROOT" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_meta_lock_path "$2"' _ "$ROOT" "$case_dir/home/state/orphan.meta")
  mkdir -p "$lock"
  printf '%s\n' "$$" > "$lock/pid"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_NETWORK=skip FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" 'RECORD_HYGIENE: status log without metadata older than 24 hours: orphan' \
    "bootstrap did not scan the orphan status log while its metadata lock was held"
  [ -f "$case_dir/home/state/orphan.status" ] || fail "bootstrap moved orphan status while metadata lock was held"
  [ ! -e "$case_dir/home/data/orphan" ] || fail "bootstrap archived orphan status while metadata lock was held"
  [ -d "$lock" ] || fail "bootstrap removed another holder's metadata lock"
  pass "bootstrap skips archiving while the task metadata lock is held"
}
test_record_hygiene_old_orphan_survives_spawn_publication() {
  local case_dir fakebin out
  case_dir="$TMP_ROOT/record-hygiene-spawn-race"
  fakebin=$(seed_record_hygiene_home "$case_dir")
  # The mtime read follows the scan's first metadata-absence check, so a
  # metadata write there is a spawn publishing between that check and the move.
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_TEST_LIB_SOURCED=1 bash -c '
    SCRIPT_DIR="$1/bin"; STATE="$2/state"; DATA="$2/data"
    # shellcheck source=bin/fm-classify-lib.sh
    . "$SCRIPT_DIR/fm-classify-lib.sh"
    # shellcheck source=bin/fm-tasks-axi-lib.sh
    . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
    # shellcheck source=bin/fm-backlog-transition-lib.sh
    . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
    # shellcheck source=bin/fm-backend.sh
    . "$SCRIPT_DIR/fm-backend.sh"
    # shellcheck source=bin/fm-timeout-lib.sh
    . "$SCRIPT_DIR/fm-timeout-lib.sh"
    # shellcheck source=bin/fm-record-hygiene-lib.sh
    . "$SCRIPT_DIR/fm-record-hygiene-lib.sh"
    _fm_status_file_mtime() {
      [ "${1##*/}" != orphan.status ] || [ -e "$STATE/orphan.meta" ] \
        || printf "kind=ship\nwindow=fm:orphan\n" > "$STATE/orphan.meta"
      echo 1577836800
    }
    record_hygiene_report
  ' _ "$ROOT" "$case_dir/home" 2>&1) || fail "record hygiene pass failed: $out"
  [ -f "$case_dir/home/state/orphan.meta" ] || fail "fixture did not publish metadata during the scan"
  [ -f "$case_dir/home/state/orphan.status" ] || fail "record hygiene archived a status log whose metadata a spawn just published"
  [ ! -e "$case_dir/home/data/orphan" ] || fail "record hygiene created an archive for a just-published worker"
  pass "record hygiene keeps a status log whose metadata is published before the move"
}
test_record_hygiene_old_orphan_skips_held_metadata_lock
test_record_hygiene_old_orphan_survives_spawn_publication
test_record_hygiene_watcher_data_is_defined
test_record_hygiene_reclaims_stale_running_marker
test_record_hygiene_bounds_backlog_read
test_record_hygiene_absent_flag_is_inert
test_record_hygiene_watcher_absent_flag_is_inert
test_bootstrap_reporting
test_treehouse_pool_report_is_read_only_and_classifies_pools
test_treehouse_pool_report_skips_secondmate_duplicate_clone
test_treehouse_pool_report_needs_its_flag
test_absent_tool_cases_hide_a_real_install_in_the_base_path
test_no_mistakes_min_version
test_treehouse_min_version
test_gh_axi_min_version
test_lavish_axi_min_version
test_forge_provider_cli_policy_and_auth_host
test_forge_ssh_effective_destination_controls_provider_and_auth
test_forge_custom_git_ssh_command_controls_provider_and_auth
test_forge_ssh_port_boundary
test_forge_explicit_ssh_config_ignores_default_system_config
test_forge_custom_ssh_wrapper_fails_closed
test_forge_path_ssh_wrapper_fails_closed
test_forge_explicit_ssh_path_ignores_path_wrapper
test_forge_effective_remote_rewrites
test_forge_ssh_user_config_precedes_system_config
test_forge_provider_explicit_gerrit_binding
test_forge_provider_no_origin_binding_and_refusal
test_forge_provider_explicit_legacy_bindings
test_forge_provider_local_only_refusal_not_unsupported
test_tasks_axi_min_version
test_quota_axi_min_version
test_git_is_required_with_supported_install_instruction
test_orca_backend_gates_orca_tool_only_when_selected
test_session_provider_backends_do_not_require_tmux
test_session_provider_backends_gate_own_cli_not_tmux
test_herdr_install_requires_manual_action
test_forge_provider_bootstrap_contracts
test_forge_host_trailing_dot_is_canonicalized
test_forge_configured_host_trailing_dot_is_canonicalized
test_forge_host_resolver_rejects_invalid_resolution_flag
test_forge_host_resolver_expands_safe_includes
test_forge_unsupported_ssh_include_fails_closed
test_forge_destination_affecting_ssh_config_fails_closed
test_cmux_bundled_cli_satisfies_dependency
test_unknown_backend_reports_invalid_configuration
test_json_backends_require_jq_not_tmux
test_treehouse_lease_check_follows_resolved_backend
test_fleet_sync_timeout_scales_with_origin_backed_project_count
test_fleet_sync_timeout_floor_preserves_small_fleets
test_fleet_sync_timeout_explicit_override_wins
test_fleet_sync_timeout_empty_override_uses_default
test_fleet_sync_timeout_is_computed_before_launch
test_routine_bootstrap_confirmations_are_silent
test_routine_bootstrap_contract_runs_under_system_bash
test_network_phase_partitions_the_run
test_network_sweeps_recheck_lock_ownership
test_network_phases_record_per_step_elapsed_times
test_tasks_axi_verdict_handoff_is_consumed_once
test_crew_dispatch_active_rules_are_verbose_bootstrap_info
test_pr_health_monitor_arms_only_with_its_flag
test_preferred_provider_validation
test_crew_dispatch_validation
