#!/usr/bin/env bash
# Behavioral coverage for bin/fm-host-reclaim.sh: the read-only report, the
# Treehouse pass against a real Treehouse pool in a temporary root (keep two
# idle copies, skip a claimed copy, prove each removal landed, clean and idle
# before Treehouse's destroy, and never hand it an unproved copy), security and
# edge-case regressions (normalized HOME/TREEHOUSE_ROOT, symlink/traversal
# rejection, malformed JSON, hostile remote names, dangling claim symlinks,
# lease filtering, TOCTOU claim race, BuildKit prune parsing, unparseable
# docker df), and the Docker pass against a stub that records every call, so a
# volume, image or system prune would show.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-host-reclaim)
RECLAIM="$ROOT/bin/fm-host-reclaim.sh"
FAKE=$(fm_fakebin "$TMP_ROOT")
DOCKER_LOG="$TMP_ROOT/docker.calls"
OUT=
RC=0

TREEHOUSE_BIN=$(command -v treehouse 2>/dev/null || true)
JQ_BIN=$(command -v jq 2>/dev/null || true)
GIT_BIN=$(command -v git 2>/dev/null || true)

# Private bin dirs exposing a single real binary so sibling tools in /usr/local/bin
# or /opt/homebrew/bin (such as treehouse alongside jq) cannot leak onto PATH.
JQ_ONLY="$TMP_ROOT/bin-jq-only"
GIT_ONLY="$TMP_ROOT/bin-git-only"
mkdir -p "$JQ_ONLY" "$GIT_ONLY"
[ -n "$JQ_BIN" ] && ln -s "$JQ_BIN" "$JQ_ONLY/jq"
[ -n "$GIT_BIN" ] && ln -s "$GIT_BIN" "$GIT_ONLY/git"

# The stub prints "docker system df" rows in the real JSON-lines shape, and logs
# every call. FM_DOCKER_STUB_MODE controls failure / BuildKit / non-JSON modes.
cat > "$FAKE/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_DOCKER_STUB_LOG"
case "${FM_DOCKER_STUB_MODE:-ok}" in
  fail) exit 1 ;;
  bad_df)
    case "$1 ${2:-}" in
      "system df") printf 'WARNING: daemon text, not json\n' ;;
    esac
    exit 0
    ;;
  buildkit)
    case "$1 ${2:-}" in
      "system df")
        printf '%s\n' '{"Active":"1","Reclaimable":"0B (0%)","Size":"1.744GB","TotalCount":"1","Type":"Images"}'
        printf '%s\n' '{"Active":"0","Reclaimable":"1.24MB (100%)","Size":"1.24MB","TotalCount":"3","Type":"Containers"}'
        printf '%s\n' '{"Active":"0","Reclaimable":"4.04GB (100%)","Size":"4.04GB","TotalCount":"2","Type":"Local Volumes"}'
        printf '%s\n' '{"Active":"0","Reclaimable":"303.8MB","Size":"303.8MB","TotalCount":"9","Type":"Build Cache"}'
        ;;
      "container prune") printf 'Deleted Containers:\nabc\n' ;;
      "builder prune") printf 'Total:\t303.8MB\n' ;;
    esac
    exit 0
    ;;
esac
case "$1 ${2:-}" in
  "system df")
    printf '%s\n' '{"Active":"1","Reclaimable":"0B (0%)","Size":"1.744GB","TotalCount":"1","Type":"Images"}'
    printf '%s\n' '{"Active":"0","Reclaimable":"1.24MB (100%)","Size":"1.24MB","TotalCount":"3","Type":"Containers"}'
    printf '%s\n' '{"Active":"0","Reclaimable":"4.04GB (100%)","Size":"4.04GB","TotalCount":"2","Type":"Local Volumes"}'
    printf '%s\n' '{"Active":"0","Reclaimable":"303.8MB","Size":"303.8MB","TotalCount":"9","Type":"Build Cache"}'
    ;;
  "container prune") printf 'Deleted Containers:\nabc\n\nTotal reclaimed space: 1.24MB\n' ;;
  "builder prune") printf 'Total:\t303.8MB\nTotal reclaimed space: 303.8MB\n' ;;
esac
exit 0
SH
chmod +x "$FAKE/docker"

# A treehouse wrapper that logs every destroy and then runs the real one, so a
# test can show which copies ever reached Treehouse's destroy.
WRAP="$TMP_ROOT/treehouse-wrap"
DESTROY_LOG="$TMP_ROOT/treehouse.destroys"
if [ -n "$TREEHOUSE_BIN" ]; then
  mkdir -p "$WRAP"
  cat > "$WRAP/treehouse" <<SH
#!/usr/bin/env bash
[ "\${1:-}" = destroy ] && printf '%s\n' "\$*" >> "$DESTROY_LOG"
exec "$TREEHOUSE_BIN" "\$@"
SH
  chmod +x "$WRAP/treehouse"
fi

# path_with <dir-or-bin>...: the base path plus the named tool folders, fake first.
path_with() {
  local p=$FAKE d
  for d in "$@"; do
    [ -n "$d" ] || continue
    if [ -d "$d" ]; then
      p="$p:$d"
    else
      p="$p:$(dirname "$d")"
    fi
  done
  printf '%s\n' "$p:$BASE_PATH"
}

run_reclaim() {  # <home> <path> <args...>
  local home=$1 path=$2
  shift 2
  OUT=$(env -u TREEHOUSE_ROOT HOME="$home" PATH="$path" FM_DOCKER_STUB_LOG="$DOCKER_LOG" \
    FM_RECLAIM_NO_MISTAKES_DIR="$home/nm" bash "$RECLAIM" "$@" 2>&1)
  RC=$?
}

# make_pool <case-dir> <slots>: a project with an origin and a real Treehouse
# pool of <slots> idle copies under <case-dir>/home. The project ignores *.log.
# Prints the pool folder.
make_pool() {
  local dir=$1 n=$2 i p first=
  mkdir -p "$dir/home/nm"
  fm_git_init_commit "$dir/repo"
  printf '*.log\n' > "$dir/repo/.gitignore"
  git -C "$dir/repo" add .gitignore
  git -C "$dir/repo" -c user.name=t -c user.email=t@t commit -qm ignore
  fm_git_add_origin "$dir/repo" "$dir/origin.git"
  for i in $(seq 1 "$n"); do
    (cd "$dir/repo" && HOME="$dir/home" treehouse get --lease --root "$dir/home" >/dev/null 2>&1) \
      || { echo "make_pool: treehouse could not lease copy $i" >&2; return 1; }
  done
  while IFS= read -r p; do
    [ -n "$first" ] || first=$p
    HOME="$dir/home" treehouse return "$p" --root "$dir/home" >/dev/null 2>&1 \
      || { echo "make_pool: treehouse could not return $p" >&2; return 1; }
  done < <(cd "$dir/repo" && HOME="$dir/home" treehouse status --json --root "$dir/home" 2>/dev/null | jq -r '.[].path')
  [ -n "$first" ] || { echo "make_pool: treehouse made no copies" >&2; return 1; }
  dirname -- "$(dirname -- "$first")"
}

# make_fake_pool <case-dir> <slots>: creates a real git repo + origin + linked
# git worktrees in <case-dir>/home/.treehouse/repo-fake/<1..slots>/repo with a
# treehouse-state.json and returns the pool path. Works even without treehouse.
make_fake_pool() {
  local dir=$1 n=$2 pool i wt
  pool="$dir/home/.treehouse/repo-fake"
  mkdir -p "$pool" "$dir/home/nm"
  fm_git_init_commit "$dir/repo"
  fm_git_add_origin "$dir/repo" "$dir/origin.git"
  local wts='[]'
  for i in $(seq 1 "$n"); do
    wt="$pool/$i/repo"
    mkdir -p "$pool/$i"
    git -C "$dir/repo" worktree add --detach -q "$wt" HEAD
    wts=$(printf '%s' "$wts" | jq --arg n "$i" --arg p "$wt" '. + [{name: $n, path: $p}]')
  done
  printf '%s\n' "$wts" | jq '{version: 4, worktrees: .}' > "$pool/treehouse-state.json"
  printf '%s\n' "$pool"
}

needs_treehouse() {  # <test-name>
  if [ -z "$TREEHOUSE_BIN" ] || [ -z "$JQ_BIN" ]; then
    pass "$1 (skipped: treehouse or jq is not installed on this host)"
    return 1
  fi
  return 0
}

needs_jq() {  # <test-name>
  if [ -z "$JQ_BIN" ]; then
    pass "$1 (skipped: jq is not installed on this host)"
    return 1
  fi
  return 0
}

test_usage_and_help() {
  : > "$DOCKER_LOG"
  run_reclaim "$TMP_ROOT" "$(path_with "$JQ_ONLY")" --help
  [ "$RC" -eq 0 ] || fail "--help exited $RC"
  case "$OUT" in *"fm-host-reclaim.sh apply"*) ;; *) fail "--help did not print the usage: $OUT" ;; esac
  run_reclaim "$TMP_ROOT" "$(path_with "$JQ_ONLY")" --help extra
  [ "$RC" -eq 2 ] || fail "--help extra exited $RC, not 2"
  run_reclaim "$TMP_ROOT" "$(path_with "$JQ_ONLY")" ""
  [ "$RC" -eq 2 ] || fail "empty arg exited $RC, not 2"
  run_reclaim "$TMP_ROOT" "$(path_with "$JQ_ONLY")" prune
  [ "$RC" -eq 2 ] || fail "an unknown mode exited $RC, not 2"
  run_reclaim "$TMP_ROOT" "$(path_with "$JQ_ONLY")" report extra
  [ "$RC" -eq 2 ] || fail "an extra argument exited $RC, not 2"
  [ ! -s "$DOCKER_LOG" ] || fail "a usage error still called docker: $(cat "$DOCKER_LOG")"
  pass "help prints the usage and a usage error exits 2 before any probe"
}

test_report_reads_docker_and_changes_nothing() {
  needs_jq "report prints Docker's reclaimable figures and makes no change" || return 0
  local dir="$TMP_ROOT/docker-report"
  mkdir -p "$dir/nm"
  : > "$DOCKER_LOG"
  run_reclaim "$dir" "$(path_with "$JQ_ONLY")"
  [ "$RC" -eq 0 ] || fail "report exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -qx 'reclaim area=docker state=ok images=0B containers=1.24MB build_cache=303.8MB volumes=4.04GB' \
    || fail "report did not print Docker's own reclaimable figures: $OUT"
  printf '%s\n' "$OUT" | grep -q '^reclaim area=treehouse state=absent ' || fail "a host with no pools did not read absent: $OUT"
  printf '%s\n' "$OUT" | grep -q '^reclaim area=no_mistakes state=ok bytes=[0-9]' || fail "no-mistakes size missing: $OUT"
  if grep -qv '^system df' "$DOCKER_LOG"; then
    fail "report made a Docker call other than system df: $(cat "$DOCKER_LOG")"
  fi
  pass "report prints Docker's reclaimable figures and makes no change"
}

test_docker_failure_reads_unknown() {
  local dir="$TMP_ROOT/docker-fail"
  mkdir -p "$dir/nm"
  : > "$DOCKER_LOG"
  FM_DOCKER_STUB_MODE=fail run_reclaim "$dir" "$(path_with "$JQ_ONLY")"
  [ "$RC" -eq 0 ] || fail "report exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -q '^reclaim area=docker state=unknown ' || fail "a failed Docker probe did not read unknown: $OUT"
  FM_DOCKER_STUB_MODE=fail run_reclaim "$dir" "$(path_with "$JQ_ONLY")" apply
  [ "$RC" -eq 0 ] || fail "apply with unavailable Docker exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -qx 'kept area=docker what=all reason=docker_unavailable' \
    || fail "apply did not report Docker as unavailable: $OUT"
  if grep -q prune "$DOCKER_LOG"; then
    fail "apply pruned while Docker was unavailable: $(cat "$DOCKER_LOG")"
  fi
  pass "a failed Docker probe reads unknown and apply prunes nothing"
}

test_docker_buildkit_and_unparseable_df() {
  needs_jq "BuildKit prune output and unparseable docker df are handled cleanly" || return 0
  local dir="$TMP_ROOT/docker-buildkit"
  mkdir -p "$dir/nm"
  : > "$DOCKER_LOG"
  FM_DOCKER_STUB_MODE=buildkit run_reclaim "$dir" "$(path_with "$JQ_ONLY")" apply
  [ "$RC" -eq 0 ] || fail "buildkit apply exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -qx 'removed area=docker what=containers reclaimed=unknown' \
    || fail "missing container reclaimed line did not fall back to unknown: $OUT"
  printf '%s\n' "$OUT" | grep -qx 'removed area=docker what=build_cache reclaimed=303.8MB' \
    || fail "BuildKit Total:<tab>size line did not parse: $OUT"
  FM_DOCKER_STUB_MODE=bad_df run_reclaim "$dir" "$(path_with "$JQ_ONLY")" report
  [ "$RC" -eq 0 ] || fail "bad_df report exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -qx 'reclaim area=docker state=unknown images=unknown containers=unknown build_cache=unknown volumes=unknown' \
    || fail "non-JSON docker system df did not report state=unknown: $OUT"
  pass "BuildKit prune output and unparseable docker df are handled cleanly"
}

test_apply_prunes_only_stopped_containers_and_build_cache() {
  needs_jq "apply prunes stopped containers and build cache and never volumes or images" || return 0
  local dir="$TMP_ROOT/docker-apply"
  mkdir -p "$dir/nm"
  : > "$DOCKER_LOG"
  run_reclaim "$dir" "$(path_with "$JQ_ONLY")" apply
  [ "$RC" -eq 0 ] || fail "apply exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -qx 'removed area=docker what=containers reclaimed=1.24MB' || fail "no container prune line: $OUT"
  printf '%s\n' "$OUT" | grep -qx 'removed area=docker what=build_cache reclaimed=303.8MB' || fail "no build cache line: $OUT"
  grep -qx 'container prune -f' "$DOCKER_LOG" || fail "stopped containers were not pruned: $(cat "$DOCKER_LOG")"
  grep -qx 'builder prune -f' "$DOCKER_LOG" || fail "build cache was not pruned: $(cat "$DOCKER_LOG")"
  # Every call must be one of the four the plan allows, so any volume, image or
  # system prune, or an --all flag, fails here.
  if grep -vxE 'info|system df --format \{\{json \.\}\}|container prune -f|builder prune -f' "$DOCKER_LOG"; then
    fail "apply touched more than stopped containers and build cache: $(cat "$DOCKER_LOG")"
  fi
  pass "apply prunes stopped containers and build cache and never volumes or images"
}

test_report_counts_idle_copies_and_removes_none() {
  needs_treehouse "report counts idle copies and removes none" || return 0
  local dir="$TMP_ROOT/th-report" pool i
  pool=$(make_pool "$dir" 4) || fail "make_pool failed"
  run_reclaim "$dir/home" "$(path_with "$TREEHOUSE_BIN" "$JQ_ONLY" "$GIT_ONLY")"
  [ "$RC" -eq 0 ] || fail "report exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -qx "reclaim area=treehouse_pool pool=$pool state=ok slots=4 idle=4 over_keep=2" \
    || fail "the pool line did not count four idle copies, two over the keep: $OUT"
  printf '%s\n' "$OUT" | grep -q '^reclaim area=treehouse state=ok pools=1 slots=4 idle=4 over_keep=2 bytes=[0-9]' \
    || fail "the treehouse total is wrong: $OUT"
  for i in 1 2 3 4; do
    [ -d "$pool/$i" ] || fail "report removed copy $i"
  done
  # Trailing-slash / double-slash and symlinked HOME must still match the real pool.
  ln -s "$dir/home" "$dir/home-link"
  run_reclaim "$dir//home//" "$(path_with "$TREEHOUSE_BIN" "$JQ_ONLY" "$GIT_ONLY")"
  [ "$RC" -eq 0 ] || fail "double-slash HOME report exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -qx "reclaim area=treehouse_pool pool=$pool state=ok slots=4 idle=4 over_keep=2" \
    || fail "double-slash HOME miscounted slots: $OUT"
  run_reclaim "$dir/home-link/" "$(path_with "$TREEHOUSE_BIN" "$JQ_ONLY" "$GIT_ONLY")"
  [ "$RC" -eq 0 ] || fail "symlink HOME report exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -qx "reclaim area=treehouse_pool pool=$pool state=ok slots=4 idle=4 over_keep=2" \
    || fail "symlink HOME miscounted slots: $OUT"
  pass "report counts idle copies and removes none (including double-slash and symlink HOME)"
}

test_apply_keeps_two_idle_copies_and_skips_claims_and_refusals() {
  needs_treehouse "apply keeps two idle copies and skips claims and refusals" || return 0
  local dir="$TMP_ROOT/th-apply" pool
  pool=$(make_pool "$dir" 6) || fail "make_pool failed"
  # Copy 3 is claimed by a Firstmate task, copy 4 holds only an ignored file,
  # copy 5 has a clean commit no remote has, and copy 6 is dirty: only copy 4
  # is safe to remove.
  printf 'task=t1\n' > "$pool/3/.fm-slot-owner"
  printf 'log\n' > "$pool/4/repo/build.log"
  "$GIT_BIN" -C "$pool/5/repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m unlanded
  printf 'u\n' > "$pool/6/repo/u.txt"
  : > "$DESTROY_LOG"
  run_reclaim "$dir/home" "$WRAP:$(path_with "$TREEHOUSE_BIN" "$JQ_ONLY" "$GIT_ONLY")" apply
  [ "$RC" -eq 0 ] || fail "apply exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -qx "removed area=treehouse path=$pool/4/repo forced_by=treehouse" \
    || fail "copy 4, with only an ignored file, was not removed as forced by Treehouse: $OUT"
  printf '%s\n' "$OUT" | grep -qx "kept area=treehouse path=$pool/5/repo reason=not_landed" \
    || fail "the copy whose HEAD is not on the origin was not kept as not landed: $OUT"
  if grep -q "$pool/5/repo" "$DESTROY_LOG"; then
    fail "the unlanded copy reached treehouse destroy: $(cat "$DESTROY_LOG")"
  fi
  [ ! -e "$pool/4/repo" ] || fail "copy 4 is still on disk"
  [ -d "$pool/1/repo" ] && [ -d "$pool/2/repo" ] || fail "a kept idle copy was removed"
  [ -f "$pool/3/.fm-slot-owner" ] && [ -d "$pool/3/repo" ] || fail "the claimed copy was touched"
  "$GIT_BIN" -C "$pool/5/repo" log -1 --format=%s | grep -qx unlanded || fail "the unlanded commit was lost"
  [ -f "$pool/6/repo/u.txt" ] || fail "the dirty copy's file was lost"
  if printf '%s\n' "$OUT" | grep -qE "path=$pool/(1|2|3|6)/"; then
    fail "apply acted on a kept, claimed or dirty copy: $OUT"
  fi
  printf '%s\n' "$OUT" | grep -qx "reclaim area=treehouse_pool pool=$pool state=ok slots=5 idle=3 over_keep=1" \
    || fail "the report after apply is wrong: $OUT"
  pass "apply keeps two idle copies and skips claims and refusals"
}

test_apply_keeps_a_copy_whose_remote_cannot_be_read() {
  needs_treehouse "apply keeps a copy whose remote cannot be read" || return 0
  local dir="$TMP_ROOT/th-unreadable" pool
  pool=$(make_pool "$dir" 3) || fail "make_pool failed"
  mv "$dir/origin.git" "$dir/origin.gone"
  : > "$DESTROY_LOG"
  run_reclaim "$dir/home" "$WRAP:$(path_with "$TREEHOUSE_BIN" "$JQ_ONLY" "$GIT_ONLY")" apply
  [ "$RC" -eq 0 ] || fail "apply exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -qx "kept area=treehouse path=$pool/3/repo reason=remote_unreadable" \
    || fail "the copy with an unreadable remote was not kept: $OUT"
  [ -d "$pool/3/repo" ] || fail "the copy with an unreadable remote was removed"
  [ ! -s "$DESTROY_LOG" ] || fail "a copy reached treehouse destroy without a readable remote: $(cat "$DESTROY_LOG")"
  pass "apply keeps a copy whose remote cannot be read"
}

test_missing_treehouse_reads_unknown() {
  needs_jq "a missing treehouse reads unknown" || return 0
  local dir="$TMP_ROOT/th-missing"
  mkdir -p "$dir/.treehouse/pool-1/1/repo" "$dir/nm"
  printf '{"worktrees":[]}\n' > "$dir/.treehouse/pool-1/treehouse-state.json"
  # Isolate jq in JQ_ONLY so a host with treehouse beside jq still omits treehouse.
  local no_th_path="$FAKE:$JQ_ONLY:/usr/bin:/bin"
  if PATH="$no_th_path" command -v treehouse >/dev/null 2>&1; then
    pass "a missing treehouse reads unknown (skipped: treehouse is in /usr/bin or /bin)"
    return 0
  fi
  run_reclaim "$dir" "$no_th_path" apply
  [ "$RC" -eq 0 ] || fail "apply exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -q '^reclaim area=treehouse state=unknown .*reason=tool_missing$' \
    || fail "a host with pools and no treehouse did not read unknown: $OUT"
  [ -d "$dir/.treehouse/pool-1/1/repo" ] || fail "a copy was removed without treehouse"
  pass "a missing treehouse reads unknown and removes nothing"
}

test_security_path_traversal_symlinks_and_malformed_json() {
  needs_jq "symlink escape, traversal paths, and malformed JSON fail closed" || return 0
  local dir="$TMP_ROOT/th-sec-paths" pool fake_th="$TMP_ROOT/th-sec-bin" dlog="$TMP_ROOT/th-sec.destroys"
  pool=$(make_fake_pool "$dir" 3) || fail "make_fake_pool failed"
  mkdir -p "$fake_th" "$dir/outside"
  # Add a symlinked slot and a symlinked pool directory.
  ln -s "$dir/repo" "$pool/3/escape-link"
  ln -s "$dir/outside" "$dir/home/.treehouse/symlink-pool"
  : > "$dlog"
  cat > "$fake_th/treehouse" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  status)
    cat "$FM_FAKE_TH_JSON"
    exit 0
    ;;
  destroy)
    printf '%s\n' "$*" >> "$FM_FAKE_TH_LOG"
    exit 0
    ;;
esac
exit 1
SH
  chmod +x "$fake_th/treehouse"

  # Case 1: status returns .. traversal, main checkout, symlink copy, and newline-injected path.
  local bad_json="$dir/status-bad.json"
  jq -n \
    --arg p1 "$pool/1/repo" \
    --arg p2 "$pool/2/repo" \
    --arg trav "$pool/3/../../../repo" \
    --arg main "$dir/repo" \
    --arg sym "$pool/3/escape-link" \
    --arg nl "$pool/3/repo"$'\n'"$dir/repo" \
    '[
      {name:"1",path:$p1,status:"available",lease_id:"",lease_holder:"",processes:[]},
      {name:"2",path:$p2,status:"available",lease_id:"",lease_holder:"",processes:[]},
      {name:"3",path:$trav,status:"available",lease_id:"",lease_holder:"",processes:[]},
      {name:"4",path:$main,status:"available",lease_id:"",lease_holder:"",processes:[]},
      {name:"5",path:$sym,status:"available",lease_id:"",lease_holder:"",processes:[]},
      {name:"6",path:$nl,status:"available",lease_id:"",lease_holder:"",processes:[]}
    ]' > "$bad_json"
  FM_FAKE_TH_JSON="$bad_json" FM_FAKE_TH_LOG="$dlog" \
    run_reclaim "$dir/home" "$fake_th:$(path_with "$JQ_ONLY" "$GIT_ONLY")" apply
  [ "$RC" -eq 0 ] || fail "security traversal apply exited $RC: $OUT"
  [ ! -s "$dlog" ] || fail "unsafe path reached treehouse destroy: $(cat "$dlog")"
  printf '%s\n' "$OUT" | grep -q "pool=$dir/home/.treehouse/symlink-pool state=unknown .*reason=unsafe_path" \
    || fail "symlinked pool was not flagged unsafe_path: $OUT"
  printf '%s\n' "$OUT" | grep -qx "reclaim area=treehouse_pool pool=$pool state=ok slots=2 idle=2 over_keep=0" \
    || fail "unsafe paths were counted as valid slots: $OUT"

  # Case 2: empty status output and non-array JSON must report state=unknown, never state=ok.
  : > "$bad_json"
  FM_FAKE_TH_JSON="$bad_json" FM_FAKE_TH_LOG="$dlog" \
    run_reclaim "$dir/home" "$fake_th:$(path_with "$JQ_ONLY" "$GIT_ONLY")" report
  printf '%s\n' "$OUT" | grep -qx "reclaim area=treehouse_pool pool=$pool state=unknown slots=0 idle=0 over_keep=0 reason=status_unreadable" \
    || fail "empty treehouse status did not read unknown: $OUT"
  printf '{}\n' > "$bad_json"
  FM_FAKE_TH_JSON="$bad_json" FM_FAKE_TH_LOG="$dlog" \
    run_reclaim "$dir/home" "$fake_th:$(path_with "$JQ_ONLY" "$GIT_ONLY")" report
  printf '%s\n' "$OUT" | grep -qx "reclaim area=treehouse_pool pool=$pool state=unknown slots=0 idle=0 over_keep=0 reason=status_unreadable" \
    || fail "non-array treehouse status did not read unknown: $OUT"

  # Case 3: malformed treehouse-state.json ({}) must report state=unknown.
  printf '{}\n' > "$pool/treehouse-state.json"
  FM_FAKE_TH_JSON="$bad_json" FM_FAKE_TH_LOG="$dlog" \
    run_reclaim "$dir/home" "$fake_th:$(path_with "$JQ_ONLY" "$GIT_ONLY")" report
  printf '%s\n' "$OUT" | grep -qx "reclaim area=treehouse_pool pool=$pool state=unknown slots=0 idle=0 over_keep=0 reason=state_unreadable" \
    || fail "malformed treehouse-state.json did not read unknown: $OUT"
  pass "symlink escape, traversal paths, and malformed JSON fail closed"
}

test_security_hostile_remote_dangling_claim_leases_and_toctou() {
  needs_jq "hostile remote, dangling claim, leases, and TOCTOU claim race fail closed" || return 0
  local dir="$TMP_ROOT/th-sec-guards" pool fake_th="$TMP_ROOT/th-sec-gbin" dlog="$TMP_ROOT/th-sec-g.destroys"
  pool=$(make_fake_pool "$dir/guards" 5) || fail "make_fake_pool guards failed"
  mkdir -p "$fake_th"
  : > "$dlog"

  # Slot 3: dangling symlink .fm-slot-owner (must count as claimed and be skipped).
  ln -s "$dir/nonexistent-target" "$pool/3/.fm-slot-owner"
  # Slot 4: leased via lease_holder while status=available (must not count as idle or take KEEP slot).
  # Slot 5: TOCTOU race - git wrapper creates .fm-slot-owner during ls-remote.
  local race_bin="$dir/race-git"
  mkdir -p "$race_bin"
  cat > "$race_bin/git" <<SH
#!/usr/bin/env bash
for a in "\$@"; do
  if [ "\$a" = ls-remote ]; then
    case "\$*" in
      *"$pool/5/repo"*) printf 'task=race\n' > "$pool/5/.fm-slot-owner" ;;
    esac
  fi
done
exec "$GIT_BIN" "\$@"
SH
  chmod +x "$race_bin/git"

  local status_json="$dir/status.json"
  jq -n \
    --arg p1 "$pool/1/repo" \
    --arg p2 "$pool/2/repo" \
    --arg p3 "$pool/3/repo" \
    --arg p4 "$pool/4/repo" \
    --arg p5 "$pool/5/repo" \
    '[
      {name:"1",path:$p1,status:"available",lease_id:"",lease_holder:"",processes:[]},
      {name:"2",path:$p2,status:"available",lease_id:"",lease_holder:"",processes:[]},
      {name:"3",path:$p3,status:"available",lease_id:"",lease_holder:"",processes:[]},
      {name:"4",path:$p4,status:"available",lease_id:"",lease_holder:"secondmate-a",processes:[]},
      {name:"5",path:$p5,status:"available",lease_id:"",lease_holder:"",processes:[]}
    ]' > "$status_json"

  cat > "$fake_th/treehouse" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  status) cat "$FM_FAKE_TH_JSON"; exit 0 ;;
  destroy) printf '%s\n' "$*" >> "$FM_FAKE_TH_LOG"; exit 0 ;;
esac
exit 1
SH
  chmod +x "$fake_th/treehouse"

  FM_FAKE_TH_JSON="$status_json" FM_FAKE_TH_LOG="$dlog" \
    run_reclaim "$dir/guards/home" "$fake_th:$race_bin:$(path_with "$JQ_ONLY" "$GIT_ONLY")" apply
  [ "$RC" -eq 0 ] || fail "security guards apply exited $RC: $OUT"
  [ ! -s "$dlog" ] || fail "a guarded slot reached treehouse destroy: $(cat "$dlog")"
  printf '%s\n' "$OUT" | grep -qx "kept area=treehouse path=$pool/5/repo reason=claimed" \
    || fail "slot 5 TOCTOU claim race was not caught: $OUT"
  if printf '%s\n' "$OUT" | grep -qE "path=$pool/(1|2|3|4)/"; then
    fail "kept, dangling-claimed, or lease_holder slot was acted upon: $OUT"
  fi

  # Separate pool with a hostile remote entry written to .git/config starting with --upload-pack=.
  local rpool pwn_marker="$dir/pwned" rjson="$dir/rstatus.json"
  rpool=$(make_fake_pool "$dir/remote" 3) || fail "make_fake_pool remote failed"
  "$GIT_BIN" -C "$rpool/3/repo" remote remove origin
  printf '\n[remote "--upload-pack=touch %s"]\n\turl = file:///nonexistent\n' "$pwn_marker" \
    >> "$dir/remote/repo/.git/config"
  "$GIT_BIN" -C "$rpool/3/repo" remote | grep -q '^--upload-pack=' \
    || fail "test setup did not register hostile remote in .git/config"
  jq -n \
    --arg p1 "$rpool/1/repo" \
    --arg p2 "$rpool/2/repo" \
    --arg p3 "$rpool/3/repo" \
    '[
      {name:"1",path:$p1,status:"available",lease_id:"",lease_holder:"",processes:[]},
      {name:"2",path:$p2,status:"available",lease_id:"",lease_holder:"",processes:[]},
      {name:"3",path:$p3,status:"available",lease_id:"",lease_holder:"",processes:[]}
    ]' > "$rjson"
  FM_FAKE_TH_JSON="$rjson" FM_FAKE_TH_LOG="$dlog" \
    run_reclaim "$dir/remote/home" "$fake_th:$(path_with "$JQ_ONLY" "$GIT_ONLY")" apply
  [ "$RC" -eq 0 ] || fail "hostile remote apply exited $RC: $OUT"
  [ ! -e "$pwn_marker" ] || fail "hostile --upload-pack remote executed arbitrary command!"
  [ ! -s "$dlog" ] || fail "hostile remote slot reached treehouse destroy: $(cat "$dlog")"
  printf '%s\n' "$OUT" | grep -qx "kept area=treehouse path=$rpool/3/repo reason=remote_unreadable" \
    || fail "hostile remote slot was not kept as remote_unreadable: $OUT"
  pass "hostile remote, dangling claim, leases, and TOCTOU claim race fail closed"
}

fm_test_run \
  test_usage_and_help \
  test_report_reads_docker_and_changes_nothing \
  test_docker_failure_reads_unknown \
  test_docker_buildkit_and_unparseable_df \
  test_apply_prunes_only_stopped_containers_and_build_cache \
  test_report_counts_idle_copies_and_removes_none \
  test_apply_keeps_two_idle_copies_and_skips_claims_and_refusals \
  test_apply_keeps_a_copy_whose_remote_cannot_be_read \
  test_missing_treehouse_reads_unknown \
  test_security_path_traversal_symlinks_and_malformed_json \
  test_security_hostile_remote_dangling_claim_leases_and_toctou
