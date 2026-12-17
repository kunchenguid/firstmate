#!/usr/bin/env bash
# Behavioral coverage for bin/fm-gate-fixture-lib.sh: fixtures start with
# --rm and the shard's label, a shard removes exactly its own containers when
# it exits normally, fails, or is signalled, another run that shares the
# label keeps its containers, and a memory deferral starts nothing. docker is a PATH fake that keeps a container table in a file;
# memory_pressure and sysctl are fakes for the memory start check.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-gate-fixture)
LIB="$ROOT/bin/fm-gate-fixture-lib.sh"
FAKE=$(fm_fakebin "$TMP_ROOT")
trap fm_test_cleanup EXIT

# The table holds one "<id> <label>" line per container.
cat > "$FAKE/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_DOCKER_LOG"
case "$1" in
  run)
    label=$(printf '%s\n' "$*" | sed -n 's/.*--label firstmate-task=\([^ ]*\).*/\1/p')
    n=$(( $(wc -l < "$FM_FAKE_DOCKER_TABLE") + 1 ))
    printf 'c%s %s\n' "$n" "$label" >> "$FM_FAKE_DOCKER_TABLE"
    printf 'c%s\n' "$n"
    ;;
  ps)
    want=${4#label=firstmate-task=}
    awk -v w="$want" '$2 == w { print $1 }' "$FM_FAKE_DOCKER_TABLE"
    ;;
  inspect)
    awk -v i="$4" '$1 == i { print $2; f = 1 } END { exit !f }' "$FM_FAKE_DOCKER_TABLE"
    ;;
  rm)
    shift 2
    for id in "$@"; do
      awk -v i="$id" '$1 != i' "$FM_FAKE_DOCKER_TABLE" > "$FM_FAKE_DOCKER_TABLE.n" && mv "$FM_FAKE_DOCKER_TABLE.n" "$FM_FAKE_DOCKER_TABLE"
    done
    ;;
esac
SH
cat > "$FAKE/memory_pressure" <<'SH'
#!/usr/bin/env bash
printf 'System-wide memory free percentage: %s%%\n' "$FM_FAKE_FREE"
SH
printf '#!/usr/bin/env bash\necho "total = 1.00M  used = 0.00M  free = 1.00M  (encrypted)"\n' > "$FAKE/sysctl"
chmod +x "$FAKE/docker" "$FAKE/memory_pressure" "$FAKE/sysctl"

H=''
new_case() {
  H=$(mktemp -d "$TMP_ROOT/case.XXXXXX")
  : > "$H/table"
  : > "$H/log"
  printf 'c900 other-shard\nc901 \nc902 shard-1\n' > "$H/table"
}

# runner <free-pct> <body>: a shard runner that sources the library, begins
# shard-1, starts two fixtures, then runs <body>. c902 carries the bare label
# an earlier run of shard-1 might have left, so it must always survive.
runner() {
  PATH="$FAKE:$BASE_PATH" FM_FAKE_DOCKER_LOG="$H/log" FM_FAKE_DOCKER_TABLE="$H/table" FM_FAKE_FREE="$1" \
    FM_TEST_SEAM=1 FM_MEMORY_GATE_OS=Darwin bash -c '
      set -eu
      . "$1"
      fm_gate_fixture_begin shard-1 || exit $?
      fm_gate_fixture_run shard-1 --name shard-1-pg pgvector/pgvector:pg16 > /dev/null
      fm_gate_fixture_run shard-1 --name shard-1-redis redis:7 > /dev/null
      eval "$2"' runner "$LIB" "$2"
}

test_fixtures_start_with_rm_and_label() {
  new_case
  runner 60 'exit 0' > /dev/null 2>&1
  assert_contains "$(cat "$H/log")" "run -d --rm --label firstmate-task=shard-1-" "a fixture starts with --rm and this run's own label"
  assert_contains "$(cat "$H/log")" "--name shard-1-pg pgvector/pgvector:pg16" "a fixture starts with --rm and the shard label"
  pass "fixtures start detached with --rm and the shard's label"
}

test_exit_removes_only_this_shard() {
  local rc
  new_case
  runner 60 'exit 0' > /dev/null 2>&1
  assert_equals "c900 other-shard
c901 
c902 shard-1" "$(cat "$H/table")" "a normal exit removes this shard's containers and no other"
  new_case
  rc=0
  runner 60 'false' > /dev/null 2>&1 || rc=$?
  assert_equals 1 "$rc" "a failing step keeps its exit status"
  assert_equals 0 "$(grep -c ' shard-1-' "$H/table")" "a failing step still removes the shard's containers"
  pass "every exit removes exactly the shard's own containers"
}

test_signal_removes_the_shard() {
  local pid i=0
  new_case
  runner 60 'echo $$ > "'"$H"'/ready.tmp"; mv "'"$H"'/ready.tmp" "'"$H"'/ready"; sleep 30 & wait' > /dev/null 2>&1 &
  while [ ! -s "$H/ready" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  [ -s "$H/ready" ] || fail "the runner never started"
  pid=$(cat "$H/ready")
  kill -TERM "$pid"
  wait 2>/dev/null || true
  assert_equals 0 "$(grep -c ' shard-1-' "$H/table")" "a TERM still removes the shard's containers"
  pass "a signalled shard removes its containers"
}

test_same_label_run_keeps_its_containers() {
  local i=0
  new_case
  runner 60 'echo hold > "'"$H"'/held.tmp"; mv "'"$H"'/held.tmp" "'"$H"'/held"; while [ ! -e "'"$H"'/go" ]; do sleep 0.1; done' > /dev/null 2>&1 &
  while [ ! -s "$H/held" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  [ -s "$H/held" ] || fail "the first run never started"
  runner 60 'exit 0' > /dev/null 2>&1
  assert_equals 2 "$(grep -c ' shard-1-' "$H/table")" "a second shard-1 run that exits leaves the first run's two fixtures"
  : > "$H/go"
  wait 2>/dev/null || true
  assert_equals 0 "$(grep -c ' shard-1-' "$H/table")" "the first run then removes its own fixtures"
  assert_contains "$(cat "$H/table")" "c902 shard-1" "a container with the bare label survives both runs"
  new_case
  # shellcheck disable=SC2016  # the runner expands it
  runner 60 'printf "c900\nc902\n" >> "$FM_GATE_FIXTURE_IDS"' > /dev/null 2>&1
  assert_equals "c900 other-shard
c901 
c902 shard-1" "$(cat "$H/table")" "a recorded id whose label is not this run's is never removed"
  pass "a run removes only the containers it started, even when another run shares its label"
}

test_memory_deferral_starts_nothing() {
  local rc=0
  new_case
  runner 20 'exit 0' > "$H/out" 2>&1 || rc=$?
  assert_equals 75 "$rc" "a memory deferral stops the shard with 75"
  assert_contains "$(cat "$H/out")" "deferred: memory: free memory 20% is under 25%" "the deferral names the memory term"
  assert_equals "" "$(cat "$H/log")" "no docker command runs after a deferral"
  pass "a shard on a host short of memory starts no fixture"
}

if [ "$#" -gt 0 ]; then
  fm_test_run "$@"
  exit 0
fi

fm_test_run \
  test_fixtures_start_with_rm_and_label \
  test_exit_removes_only_this_shard \
  test_signal_removes_the_shard \
  test_same_label_run_keeps_its_containers \
  test_memory_deferral_starts_nothing
