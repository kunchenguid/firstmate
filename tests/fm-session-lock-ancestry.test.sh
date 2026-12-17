#!/usr/bin/env bash
# tests/fm-session-lock-ancestry.test.sh - session-lock harness identity
# (bin/fm-session-lock-lib.sh).
#
# Two layers. The unit cases drive the library's own functions behind a
# deterministic fake ps, so both platforms' reporting semantics are covered from
# either host: macOS reports argv[0] in `ps -o comm=`, while procps on Linux
# reports the kernel exec name and ignores argv[0] entirely. The end-to-end cases
# run the REAL Stop auto-arm inside real process trees whose shapes differ only
# in how the per-session process is named and what its parent is. Those trees are
# orphaned before the hook fires, so the ancestry walk terminates inside the
# fixture and can never escape into the session running this suite.
# shellcheck disable=SC2016 # single quotes are deliberate: $FM_HOME and $$ expand inside the fixture child
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-session-lock-ancestry)
fm_git_identity fmtest fmtest@example.invalid

LIB="$ROOT/bin/fm-session-lock-lib.sh"

# Claude Code's native installer names the per-session executable by its version,
# so the harness identity has to survive a basename that says nothing.
CLAUDE_VERSION_DIR="$TMP_ROOT/claude-install/share/claude/versions"
mkdir -p "$CLAUDE_VERSION_DIR"
ln -s /bin/bash "$CLAUDE_VERSION_DIR/2.1.220"
VERSIONED_CLAUDE="$CLAUDE_VERSION_DIR/2.1.220"

FAKEBIN=$(fm_fakebin "$TMP_ROOT/harness-bin")
ln -s /bin/bash "$FAKEBIN/claude"
NAMED_CLAUDE="$FAKEBIN/claude"
ln -s /bin/bash "$FAKEBIN/omp"
NAMED_OMP="$FAKEBIN/omp"

# --- unit layer: identity behind a deterministic process table ---------------

# Run one library expression with <fakebin> shadowing ps. kill is stubbed so
# liveness questions are decided by the process table alone (FM_TEST_KILL_RC=1
# makes every pid dead). The suite itself may run inside a Claude session whose
# CLAUDE_CODE_SESSION_ID and CLAUDE_PID would leak into the expression, so both
# are scrubbed and only FM_TEST_SESSION_ID and FM_TEST_CLAUDE_PID reach it.
lib_eval() {  # <fakebin> <expression>
  local fakebin=$1 expr=$2
  local -a session_env=()
  [ -z "${FM_TEST_SESSION_ID:-}" ] || session_env+=("CLAUDE_CODE_SESSION_ID=$FM_TEST_SESSION_ID")
  [ -z "${FM_TEST_CLAUDE_PID:-}" ] || session_env+=("CLAUDE_PID=$FM_TEST_CLAUDE_PID")
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID ${session_env[@]+"${session_env[@]}"} \
    PATH="$fakebin:$PATH" bash -c "
    . \"\$0\"
    kill() { return \${FM_TEST_KILL_RC:-0}; }
    fm_pid_is_secondary_thread() { return 1; }
    $expr
  " "$LIB"
}

test_version_named_session_is_identified_on_both_platforms() {
  local dir fakebin shape got
  dir="$TMP_ROOT/version-named"
  fakebin=$(fm_fakebin "$dir")
  mkdir -p "$dir/state"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) field=$2; shift 2 ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
case "$pid:$field:${FM_TEST_CLAUDE_SHAPE:-linux}" in
  700:comm=:linux) printf '%s\n' '2.1.220' ;;
  700:args=:linux) printf '%s\n' '/opt/claude/versions/2.1.220 --resume' ;;
  700:comm=:macos) printf '%s\n' '/Users/u/.local/share/claude/versions/2.1.220' ;;
  700:args=:macos) printf '%s\n' '/Users/u/.local/share/claude/versions/2.1.220 --resume' ;;
  700:ppid=:*) printf '%s\n' 1 ;;
  *:comm=:*) printf '%s\n' bash ;;
  *:args=:*) printf '%s\n' 'bash /repo/bin/fm-claude-stop-autoarm.sh' ;;
  *:ppid=:*) printf '%s\n' 700 ;;
esac
SH
  chmod +x "$fakebin/ps"
  printf '700\n' > "$dir/state/.lock"

  for shape in linux macos; do
    got=$(FM_TEST_CLAUDE_SHAPE="$shape" lib_eval "$fakebin" 'fm_harness_ancestry_pid') \
      || fail "$shape: the version-named session was not found in the ancestry at all"
    [ "$got" = 700 ] || fail "$shape: ancestry resolved '$got', expected the version-named session pid 700"
    FM_TEST_CLAUDE_SHAPE="$shape" lib_eval "$fakebin" 'fm_harness_pid_alive 700' \
      || fail "$shape: a live version-named session was not recognized as a harness"
    FM_TEST_CLAUDE_SHAPE="$shape" lib_eval "$fakebin" "fm_session_lock_owned_by_self '$dir/state'" \
      || fail "$shape: the session holding the lock did not recognize itself as the owner"
  done
  pass "session-lock: a version-named Claude Code session is identified from its install path and argv[0]"
}

# A harness that is pid 1 of its own PID namespace - a container, or the
# `codex sandbox` this shape was verified in - used to be invisible: the walk
# stopped as soon as the NEXT pid was 1, so the one process that identifies the
# session was never examined and the session could not recognize its own lock.
# The Claude desktop app launches Code sessions through its own version-named
# executable under ~/.claude/remote/ccd-cli/: a bare version (2.1.275) or a
# version plus a build hash (2.1.346-eefd72e12a7e). No path component is a
# harness name, so before this an app-started primary refused the fleet lock.
test_desktop_app_ccd_cli_session_is_identified() {
  local dir fakebin shape got decoy
  dir="$TMP_ROOT/ccd-cli"
  fakebin=$(fm_fakebin "$dir")
  mkdir -p "$dir/state"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) field=$2; shift 2 ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
case "$pid:$field:${FM_TEST_CCD_SHAPE:-hashed}" in
  750:comm=:hashed) printf '%s\n' '2.1.346-eefd72e12a7e' ;;
  750:args=:hashed) printf '%s\n' '/home/u/.claude/remote/ccd-cli/2.1.346-eefd72e12a7e --output-format stream-json' ;;
  750:comm=:bare) printf '%s\n' '/Users/u/.claude/remote/ccd-cli/2.1.275' ;;
  750:args=:bare) printf '%s\n' '/Users/u/.claude/remote/ccd-cli/2.1.275 --output-format stream-json' ;;
  750:ppid=:*) printf '%s\n' 1 ;;
  *:comm=:*) printf '%s\n' bash ;;
  *:args=:*) printf '%s\n' 'bash /repo/bin/fm-claude-stop-autoarm.sh' ;;
  *:ppid=:*) printf '%s\n' 750 ;;
esac
SH
  chmod +x "$fakebin/ps"
  printf '750\n' > "$dir/state/.lock"

  for shape in hashed bare; do
    got=$(FM_TEST_CCD_SHAPE="$shape" lib_eval "$fakebin" 'fm_harness_ancestry_pid') \
      || fail "$shape: the desktop-app session was not found in the ancestry at all"
    [ "$got" = 750 ] || fail "$shape: ancestry resolved '$got', expected the app session pid 750"
    FM_TEST_CCD_SHAPE="$shape" lib_eval "$fakebin" 'fm_harness_pid_alive 750' \
      || fail "$shape: a live desktop-app session was not recognized as a harness"
    FM_TEST_CCD_SHAPE="$shape" lib_eval "$fakebin" "fm_session_lock_owned_by_self '$dir/state'" \
      || fail "$shape: the app session holding the lock did not recognize itself as the owner"
  done

  for decoy in \
      /tmp/ccd-cli/1.2 \
      /tmp/x/ccd-cli/1.2/other \
      /home/u/remote/ccd-cli/2.1.275 \
      /home/u/.claude/remote/ccd-cli/2.1.275/extra \
      /home/u/.claude/remote/ccd-cli/2.1.275-beta \
      /home/u/.claude/remote/ccd-cli/2.1.275- \
      /home/u/.claude/remote/ccd-cli/2.1.275-ab-cd \
      /home/u/.claude/remote/ccd-cli/2.1. \
      /home/u/.claude/remote/ccd-cli/.2.1 \
      /home/u/.claude/remote/ccd-cli/server \
      /home/u/.claude/remote/ccd-cli/-eefd72e \
      /home/u/.claude/hooks/notify.sh; do
    if lib_eval "$fakebin" "fm_harness_path_name '$decoy' >/dev/null"; then
      fail "ccd-cli: '$decoy' was wrongly identified as a harness"
    fi
  done
  pass "session-lock: a Claude desktop-app session is identified from its ccd-cli install path"
}

test_harness_at_namespace_pid1_is_examined() {
  local dir fakebin got
  dir="$TMP_ROOT/namespace-pid1"
  fakebin=$(fm_fakebin "$dir")
  mkdir -p "$dir/state"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) field=$2; shift 2 ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
case "$pid:$field" in
  1:comm=) printf '%s\n' "${FM_TEST_PID1_COMM:-claude}" ;;
  1:args=) printf '%s\n' "${FM_TEST_PID1_COMM:-claude}" ;;
  1:ppid=) printf '%s\n' 0 ;;
  *:comm=) printf '%s\n' bash ;;
  *:args=) printf '%s\n' 'bash /repo/bin/fm-watch.sh' ;;
  *:ppid=) printf '%s\n' 1 ;;
esac
SH
  chmod +x "$fakebin/ps"
  printf '1\n' > "$dir/state/.lock"

  # Non-vacuity: with a host-shaped pid 1 the same table must find nothing, so
  # this case cannot pass by the walk matching everything it reaches.
  if FM_TEST_PID1_COMM=systemd lib_eval "$fakebin" 'fm_harness_ancestry_pid' >/dev/null 2>&1; then
    fail "a host-shaped pid 1 was read as a harness process"
  fi

  got=$(lib_eval "$fakebin" 'fm_harness_ancestry_pid') \
    || fail "the harness at namespace pid 1 was not found in the ancestry at all"
  [ "$got" = 1 ] || fail "ancestry resolved '$got', expected the namespace harness pid 1"
  lib_eval "$fakebin" "fm_session_lock_owned_by_self '$dir/state'" \
    || fail "the session holding the lock at namespace pid 1 did not recognize itself as the owner"
  pass "session-lock: a harness that is pid 1 of its own namespace is examined, not skipped"
}

# On macOS's case-insensitive filesystem a primary started by typing `Claude`
# runs with comm and args both exactly `Claude`, no path, so the harness name
# match has to ignore case or the session can never take its own lock.
test_capitalized_claude_launch_is_identified() {
  local dir fakebin got
  dir="$TMP_ROOT/capitalized-claude"
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) field=$2; shift 2 ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
case "$pid:$field" in
  700:comm=|700:args=) printf '%s\n' Claude ;;
  700:ppid=) printf '%s\n' 1 ;;
  *:comm=) printf '%s\n' bash ;;
  *:args=) printf '%s\n' 'bash /repo/bin/fm-claude-stop-autoarm.sh' ;;
  *:ppid=) printf '%s\n' 700 ;;
esac
SH
  chmod +x "$fakebin/ps"

  got=$(lib_eval "$fakebin" 'fm_harness_ancestry_pid') \
    || fail "a primary launched as 'Claude' was not found in the ancestry at all"
  [ "$got" = 700 ] || fail "ancestry resolved '$got', expected the 'Claude' session pid 700"
  got=$(lib_eval "$fakebin" "fm_harness_process_matches Claude Claude && printf '%s' \"\$FM_HARNESS_IS_CLAUDE\"") \
    || fail "a process named 'Claude' was not matched as a harness"
  [ "$got" = 1 ] || fail "a process named 'Claude' was not classified as Claude (FM_HARNESS_IS_CLAUDE=$got)"
  pass "session-lock: a primary launched as 'Claude' is identified and classified as Claude"
}

test_bun_run_omp_is_identified_on_both_platforms() {
  local comm fakebin
  fakebin=$(fm_fakebin "$TMP_ROOT/bun-omp")
  # macOS reports the executable path in comm, procps on Linux the exec name.
  for comm in bun /Users/u/.bun/bin/bun /opt/homebrew/bin/bun; do
    lib_eval "$fakebin" "fm_harness_process_matches '$comm' 'bun /Users/u/.bun/bin/omp'" \
      || fail "$comm running the omp launcher must be identified"
    if lib_eval "$fakebin" "fm_harness_process_matches '$comm' 'bun /Users/u/.bun/bin/ompd'"; then
      fail "$comm running ompd was identified as a harness"
    fi
  done
  pass "session-lock: a bun-run omp script is identified under both platforms' comm reporting"
}

test_ordinary_paths_are_never_harness_processes() {
  local dir fakebin shape
  dir="$TMP_ROOT/ordinary-paths"
  fakebin=$(fm_fakebin "$dir")
  mkdir -p "$dir/state"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) field=$2; shift 2 ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
case "$pid:$field:${FM_TEST_PATH_SHAPE:-hookdir}" in
  810:comm=:hookdir) printf '%s\n' '/home/u/.claude/hooks/notify.sh' ;;
  810:args=:hookdir) printf '%s\n' '/home/u/.claude/hooks/notify.sh --quiet' ;;
  810:comm=:piprefix) printf '%s\n' '/opt/pipeline/bin/runner' ;;
  810:args=:piprefix) printf '%s\n' '/opt/pipeline/bin/runner --once' ;;
  810:ppid=:*) printf '%s\n' 1 ;;
  *:comm=:*) printf '%s\n' bash ;;
  *:args=:*) printf '%s\n' 'bash /repo/bin/fm-watch-arm.sh' ;;
  *:ppid=:*) printf '%s\n' 810 ;;
esac
SH
  chmod +x "$fakebin/ps"
  printf '810\n' > "$dir/state/.lock"

  # Identity may be read from an executable path, but only from whole path
  # components: anything merely living under ~/.claude, and any component that
  # merely starts with a harness name, must stay outside the harness identity.
  for shape in hookdir piprefix; do
    if FM_TEST_PATH_SHAPE="$shape" lib_eval "$fakebin" 'fm_harness_ancestry_pid'; then
      fail "$shape: an ordinary script path was treated as a harness process"
    fi
    if FM_TEST_PATH_SHAPE="$shape" lib_eval "$fakebin" 'fm_harness_pid_alive 810'; then
      fail "$shape: an ordinary script path passed the harness-liveness predicate"
    fi
    if FM_TEST_PATH_SHAPE="$shape" lib_eval "$fakebin" "fm_session_lock_owned_by_self '$dir/state'"; then
      fail "$shape: an ordinary script path claimed the home's session lock"
    fi
  done
  pass "session-lock: ordinary script paths under a harness directory are not harness processes"
}

test_harness_beyond_a_gap_never_owns_the_lock() {
  local dir fakebin got
  dir="$TMP_ROOT/gap"
  fakebin=$(fm_fakebin "$dir")
  mkdir -p "$dir/state"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) field=$2; shift 2 ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
case "$pid:$field" in
  900:comm=) printf '%s\n' claude ;;
  900:args=) printf '%s\n' 'claude' ;;
  900:ppid=) printf '%s\n' 910 ;;
  910:comm=) printf '%s\n' bash ;;
  910:args=) printf '%s\n' 'bash tests/run.sh' ;;
  910:ppid=) printf '%s\n' 920 ;;
  920:comm=) printf '%s\n' claude ;;
  920:args=) printf '%s\n' 'claude' ;;
  920:ppid=) printf '%s\n' 1 ;;
  *:comm=) printf '%s\n' bash ;;
  *:args=) printf '%s\n' bash ;;
  *:ppid=) printf '%s\n' 900 ;;
esac
SH
  chmod +x "$fakebin/ps"

  got=$(lib_eval "$fakebin" 'fm_harness_ancestry_pid') || fail "the contiguous harness run was not resolved"
  [ "$got" = 900 ] || fail "ancestry crossed a non-harness gap, resolved '$got' instead of 900"
  printf '920\n' > "$dir/state/.lock"
  if lib_eval "$fakebin" "fm_session_lock_owned_by_self '$dir/state'"; then
    fail "an unrelated harness beyond a non-harness gap was accepted as this session's lock owner"
  fi
  printf '900\n' > "$dir/state/.lock"
  lib_eval "$fakebin" "fm_session_lock_owned_by_self '$dir/state'" \
    || fail "the contiguous harness run did not recognize its own lock"
  pass "session-lock: ownership stops at the first non-harness gap above the contiguous run"
}

test_competing_version_named_session_is_seen_as_live() {
  local dir fakebin
  dir="$TMP_ROOT/competing"
  fakebin=$(fm_fakebin "$dir")
  mkdir -p "$dir/state"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) field=$2; shift 2 ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
case "$pid:$field" in
  600:comm=) printf '%s\n' '2.1.220' ;;
  600:args=) printf '%s\n' '/opt/claude/versions/2.1.220' ;;
  600:ppid=) printf '%s\n' 1 ;;
  650:comm=) printf '%s\n' claude ;;
  650:args=) printf '%s\n' claude ;;
  650:ppid=) printf '%s\n' 1 ;;
  *:comm=) printf '%s\n' bash ;;
  *:args=) printf '%s\n' bash ;;
  *:ppid=) printf '%s\n' 650 ;;
esac
SH
  chmod +x "$fakebin/ps"
  # pid 600 is a different live session that holds the lock; this process
  # descends from 650 instead. Treating 600 as dead would let this session
  # reclaim a live competitor's home.
  printf '600\n' > "$dir/state/.lock"
  if lib_eval "$fakebin" "fm_session_lock_owned_by_self '$dir/state'"; then
    fail "a lock held outside this ancestry was claimed as this session's own"
  fi
  lib_eval "$fakebin" 'fm_harness_pid_alive 600' \
    || fail "a live competing version-named session was classified as a dead lock owner"
  pass "session-lock: a live version-named session holding the lock is not mistaken for a stale owner"
}

# A recorded owner pid can come back after a reboot as a thread id inside some
# other live process: kill -0 accepts it, ps names nothing, and the identity
# read fails. That id owns nothing, so the stale lock must be reclaimable, while
# a real live thread-group leader still blocks whether or not its identity can
# be read. Real processes, real kill, real /proc; Linux-only by construction.
test_thread_id_of_a_live_process_is_not_a_lock_owner() {
  local dir fakebin holder tidfile tid leader rc got
  dir="$TMP_ROOT/thread-id-owner"
  mkdir -p "$dir"
  if ! command -v python3 >/dev/null 2>&1 || [ ! -r "/proc/$$/status" ]; then
    pass "session-lock: thread-id owner case skipped (needs python3 and Linux /proc)"
    return 0
  fi
  tidfile="$dir/tid"
  python3 -c '
import sys, threading, time
def hold():
    with open(sys.argv[1] + ".tmp", "w") as f:
        f.write(str(threading.get_native_id()))
    import os; os.rename(sys.argv[1] + ".tmp", sys.argv[1])
    time.sleep(120)
threading.Thread(target=hold, daemon=True).start()
time.sleep(120)
' "$tidfile" &
  holder=$!
  until [ -s "$tidfile" ] || ! kill -0 "$holder" 2>/dev/null; do sleep 0.1; done
  tid=$(cat "$tidfile" 2>/dev/null)
  case $tid in ''|*[!0-9]*) kill "$holder" 2>/dev/null; fail "the thread fixture did not report a thread id" ;; esac
  # Prove the divergence the case depends on, so it cannot pass vacuously.
  [ "$tid" != "$holder" ] || { kill "$holder"; fail "the fixture thread id equals its process id"; }
  kill -0 "$tid" 2>/dev/null || { kill "$holder"; fail "kill -0 refused the live thread id, so the case proves nothing"; }
  rc=0
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID bash -c '. "$0"; fm_session_lock_pid_blocks_reclaim "$1"' "$LIB" "$tid" || rc=$?
  [ "$rc" = 1 ] || { kill "$holder"; fail "a thread id of a live process blocked reclaim of a stale lock (rc=$rc)"; }
  got=$(env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID bash -c '. "$0"; fm_session_lock_pid_verdict "$1"; printf %s "$FM_SESSION_LOCK_PID_VERDICT"' "$LIB" "$tid")
  [ "$got" = dead ] || { kill "$holder"; fail "a thread id of a live process was classified '$got', expected dead"; }
  # The leader of that same process is a live owner whose identity is
  # unreadable behind a ps that names nothing: it must still block.
  fakebin=$(fm_fakebin "$dir/bin")
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/ps"
  chmod +x "$fakebin/ps"
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID PATH="$fakebin:$PATH" \
    bash -c '. "$0"; fm_session_lock_pid_blocks_reclaim "$1"' "$LIB" "$holder" \
    || { kill "$holder"; fail "a live thread-group leader with an unreadable identity was reclaimable"; }
  kill "$holder" 2>/dev/null
  wait "$holder" 2>/dev/null
  # A live leader with a readable harness identity still blocks. On TERM it
  # stops and reaps its own sleep child so no process outlives the case.
  "$NAMED_CLAUDE" -c 'sleep 120 & child=$!; trap "kill \$child; wait \$child; exit 0" TERM; wait "$child"' &
  leader=$!
  sleep 0.2
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID bash -c '. "$0"; fm_session_lock_pid_blocks_reclaim "$1"' "$LIB" "$leader" \
    || { kill "$leader"; fail "a live harness thread-group leader was reclaimable"; }
  kill "$leader" 2>/dev/null
  wait "$leader" 2>/dev/null
  pass "session-lock: a thread id of a live process is reclaimable while a live leader still blocks"
}

# A background Claude session's process table. The hook fires inside
# `claude bg-spare` (710), whose parent is `claude bg-pty-host` (720). With the
# transient daemon gone the pty-host is reparented to launchd, so the contiguous
# claude-named run from the hook ends at 720 and the live front-end 700 that
# holds the lock is no longer an ancestor at all. FM_TEST_DAEMON_PRESENT=1 puts
# the daemon (730) back between 720 and 700: the healthy topology.
write_background_session_ps() {  # <fakebin>
  cat > "$1/ps" <<'SH'
#!/usr/bin/env bash
set -u
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) field=$2; shift 2 ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
case "$pid:$field:${FM_TEST_DAEMON_PRESENT:-0}" in
  700:comm=:*) printf '%s\n' claude ;;
  700:args=:*) printf '%s\n' 'claude --resume' ;;
  700:ppid=:*) printf '%s\n' 1 ;;
  730:comm=:*) printf '%s\n' claude ;;
  730:args=:*) printf '%s\n' 'claude daemon run --origin transient' ;;
  730:ppid=:*) printf '%s\n' 700 ;;
  720:comm=:*) printf '%s\n' 'claude bg-pty-host' ;;
  720:args=:*) printf '%s\n' 'claude bg-pty-host /tmp/pty.sock 120 40 -- claude --bg-spare' ;;
  720:ppid=:1) printf '%s\n' 730 ;;
  720:ppid=:*) printf '%s\n' 1 ;;
  710:comm=:*) printf '%s\n' 'claude bg-spare' ;;
  710:args=:*) printf '%s\n' 'claude bg-spare /tmp/claim.sock' ;;
  710:ppid=:*) printf '%s\n' 720 ;;
  *:comm=:*) printf '%s\n' bash ;;
  *:args=:*) printf '%s\n' 'bash /repo/bin/fm-claude-stop-autoarm.sh' ;;
  *:ppid=:*) printf '%s\n' 710 ;;
esac
SH
  chmod +x "$1/ps"
}

owned() {  # <fakebin> <state>
  lib_eval "$1" "fm_session_lock_owned_by_self '$2'"
}

foreign_owner() {  # <fakebin> <state>  -> prints the foreign pid
  lib_eval "$1" "fm_session_lock_foreign_owner_live '$2' && printf '%s' \"\$FM_SESSION_LOCK_FOREIGN_OWNER_PID\""
}

test_same_session_id_owns_a_recycled_background_chain() {
  local dir fakebin state got
  dir="$TMP_ROOT/background-session"
  fakebin=$(fm_fakebin "$dir")
  state="$dir/state"
  mkdir -p "$state"
  write_background_session_ps "$fakebin"
  printf '700\n' > "$state/.lock"
  printf 'S1\n' > "$state/.lock-session"

  # The divergence itself, so none of the verdicts below can be vacuous: with
  # the daemon gone the front-end is not an ancestor, with it back it is.
  if lib_eval "$fakebin" 'fm_harness_ancestry_pids' | grep -qx 700; then
    fail "the recycled chain still reached the front-end, so the id cases would prove nothing"
  fi
  FM_TEST_DAEMON_PRESENT=1 lib_eval "$fakebin" 'fm_harness_ancestry_pids' | grep -qx 700 \
    || fail "the healthy chain did not reach the front-end"

  # 1. The session's own id from its model-loop process: owned, not foreign.
  FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=710 owned "$fakebin" "$state" \
    || fail "the same session's trusted id did not own the lock after the helper chain was recycled"
  if FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=710 foreign_owner "$fakebin" "$state" >/dev/null; then
    fail "the session's own live front-end was reported as a foreign owner despite the matching id"
  fi
  # 2. A different id: the existing refusal, naming the live owner.
  if FM_TEST_SESSION_ID=S2 FM_TEST_CLAUDE_PID=710 owned "$fakebin" "$state"; then
    fail "a different session id claimed a live owner's lock"
  fi
  got=$(FM_TEST_SESSION_ID=S2 FM_TEST_CLAUDE_PID=710 foreign_owner "$fakebin" "$state") \
    || fail "a different session id did not see the live owner as foreign"
  [ "$got" = 700 ] || fail "the foreign owner pid was '$got', expected 700"
  # 3. The trust gate: the right id carried by a CLAUDE_PID outside the run.
  if FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=700 owned "$fakebin" "$state"; then
    fail "an id whose CLAUDE_PID is outside the current Claude run was trusted"
  fi
  FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=700 foreign_owner "$fakebin" "$state" >/dev/null \
    || fail "an untrusted id suppressed the foreign-owner verdict"
  printf 'S1:x\n' > "$state/.lock-session"
  FM_TEST_SESSION_ID='S1:x' FM_TEST_CLAUDE_PID=710 owned "$fakebin" "$state" \
    || fail "a trusted id containing a colon did not own the lock"
  if FM_TEST_SESSION_ID='S1:x' FM_TEST_CLAUDE_PID=710 foreign_owner "$fakebin" "$state" >/dev/null; then
    fail "a matching id containing a colon was reported as a foreign owner"
  fi
  printf 'S1\r' > "$state/.lock-session"
  if FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=710 owned "$fakebin" "$state"; then
    fail "a recorded id containing a carriage return was treated as a session id"
  fi
  FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=710 foreign_owner "$fakebin" "$state" >/dev/null \
    || fail "a carriage-return sidecar suppressed the foreign-owner verdict"
  printf 'S1\n' > "$state/.lock-session"
  # 4. No id at all: the legacy ancestry verdict, unchanged.
  if owned "$fakebin" "$state"; then
    fail "with no session id the recycled chain claimed the lock"
  fi
  foreign_owner "$fakebin" "$state" >/dev/null \
    || fail "with no session id the live owner was not reported as foreign"
  # 5. The healthy chain owns by ancestry whatever the environment says.
  FM_TEST_DAEMON_PRESENT=1 FM_TEST_SESSION_ID=S2 FM_TEST_CLAUDE_PID=710 owned "$fakebin" "$state" \
    || fail "ancestry membership lost to a different session id"
  FM_TEST_DAEMON_PRESENT=1 owned "$fakebin" "$state" \
    || fail "ancestry membership lost with no session id"
  if FM_TEST_DAEMON_PRESENT=1 FM_TEST_SESSION_ID=S2 FM_TEST_CLAUDE_PID=710 foreign_owner "$fakebin" "$state" >/dev/null; then
    fail "an ancestor was reported as a foreign owner"
  fi
  # 6. Never fail open: no sidecar, a symlinked sidecar, and a dead recorded pid
  # are all ancestry-only, so the dead one is left for the ordinary reclaim.
  rm -f "$state/.lock-session"
  if FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=710 owned "$fakebin" "$state"; then
    fail "a lock with no recorded session id was owned through the environment id"
  fi
  printf 'S1\n' > "$dir/elsewhere"
  ln -s "$dir/elsewhere" "$state/.lock-session"
  if FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=710 owned "$fakebin" "$state"; then
    fail "a symlinked sidecar was trusted"
  fi
  rm -f "$state/.lock-session"
  printf 'S1\n' > "$state/.lock-session"
  if FM_TEST_KILL_RC=1 FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=710 owned "$fakebin" "$state"; then
    fail "a same-session lock whose recorded pid is dead was owned instead of left for reclaim"
  fi
  pass "session-lock: a trusted same-session id keeps owning a recycled background chain, and nothing weaker does"
}

test_anchor_pid_is_the_model_loop_process_only_for_a_trusted_id() {
  local dir fakebin got
  dir="$TMP_ROOT/background-anchor"
  fakebin=$(fm_fakebin "$dir")
  write_background_session_ps "$fakebin"

  got=$(FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=710 lib_eval "$fakebin" 'fm_session_lock_anchor_pid') \
    || fail "no anchor pid was resolved for a trusted id"
  [ "$got" = 710 ] || fail "a trusted id anchored '$got', expected the model-loop process 710"
  got=$(lib_eval "$fakebin" 'fm_session_lock_anchor_pid') || fail "no anchor pid was resolved without an id"
  [ "$got" = 720 ] || fail "without an id the anchor was '$got', expected the outermost pid 720"
  got=$(FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=700 lib_eval "$fakebin" 'fm_session_lock_anchor_pid') \
    || fail "no anchor pid was resolved for an untrusted id"
  [ "$got" = 720 ] || fail "an untrusted id anchored '$got', expected the outermost pid 720"
  got=$(FM_TEST_DAEMON_PRESENT=1 lib_eval "$fakebin" 'fm_session_lock_anchor_pid') \
    || fail "no anchor pid was resolved for the healthy chain"
  [ "$got" = 700 ] || fail "the healthy chain without an id anchored '$got', expected the outermost pid 700"
  got=$(FM_TEST_DAEMON_PRESENT=1 FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=710 lib_eval "$fakebin" 'fm_session_lock_anchor_pid') \
    || fail "no anchor pid was resolved for the healthy chain with a trusted id"
  [ "$got" = 710 ] || fail "the healthy chain with a trusted id anchored '$got', expected 710 rather than the front-end"
  pass "session-lock: a trusted id anchors the lock on the model-loop process, anything else on the outermost pid"
}

# --- Cygwin / Git-for-Windows layer ------------------------------------------
#
# Both of this platform's departures are reproduced here rather than assumed, so
# these run identically on Linux and macOS CI: its ps rejects -o outright, and
# every shell it reports has its parent link severed at 1 because the real parent
# is a Windows process Cygwin cannot see.

# A fakebin whose ps behaves like Cygwin's and whose uname reports MINGW.
# The Windows-side table is supplied per case through FM_TEST_WIN_TABLE, in the
# same column order the real `ps -W` prints.
cygwin_fakebin() {  # <dir>
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/uname" <<'SH'
#!/usr/bin/env bash
printf '%s\n' 'MINGW64_NT-10.0-26200'
SH
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
for a in "$@"; do
  # Cygwin's ps has no -o option at all; it fails the whole invocation.
  [ "$a" = "-o" ] && { echo "ps: unknown option -- o" >&2; exit 1; }
done
mode=p full=0 pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -W) mode=W; shift ;;
    -f) full=1; shift ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
if [ "$mode" = W ]; then
  [ -z "${FM_TEST_WIN_PS_FAIL:-}" ] || { echo "ps: cannot read the Windows process table" >&2; exit 1; }
  printf '%s\n' '      PID    PPID    PGID     WINPID   TTY         UID    STIME COMMAND'
  [ -n "${FM_TEST_WIN_TABLE:-}" ] && printf '%s\n' "$FM_TEST_WIN_TABLE"
  exit 0
fi
# The Cygwin-side table. 700 is an MSYS-native harness; everything else is an
# ordinary shell whose parent link is severed exactly as the real ps reports it.
case "$pid" in
  700) comm='/opt/claude/versions/2.1.220'; ppid=1 ;;
  *)   comm='/usr/bin/bash'; ppid=${FM_TEST_CYG_PPID:-1} ;;
esac
if [ "$full" = 1 ]; then
  printf '%s\n' '     UID     PID    PPID  TTY        STIME COMMAND'
  printf 'u %s %s ? 00:00:00 %s\n' "$pid" "$ppid" "$comm"
else
  printf '%s\n' '      PID    PPID    PGID     WINPID   TTY         UID    STIME COMMAND'
  printf '%s %s %s 9999 ? 0 00:00:00 %s\n' "$pid" "$ppid" "$pid" "$comm"
fi
SH
  chmod +x "$fakebin/uname" "$fakebin/ps"
  printf '%s\n' "$fakebin"
}

# WINPID 7204 is the session harness. 4321 is an ordinary desktop process, and
# 5150 is the path-shaped lookalike that must never read as a harness.
WIN_TABLE='  4201508       0       0       7204  ?              0 22:24:48 C:\Users\u\.local\bin\claude.exe
  4198625       0       0       4321  ?              0 22:24:48 C:\Windows\explorer.exe
  4199454       0       0       5150  ?              0 22:24:48 C:\tools\claude-notes\helper.exe'

test_windows_session_is_identified_from_its_published_pid() {
  local dir fakebin got
  dir="$TMP_ROOT/win-published"
  fakebin=$(cygwin_fakebin "$dir")
  mkdir -p "$dir/state"
  printf 'win:7204\n' > "$dir/state/.lock"

  got=$(FM_TEST_WIN_TABLE="$WIN_TABLE" FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=7204 lib_eval "$fakebin" 'fm_harness_ancestry_pid') \
    || fail "the session was not identified at all on a severed Cygwin parent link"
  [ "$got" = 'win:7204' ] || fail "expected the tagged Windows session pid win:7204, got '$got'"
  FM_TEST_WIN_TABLE="$WIN_TABLE" FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=7204 lib_eval "$fakebin" 'fm_harness_pid_alive win:7204' \
    || fail "a live Windows-side session was classified as a dead lock owner"
  FM_TEST_WIN_TABLE="$WIN_TABLE" FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=7204 lib_eval "$fakebin" "fm_session_lock_owned_by_self '$dir/state'" \
    || fail "the session holding the lock did not recognize itself as the owner"
  pass "session-lock: a Windows session is identified from its published pid across the severed parent link"
}

test_windows_published_pid_is_confirmed_before_it_is_trusted() {
  local dir fakebin
  dir="$TMP_ROOT/win-unconfirmed"
  fakebin=$(cygwin_fakebin "$dir")
  mkdir -p "$dir/state"

  # A published pid is a claim. Each of these shapes must be discarded rather
  # than bound: a process that is gone, one that is not a harness at all, and a
  # path that merely contains the harness name inside a longer component.
  for claimed in 9999 4321 5150; do
    if FM_TEST_WIN_TABLE="$WIN_TABLE" FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID="$claimed" lib_eval "$fakebin" 'fm_harness_ancestry_pid'; then
      fail "published pid $claimed was bound as this session's harness without confirmation"
    fi
    if FM_TEST_WIN_TABLE="$WIN_TABLE" lib_eval "$fakebin" "fm_harness_pid_alive win:$claimed"; then
      fail "published pid $claimed passed the harness-liveness predicate"
    fi
  done
  pass "session-lock: a published Windows pid is confirmed against the process table before it is trusted"
}

test_windows_pid_is_never_resolved_as_a_cygwin_pid() {
  local dir fakebin
  dir="$TMP_ROOT/win-namespace"
  fakebin=$(cygwin_fakebin "$dir")
  mkdir -p "$dir/state"

  # 700 is a harness in the CYGWIN table and absent from the Windows one. The
  # two namespaces overlap numerically, so resolving a tagged pid through the
  # local table would bind a home to whatever unrelated process holds that
  # number - which is exactly what the tag exists to prevent.
  FM_TEST_WIN_TABLE="$WIN_TABLE" lib_eval "$fakebin" 'fm_harness_pid_alive 700' \
    || fail "fixture is vacuous: pid 700 must be a live harness in the Cygwin table"
  if FM_TEST_WIN_TABLE="$WIN_TABLE" lib_eval "$fakebin" 'fm_harness_pid_alive win:700'; then
    fail "a tagged Windows pid was resolved against the Cygwin process table"
  fi
  pass "session-lock: a tagged Windows pid is never resolved against the Cygwin process table"
}

test_a_published_identity_is_accepted_by_the_gates_that_read_the_lock() {
  local dir fakebin identity
  dir="$TMP_ROOT/win-identity-gates"
  fakebin=$(cygwin_fakebin "$dir")
  mkdir -p "$dir/state"

  # The identity a session writes into the lock is read back by gates spread
  # across several scripts - startup-completion recording and its clear/compact
  # validation, the deferred network sweeps, and the Stop auto-arm. Each one
  # asks only "is this value a usable identity", and each answered that with its
  # own numeric test, so introducing a second identity shape made every one of
  # them silently read a valid holder as malformed. The visible cost was a
  # completion record that was never written, which reads as "startup never
  # finished" and repeats the whole sequence on every clear or compact. One
  # predicate owns the question so a third shape can never split them again.
  identity=$(FM_TEST_WIN_TABLE="$WIN_TABLE" FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=7204 lib_eval "$fakebin" 'fm_harness_ancestry_pid') \
    || fail "fixture is vacuous: no identity was published to gate on"
  lib_eval "$fakebin" "fm_session_pid_valid '$identity'" \
    || fail "the identity '$identity' this session publishes is rejected by the gates that read it back"

  # A local pid stays equally valid: the Windows shape is additional, not a
  # replacement, and the same predicate serves both platforms.
  lib_eval "$fakebin" 'fm_session_pid_valid 700' \
    || fail "an ordinary local pid was rejected as an invalid lock identity"

  # Still fail closed on the shapes a torn or hand-edited lock produces, and on
  # a bare tag carrying no pid at all.
  for bad in '' 'win:' 'win:abc' 'win:7abc' 'win:7 x' 'win:-1' 'abc' '70 0' '-1'; do
    if lib_eval "$fakebin" "fm_session_pid_valid '$bad'"; then
      fail "the malformed lock value '$bad' was accepted as a usable identity"
    fi
  done
  pass "session-lock: a published identity is accepted by every gate that reads the lock"
}

test_windows_tagged_holder_is_a_live_foreign_owner() {
  local dir fakebin table got
  dir="$TMP_ROOT/win-foreign-owner"
  fakebin=$(cygwin_fakebin "$dir")
  mkdir -p "$dir/state"
  printf 'win:7204\n' > "$dir/state/.lock"
  # A second live session, 7300, reads the home held by the live session 7204.
  table="$WIN_TABLE
  4201600       0       0       7300  ?              0 22:30:00 C:\Users\u\.local\bin\claude.exe"

  got=$(FM_TEST_WIN_TABLE="$table" FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=7300 foreign_owner "$fakebin" "$dir/state") \
    || fail "a live tagged lock holder was not seen as a foreign owner by a second session"
  [ "$got" = 'win:7204' ] || fail "expected foreign owner win:7204, got '$got'"
  if FM_TEST_WIN_TABLE="$table" FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=7204 foreign_owner "$fakebin" "$dir/state" >/dev/null; then
    fail "the tagged lock holder read its own lock as foreign"
  fi

  got=$(FM_TEST_WIN_TABLE="$table" lib_eval "$fakebin" \
    "fm_session_lock_inspect '$dir/state'; printf '%s %s %s' \"\$FM_LOCK_INSPECT_STATE\" \"\$FM_LOCK_INSPECT_PID\" \"\$FM_LOCK_INSPECT_LIVE_HARNESS\"")
  [ "$got" = 'held win:7204 true' ] || fail "a live tagged holder was not inspected as held: '$got'"

  # A holder that is not a harness, or whose table cannot be read, is never a
  # live foreign owner. Inspection then matches the local-pid contract: a holder
  # absent from a readable table is stale, a live non-harness is unknown with no
  # live harness, and an unreadable table stays fully unknown.
  for gone in 9999 4321; do
    printf 'win:%s\n' "$gone" > "$dir/state/.lock"
    if FM_TEST_WIN_TABLE="$table" FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=7300 foreign_owner "$fakebin" "$dir/state" >/dev/null; then
      fail "an unverifiable tagged holder win:$gone was reported as a live foreign owner"
    fi
  done
  printf 'win:9999\n' > "$dir/state/.lock"
  got=$(FM_TEST_WIN_TABLE="$table" lib_eval "$fakebin" \
    "fm_session_lock_inspect '$dir/state'; printf '%s %s' \"\$FM_LOCK_INSPECT_STATE\" \"\$FM_LOCK_INSPECT_LIVE_HARNESS\"")
  [ "$got" = 'stale false' ] || fail "a tagged holder absent from the Windows table was classified as '$got', not stale"
  printf 'win:4321\n' > "$dir/state/.lock"
  got=$(FM_TEST_WIN_TABLE="$table" lib_eval "$fakebin" \
    "fm_session_lock_inspect '$dir/state'; printf '%s %s' \"\$FM_LOCK_INSPECT_STATE\" \"\$FM_LOCK_INSPECT_LIVE_HARNESS\"")
  [ "$got" = 'unknown false' ] || fail "a live non-harness tagged holder was classified as '$got'"
  printf 'win:9999\n' > "$dir/state/.lock"
  got=$(FM_TEST_WIN_PS_FAIL=1 FM_TEST_WIN_TABLE="$table" lib_eval "$fakebin" \
    "fm_session_lock_inspect '$dir/state'; printf '%s %s' \"\$FM_LOCK_INSPECT_STATE\" \"\$FM_LOCK_INSPECT_LIVE_HARNESS\"")
  [ "$got" = 'unknown unknown' ] || fail "a tagged holder behind an unreadable Windows table was classified as '$got'"
  pass "session-lock: a live tagged lock holder is a live foreign owner to a second Windows session"
}

test_windows_tagged_lock_acquisition_uses_the_shared_owner_verdict() {
  local dir fakebin home current_row live_table dead_table reused_table out status record
  dir="$TMP_ROOT/win-lock-acquire"
  fakebin=$(cygwin_fakebin "$dir")
  home="$dir/home"
  mkdir -p "$home/state" "$home/endpoints" "$home/bin" "$home/config"
  git init -q "$home"
  git -C "$home" commit -q --allow-empty -m fixture
  : > "$home/AGENTS.md"
  : > "$home/state/task.meta"
  current_row='  4201600       0       0       7300  ?              0 22:30:00 C:\Users\u\.local\bin\claude.exe'
  live_table="$WIN_TABLE
$current_row"
  dead_table=$current_row
  reused_table="  4201508       0       0       7204  ?              0 22:24:48 C:\\Windows\\explorer.exe
$current_row"

  attempt_lock() {  # <caller-pid> <session-id> <windows-table> <table-fails> <local-ppid>
    local caller_pid=$1 caller_session=$2 table=$3 table_fails=$4 local_ppid=$5
    local -a assignments=()
    assignments+=("PATH=$fakebin:$PATH" "FM_HOME=$home" "FM_TEST_WIN_TABLE=$table")
    [ -z "$local_ppid" ] || assignments+=("FM_TEST_CYG_PPID=$local_ppid")
    [ -z "$caller_pid" ] || assignments+=("CLAUDE_PID=$caller_pid" "CLAUDE_CODE_SESSION_ID=$caller_session")
    [ "$table_fails" != 1 ] || assignments+=("FM_TEST_WIN_PS_FAIL=1")
    env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID -u FM_TEST_WIN_PS_FAIL -u FM_TEST_CYG_PPID \
      "${assignments[@]}" "$ROOT/bin/fm-lock.sh"
  }
  attempt_hook() {  # <script-name> <payload>
    local script=$1 payload=$2
    printf '%s' "$payload" | env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID \
      -u FM_TEST_WIN_PS_FAIL -u FM_TEST_CYG_PPID -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS \
      PATH="$fakebin:$PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" \
      FM_TEST_WIN_TABLE="$live_table" CLAUDE_PID=7300 CLAUDE_CODE_SESSION_ID=S2 \
      "$ROOT/bin/$script"
  }

  printf 'win:7204\n' > "$home/state/.lock"
  printf 'S1\n' > "$home/state/.lock-session"
  if out=$(attempt_lock 7300 S2 "$live_table" 0 '' 2>&1); then status=0; else status=$?; fi
  [ "$status" -eq 1 ] || fail "fm-lock.sh acquired a live tagged harness lock: $out"
  case "$out" in *'another live firstmate session holds the lock'*) ;; *) fail "live tagged owner refusal was not reported: $out" ;; esac
  [ "$(cat "$home/state/.lock")" = 'win:7204' ] || fail "a live tagged owner lock was replaced"

  if out=$(attempt_hook fm-claude-stop-autoarm.sh '' 2>&1); then status=0; else status=$?; fi
  [ "$status" -eq 0 ] || fail "Stop recovery did not stand down for a live tagged owner: $out"
  [ "$(cat "$home/state/.lock")" = 'win:7204' ] || fail "Stop recovery replaced a live tagged owner lock"
  if out=$(attempt_hook fm-turnend-guard-cursor.sh '{"loop_count":0,"session_id":"S2"}' 2>&1); then status=0; else status=$?; fi
  [ "$status" -eq 0 ] || fail "turn-end recovery did not stand down for a live tagged owner: $out"
  [ "$(cat "$home/state/.lock")" = 'win:7204' ] || fail "turn-end recovery replaced a live tagged owner lock"

  printf 'win:7204\n' > "$home/state/.lock"
  printf 'S1\n' > "$home/state/.lock-session"
  if out=$(attempt_lock '' '' "$live_table" 1 700 2>&1); then status=0; else status=$?; fi
  [ "$status" -eq 1 ] || fail "fm-lock.sh acquired through an unreadable Windows process table: $out"
  [ "$(cat "$home/state/.lock")" = 'win:7204' ] || fail "an unreadable Windows table allowed the tagged owner lock to be replaced"

  printf 'win:7204\n' > "$home/state/.lock"
  printf 'S1\n' > "$home/state/.lock-session"
  if out=$(attempt_lock 7300 S2 "$dead_table" 0 '' 2>&1); then status=0; else status=$?; fi
  [ "$status" -eq 0 ] || fail "fm-lock.sh refused a tagged owner absent from the Windows table: $out"
  [ "$(cat "$home/state/.lock")" = 'win:7300' ] || fail "a dead tagged owner was not replaced by the current session"

  printf 'win:7204\n' > "$home/state/.lock"
  printf 'S1\n' > "$home/state/.lock-session"
  if out=$(attempt_lock 7300 S2 "$reused_table" 0 '' 2>&1); then status=0; else status=$?; fi
  [ "$status" -eq 0 ] || fail "fm-lock.sh refused a reused tagged pid naming a non-harness: $out"
  [ "$(cat "$home/state/.lock")" = 'win:7300' ] || fail "a reused non-harness pid was not reclaimed"

  for record in '' '   ' not-a-pid 0 00 000 0000 win: win:7abc; do
    printf '%s\n' "$record" > "$home/state/.lock"
    printf 'S1\n' > "$home/state/.lock-session"
    if out=$(attempt_lock 7300 S2 "$dead_table" 0 '' 2>&1); then status=0; else status=$?; fi
    [ "$status" -eq 0 ] || fail "fm-lock.sh refused non-owner record '$record': $out"
    [ "$(cat "$home/state/.lock")" = 'win:7300' ] || fail "non-owner record '$record' was not replaced"
  done
  pass "session-lock: fm-lock.sh protects valid tagged owners and reclaims dead or malformed records"
}

test_windows_published_pid_needs_its_claude_session_id() {
  local dir fakebin got
  dir="$TMP_ROOT/win-session-id"
  fakebin=$(cygwin_fakebin "$dir")
  mkdir -p "$dir/state"

  # CLAUDE_PID is inherited by every process a Claude pane starts, so on its
  # own it names a live Claude without proving this process belongs to it.
  if FM_TEST_WIN_TABLE="$WIN_TABLE" FM_TEST_CLAUDE_PID=7204 lib_eval "$fakebin" 'fm_harness_ancestry_pid' >/dev/null; then
    fail "a published Claude pid without its session id was bound as this session's harness"
  fi
  got=$(FM_TEST_WIN_TABLE="$WIN_TABLE" FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=7204 lib_eval "$fakebin" 'fm_session_lock_trusted_session_id') \
    || fail "the session id published with a confirmed Windows Claude pid was not trusted"
  [ "$got" = S1 ] || fail "expected the trusted session id S1, got '$got'"
  got=$(FM_TEST_WIN_TABLE="$WIN_TABLE" FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=7204 lib_eval "$fakebin" 'fm_session_lock_anchor_pid') \
    || fail "no anchor pid was resolved for a Windows session with its id"
  [ "$got" = 'win:7204' ] || fail "a trusted Windows session anchored '$got', expected the tagged pid win:7204"
  pass "session-lock: a published Windows Claude pid is accepted only with its session id"
}

test_windows_clear_rekeys_the_lock_under_the_same_pid() {
  local dir fakebin home out
  dir="$TMP_ROOT/win-clear-rekey"
  fakebin=$(cygwin_fakebin "$dir")
  home="$dir/home"
  mkdir -p "$home/state"

  win_lock() {  # <session-id>
    env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID PATH="$fakebin:$PATH" \
      FM_TEST_WIN_TABLE="$WIN_TABLE" FM_HOME="$home" \
      CLAUDE_PID=7204 CLAUDE_CODE_SESSION_ID="$1" "$ROOT/bin/fm-lock.sh" 2>&1
  }
  out=$(win_lock S1) || fail "the Windows session could not acquire its lock: $out"
  [ "$(cat "$home/state/.lock")" = 'win:7204' ] || fail "the lock names '$(cat "$home/state/.lock")', not win:7204"
  [ "$(cat "$home/state/.lock-session" 2>/dev/null)" = S1 ] \
    || fail "the Windows session did not record its session id beside the lock"

  # /clear keeps the Claude process, so CLAUDE_PID stays while the session id
  # changes. As on POSIX the session keeps its lock and the sidecar is re-keyed.
  out=$(win_lock S2) || fail "the Windows session was refused its own lock after /clear: $out"
  [ "$(cat "$home/state/.lock")" = 'win:7204' ] || fail "the /clear re-key rewrote the lock to '$(cat "$home/state/.lock")'"
  [ "$(cat "$home/state/.lock-session")" = S2 ] || fail "the /clear re-key did not record the new session id"
  FM_TEST_WIN_TABLE="$WIN_TABLE" FM_TEST_SESSION_ID=S2 FM_TEST_CLAUDE_PID=7204 owned "$fakebin" "$home/state" \
    || fail "the Windows session did not own its lock after /clear"
  if FM_TEST_WIN_TABLE="$WIN_TABLE" FM_TEST_SESSION_ID=S2 FM_TEST_CLAUDE_PID=7204 foreign_owner "$fakebin" "$home/state" >/dev/null; then
    fail "the Windows session read its own lock as foreign after /clear"
  fi
  pass "session-lock: a Windows /clear keeps the lock and re-keys its session id"
}

test_tagged_lock_is_inert_off_windows() {
  local dir fakebin state got value
  dir="$TMP_ROOT/win-tag-off-windows"
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/uname" <<'SH'
#!/usr/bin/env bash
printf '%s\n' Linux
SH
  # Answers ps -W as if a live Windows harness held the lock, so only the
  # platform gate can keep the tag from being honored.
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
printf '%s\n' '      PID    PPID    PGID     WINPID   TTY         UID    STIME COMMAND'
printf '%s\n' '  4201508       0       0       7204  ?              0 22:24:48 C:\Users\u\.local\bin\claude.exe'
SH
  chmod +x "$fakebin/uname" "$fakebin/ps"
  state="$dir/state"
  mkdir -p "$state"
  printf 'win:7204\n' > "$state/.lock"

  for value in 'win:7204' 'win:7abc'; do
    if lib_eval "$fakebin" "fm_session_pid_valid '$value'"; then
      fail "the Windows-tagged value '$value' was accepted off Windows"
    fi
  done
  if FM_TEST_SESSION_ID=S1 FM_TEST_CLAUDE_PID=7204 lib_eval "$fakebin" "fm_session_lock_owned_by_self '$state'"; then
    fail "a Windows-tagged lock was owned off Windows"
  fi
  if foreign_owner "$fakebin" "$state" >/dev/null; then
    fail "a Windows-tagged lock was reported as a live foreign owner off Windows"
  fi
  got=$(lib_eval "$fakebin" "fm_session_lock_inspect '$state'; printf '%s' \"\$FM_LOCK_INSPECT_STATE\"")
  [ "$got" = unknown ] || fail "a Windows-tagged lock off Windows was classified as '$got', not unknown"
  pass "session-lock: a Windows-tagged lock stays inert off Windows"
}

test_windows_task_lease_follows_a_tagged_lock_holder() {
  local dir fakebin home out status table
  local -x PI_CODING_AGENT=true
  dir="$TMP_ROOT/win-lease"
  fakebin=$(cygwin_fakebin "$dir")
  home="$dir/home"
  mkdir -p "$home/state"
  printf 'win:7204\n' > "$home/state/.lock"

  # The supervising actor's lease names the tagged session that holds the lock,
  # so it stays live while that session does and the other actor is refused.
  env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID -u FM_LEASE_HOLDER_PID PATH="$fakebin:$PATH" \
    FM_TEST_WIN_TABLE="$WIN_TABLE" FM_HOME="$home" FM_SUPERVISION_ACTOR=branch \
    "$ROOT/bin/fm-lease.sh" claim task-1 --actor branch || fail "branch lease claim failed under a tagged lock"
  out=$(cut -f2 "$home/state/.lease-task-1")
  [ "$out" = 'win:7204' ] || fail "the lease recorded holder '$out', not the tagged lock holder win:7204"
  out=$(env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID -u FM_LEASE_HOLDER_PID PATH="$fakebin:$PATH" \
    FM_TEST_WIN_TABLE="$WIN_TABLE" FM_HOME="$home" FM_SUPERVISION_ACTOR=main \
    "$ROOT/bin/fm-lease.sh" claim task-1 2>&1)
  status=$?
  [ "$status" -eq 6 ] || fail "the other actor's claim over a live tagged lease exited $status, not 6: $out"

  # Once the tagged holder is gone from the Windows table, the lease is stale.
  env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID -u FM_LEASE_HOLDER_PID PATH="$fakebin:$PATH" \
    FM_TEST_WIN_TABLE='' FM_HOME="$home" FM_SUPERVISION_ACTOR=main \
    "$ROOT/bin/fm-lease.sh" claim task-1 || fail "a lease whose tagged holder exited still blocked the other actor"

  # A caller-supplied tagged holder naming a live harness is taken whole ahead
  # of the lock holder, never as its digits; a dead one falls back to the lock.
  table="$WIN_TABLE
  4201600       0       0       7300  ?              0 22:24:48 C:\Users\u\.local\bin\claude.exe"
  rm -f "$home/state/.lease-task-1"
  env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID PATH="$fakebin:$PATH" \
    FM_TEST_WIN_TABLE="$table" FM_HOME="$home" FM_SUPERVISION_ACTOR=branch \
    FM_LEASE_HOLDER_PID=win:7300 \
    "$ROOT/bin/fm-lease.sh" claim task-1 --actor branch || fail "branch lease claim failed with a tagged FM_LEASE_HOLDER_PID"
  out=$(cut -f2 "$home/state/.lease-task-1")
  [ "$out" = 'win:7300' ] || fail "a caller-supplied tagged holder was recorded as '$out', not win:7300"
  rm -f "$home/state/.lease-task-1"
  env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID PATH="$fakebin:$PATH" \
    FM_TEST_WIN_TABLE="$WIN_TABLE" FM_HOME="$home" FM_SUPERVISION_ACTOR=branch \
    FM_LEASE_HOLDER_PID=win:7300 \
    "$ROOT/bin/fm-lease.sh" claim task-1 --actor branch || fail "branch lease claim failed with a dead tagged FM_LEASE_HOLDER_PID"
  out=$(cut -f2 "$home/state/.lease-task-1")
  [ "$out" = 'win:7204' ] || fail "a dead caller-supplied tagged holder was recorded as '$out', not the lock holder win:7204"
  pass "session-lock: a task lease follows a live tagged lock holder and goes stale when it exits"
}

test_cygwin_ps_without_o_still_resolves_a_local_harness() {
  local dir fakebin got
  dir="$TMP_ROOT/cygwin-local"
  fakebin=$(cygwin_fakebin "$dir")
  mkdir -p "$dir/state"

  # An MSYS-native harness lives in the same process table as this shell, so it
  # must resolve through the ordinary walk and stay an untagged pid. This is
  # what proves the walk survives a ps with no -o option at all.
  got=$(FM_TEST_CYG_PPID=700 FM_TEST_WIN_TABLE="$WIN_TABLE" FM_TEST_CLAUDE_PID=7204 \
    lib_eval "$fakebin" 'fm_harness_ancestry_pid') \
    || fail "a harness in the local process table was not resolved when ps rejected -o"
  [ "$got" = 700 ] || fail "expected the untagged local harness pid 700, got '$got'"
  pass "session-lock: a harness in the local process table resolves untagged when ps has no -o option"
}

# --- end-to-end layer: the real Stop auto-arm in real process trees ----------

install_autoarm_scripts() {
  local dir=$1
  mkdir -p "$dir/bin"
  cp "$ROOT/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-claude-stop-autoarm.sh"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$dir/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-supervision-lib.sh" "$dir/bin/fm-supervision-lib.sh"
  cp "$ROOT/bin/fm-wake-lib.sh" "$dir/bin/fm-wake-lib.sh"
  cp "$ROOT/bin/fm-path-lib.sh" "$dir/bin/fm-path-lib.sh"
  cp "$ROOT/bin/fm-session-lock-lib.sh" "$dir/bin/fm-session-lock-lib.sh"
  cp "$ROOT/bin/fm-omp-process-lib.sh" "$dir/bin/fm-omp-process-lib.sh"
  cp "$ROOT/bin/fm-agy-process-lib.sh" "$dir/bin/fm-agy-process-lib.sh"
  cp "$ROOT/bin/fm-cursor-lib.sh" "$dir/bin/fm-cursor-lib.sh"
  # Launch probe sibling of fm-cursor-lib.sh; keep it next to the copy so a
  # fixture that ever verifies an executable does not source a missing file.
  cp "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/fm-timeout-lib.sh"
  cp "$ROOT/bin/fm-hook-host-lib.sh" "$dir/bin/fm-hook-host-lib.sh"
  cp "$ROOT/bin/fm-lock.sh" "$dir/bin/fm-lock.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$dir/bin/fm-supervision-engine-lib.sh"
  chmod +x "$dir/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-lock.sh"
  # The fixture arm written here stands in for the watcher arm, so the home opts out
  # of the supervision host a Claude home otherwise runs by default.
  mkdir -p "$dir/config"
  : > "$dir/config/supervision-host-off"
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
echo "$$" >> "$FM_HOME/state/arm-ran"
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-win actionable\n'
exit 0
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
}

# A primary home with one task in flight, so the hook's scope and supervision-need
# gates both pass and only identity decides the outcome.
make_primary_home() {  # <dir>
  local dir=$1
  mkdir -p "$dir/state"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  : > "$dir/state/task.meta"
  install_autoarm_scripts "$dir"
  # The process that fires the hook records its own pid as the session lock
  # owner, exactly as a real session does at session start.
  cat > "$dir/session.sh" <<'SH'
#!/usr/bin/env bash
if [ "${FM_FIXTURE_ORPHAN_HERE:-0}" = 1 ]; then
  i=0
  while [ "$i" -lt 200 ] && [ "$(ps -o ppid= -p $$ 2>/dev/null | tr -d ' ')" != 1 ]; do
    sleep 0.05
    i=$((i + 1))
  done
fi
printf '%s\n' "$$" > "$FM_HOME/state/session-pid"
printf '%s\n' "$$" > "$FM_HOME/state/.lock"
"$FM_HOME/bin/fm-claude-stop-autoarm.sh" </dev/null > "$FM_HOME/state/hook.out" 2>&1
printf '%s\n' "$?" > "$FM_HOME/state/hook.rc"
SH
  cat > "$dir/daemon.sh" <<'SH'
#!/usr/bin/env bash
i=0
while [ "$i" -lt 200 ] && [ "$(ps -o ppid= -p $$ 2>/dev/null | tr -d ' ')" != 1 ]; do
  sleep 0.05
  i=$((i + 1))
done
printf '%s\n' "$$" > "$FM_HOME/state/daemon-pid"
"$FM_SESSION_BIN" "$FM_HOME/session.sh"
exit 0
SH
  chmod +x "$dir/session.sh" "$dir/daemon.sh"
}

# Start the fixture tree detached from this suite's own process tree: the
# launcher exits immediately, so the tree is reparented to init and the ancestry
# walk terminates inside the fixture. Returns once the hook has recorded its exit
# code.
run_fixture_tree() {  # <dir> <session-bin> [<daemon-bin>]
  local dir=$1 session_bin=$2 daemon_bin=${3:-} i
  if [ -n "$daemon_bin" ]; then
    env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
      FM_HOME="$dir" FM_SESSION_BIN="$session_bin" FM_FIXTURE_ORPHAN_HERE=0 \
      bash -c '"$0" "$1" &' "$daemon_bin" "$dir/daemon.sh"
  else
    env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
      FM_HOME="$dir" FM_FIXTURE_ORPHAN_HERE=1 \
      bash -c '"$0" "$1" &' "$session_bin" "$dir/session.sh"
  fi
  i=0
  while [ "$i" -lt 400 ] && [ ! -s "$dir/state/hook.rc" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$dir/state/hook.rc" ] || fail "the fixture hook never finished"
}

hook_rc() {
  tr -d '[:space:]' < "$1/state/hook.rc"
}

epoch_outcome() {
  sed -n 's/^.*outcome=\([a-z][a-z]*\) .*$/\1/p' "$1/state/.claude-autoarm-epoch" 2>/dev/null || true
}

test_e2e_version_named_session_claims_the_home() {
  local dir
  dir="$TMP_ROOT/e2e-version-named"
  make_primary_home "$dir"
  run_fixture_tree "$dir" "$VERSIONED_CLAUDE"
  expect_code 2 "$(hook_rc "$dir")" "a version-named session must claim its home and rewake"
  [ -e "$dir/state/arm-ran" ] || fail "supervision never armed for a version-named session"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "no claim was recorded, got: $(epoch_outcome "$dir")"
  pass "session-lock e2e: a version-named session claims the home and arms supervision"
}

test_e2e_daemon_parented_session_claims_the_home() {
  local dir session_pid daemon_pid lock_after
  dir="$TMP_ROOT/e2e-daemon-parented"
  make_primary_home "$dir"
  run_fixture_tree "$dir" "$NAMED_CLAUDE" "$NAMED_CLAUDE"
  session_pid=$(tr -d '[:space:]' < "$dir/state/session-pid")
  daemon_pid=$(tr -d '[:space:]' < "$dir/state/daemon-pid")
  [ -n "$session_pid" ] && [ "$session_pid" != "$daemon_pid" ] \
    || fail "fixture did not produce a distinct daemon and session: session=$session_pid daemon=$daemon_pid"
  lock_after=$(tr -d '[:space:]' < "$dir/state/.lock")
  expect_code 2 "$(hook_rc "$dir")" "a session parented by a harness-named daemon must claim its home and rewake"
  [ -e "$dir/state/arm-ran" ] || fail "supervision never armed for a daemon-parented session"
  [ "$lock_after" = "$session_pid" ] || fail "the session lock moved off the session: expected $session_pid, got $lock_after"
  pass "session-lock e2e: a session parented by a harness-named daemon claims the home and arms supervision"
}

test_e2e_daemon_parented_version_named_session_keeps_its_lock() {
  local dir session_pid daemon_pid lock_after
  dir="$TMP_ROOT/e2e-daemon-version-named"
  make_primary_home "$dir"
  run_fixture_tree "$dir" "$VERSIONED_CLAUDE" "$NAMED_CLAUDE"
  session_pid=$(tr -d '[:space:]' < "$dir/state/session-pid")
  daemon_pid=$(tr -d '[:space:]' < "$dir/state/daemon-pid")
  lock_after=$(tr -d '[:space:]' < "$dir/state/.lock")
  [ "$lock_after" != "$daemon_pid" ] \
    || fail "the live session's lock was reclaimed as stale and rewritten to the shared daemon pid $daemon_pid"
  [ "$lock_after" = "$session_pid" ] || fail "the session lock moved off the session: expected $session_pid, got $lock_after"
  expect_code 2 "$(hook_rc "$dir")" "a version-named session under a daemon must claim its home and rewake"
  [ -e "$dir/state/arm-ran" ] || fail "supervision never armed for a version-named daemon-parented session"
  pass "session-lock e2e: a version-named session under a harness-named daemon keeps its own lock"
}

# --- end-to-end layer: a background session whose helper chain is recycled ---
#
# The topology the four issue reports (#3902, #2314, #3398, #4066) recorded with
# real process listings: a front-end that acquired the lock, a transient daemon
# under it, the pty-host the daemon spawned, and the bg-spare inside the pty-host
# that runs the model loop and therefore fires every hook. Every fixture process
# is the fake claude, so the ancestry walk sees a contiguous claude-named run
# exactly as in production, and the tree is orphaned before use. The daemon is
# then ended while the front-end stays alive - the recycling that breaks the run
# above the pty-host - and the spare fires the real Stop auto-arm, the real
# turn-end guard, and the real lock script once per phase under a chosen hook
# environment, recording every verdict for the assertions below.

BG_FIXTURE_PIDS=()
reap_background_fixture() {
  local pid
  for pid in ${BG_FIXTURE_PIDS[@]+"${BG_FIXTURE_PIDS[@]}"}; do
    kill -TERM "$pid" 2>/dev/null || true
  done
}
trap 'reap_background_fixture; fm_test_cleanup' EXIT

make_background_session_home() {  # <dir>
  local dir=$1
  mkdir -p "$dir/state"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  : > "$dir/state/task.meta"
  # The whole bin, because the real turn-end guard composes far more of it than
  # the auto-arm alone; only the arm is replaced by the recording stub above.
  cp -R "$ROOT/bin" "$dir/bin"
  install_autoarm_scripts "$dir"
  # Every fixture script ends in an explicit exit so bash can never tail-exec the
  # script under test in place of the fake claude, which would collapse the
  # chain the assertions depend on.
  cat > "$dir/frontend.sh" <<'SH'
#!/usr/bin/env bash
i=0
while [ "$i" -lt 200 ] && [ "$(ps -o ppid= -p $$ 2>/dev/null | tr -d ' ')" != 1 ]; do
  sleep 0.05
  i=$((i + 1))
done
printf '%s\n' "$$" > "$FM_HOME/state/frontend-pid"
CLAUDE_CODE_SESSION_ID=S1 CLAUDE_PID=$$ "$FM_HOME/bin/fm-lock.sh" > "$FM_HOME/state/frontend-lock.out" 2>&1
printf '%s\n' "$?" > "$FM_HOME/state/frontend-lock.rc"
"$FM_FIXTURE_CLAUDE" "$FM_HOME/daemon.sh" &
disown
while [ ! -e "$FM_HOME/state/stop-frontend" ]; do sleep 0.05; done
exit 0
SH
  cat > "$dir/daemon.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" > "$FM_HOME/state/daemon-pid"
exec -a 'claude bg-pty-host' "$FM_FIXTURE_CLAUDE" "$FM_HOME/ptyhost.sh" &
while :; do sleep 0.1; done
exit 0
SH
  cat > "$dir/ptyhost.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" > "$FM_HOME/state/ptyhost-pid"
exec -a 'claude bg-spare' "$FM_FIXTURE_CLAUDE" "$FM_HOME/spare.sh" &
while [ ! -e "$FM_HOME/state/stop-spare" ]; do sleep 0.1; done
exit 0
SH
  cat > "$dir/spare.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" > "$FM_HOME/state/spare-pid"
n=1
while [ ! -e "$FM_HOME/state/stop-spare" ]; do
  req="$FM_HOME/state/fire-$n"
  if [ -f "$req" ]; then
    out="$FM_HOME/state/phase-$n"
    mkdir -p "$out"
    unset CLAUDE_CODE_SESSION_ID CLAUDE_PID
    # shellcheck disable=SC1090
    . "$req"
    ( . "$FM_HOME/bin/fm-session-lock-lib.sh" && fm_harness_ancestry_pids ) > "$out/ancestry" 2>/dev/null
    printf '%s\n' '{"session_id":"fixture","stop_hook_active":true}' \
      | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$out/hook.out" 2>&1
    printf '%s\n' "$?" > "$out/hook.rc"
    printf '%s\n' '{"session_id":"fixture","stop_hook_active":true}' \
      | "$FM_HOME/bin/fm-turnend-guard.sh" --claude > "$out/guard.out" 2>&1
    printf '%s\n' "$?" > "$out/guard.rc"
    "$FM_HOME/bin/fm-lock.sh" > "$out/lock.out" 2>&1
    printf '%s\n' "$?" > "$out/lock.rc"
    cp "$FM_HOME/state/.lock" "$out/lock-after"
    [ ! -e "$FM_HOME/state/.lock-session" ] || cp "$FM_HOME/state/.lock-session" "$out/session-after"
    : > "$out/done"
    n=$((n + 1))
  fi
  sleep 0.05
done
exit 0
SH
  chmod +x "$dir/frontend.sh" "$dir/daemon.sh" "$dir/ptyhost.sh" "$dir/spare.sh"
}

wait_for_file() {  # <path> <what>
  local i=0
  while [ "$i" -lt 400 ] && [ ! -s "$1" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$1" ] || fail "background-session fixture never produced $2"
}

fire_phase() {  # <dir> <n> <hook-environment-script>
  local dir=$1 n=$2
  printf '%s\n' "$3" > "$dir/state/fire-$n.tmp"
  mv "$dir/state/fire-$n.tmp" "$dir/state/fire-$n"
  wait_for_file "$dir/state/phase-$n/hook.rc" "phase $n"
  local i=0
  while [ "$i" -lt 400 ] && [ ! -e "$dir/state/phase-$n/done" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -e "$dir/state/phase-$n/done" ] || fail "background-session fixture never finished phase $n"
}

phase_value() {  # <dir> <n> <file>
  tr -d '[:space:]' < "$1/state/phase-$2/$3"
}

arm_count() {  # <dir>
  [ -e "$1/state/arm-ran" ] || { printf '0'; return; }
  wc -l < "$1/state/arm-ran" | tr -d ' '
}

# The recycled chain must still be treated as the owner: arm, no diagnostic,
# lock accepted, line 1 naming <expected-lock-pid>, and the sidecar either
# byte-identical to the one the owner wrote or, when <expected-session-id> is
# given, re-keyed to that id. An owned actionable close records two arm
# invocations - the foreground arm plus the handling successor the hook starts
# before the rewake - so the cumulative <expected-arms> grows by two for every
# owned phase.
expect_phase_owned() {  # <dir> <n> <expected-arms> <expected-lock-pid> <label> [<expected-session-id>]
  local dir=$1 n=$2 arms=$3 lock_pid=$4 label=$5 session_id=${6:-}
  expect_code 2 "$(phase_value "$dir" "$n" hook.rc)" "$label: the Stop auto-arm did not rewake"
  [ "$(arm_count "$dir")" = "$arms" ] || fail "$label: expected $arms arm(s), got $(arm_count "$dir")"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "$label: no rewake claim was recorded, got: $(epoch_outcome "$dir")"
  expect_code 0 "$(phase_value "$dir" "$n" guard.rc)" "$label: the turn-end guard did not allow the stop"
  if grep -q 'OWNED BY ANOTHER LIVE SESSION' "$dir/state/phase-$n/guard.out"; then
    fail "$label: the turn-end guard took the foreign-owner exit: $(cat "$dir/state/phase-$n/guard.out")"
  fi
  expect_code 0 "$(phase_value "$dir" "$n" lock.rc)" "$label: fm-lock.sh refused the session's own lock: $(cat "$dir/state/phase-$n/lock.out")"
  [ "$(phase_value "$dir" "$n" lock-after)" = "$lock_pid" ] \
    || fail "$label: lock line 1 is $(phase_value "$dir" "$n" lock-after), expected $lock_pid"
  if [ -n "$session_id" ]; then
    [ "$(phase_value "$dir" "$n" session-after)" = "$session_id" ] \
      || fail "$label: the session sidecar names $(phase_value "$dir" "$n" session-after), expected $session_id"
  else
    cmp -s "$dir/state/phase-$n/session-after" "$dir/sidecar-initial" \
      || fail "$label: the session sidecar is not byte-identical to the one the owner wrote"
  fi
}

# Not the owner: no arm, the guard's foreign-owner diagnostic naming the live
# owner, and the lock refusal naming both the owner pid and its recorded id.
expect_phase_foreign() {  # <dir> <n> <expected-arms> <owner-pid> <label>
  local dir=$1 n=$2 arms=$3 owner=$4 label=$5
  expect_code 0 "$(phase_value "$dir" "$n" hook.rc)" "$label: the Stop auto-arm did not stand down"
  [ "$(arm_count "$dir")" = "$arms" ] || fail "$label: a non-owner armed: $(arm_count "$dir") arm(s), expected $arms"
  expect_code 0 "$(phase_value "$dir" "$n" guard.rc)" "$label: a non-owner Stop did not end safely"
  grep -q "OWNED BY ANOTHER LIVE SESSION.*lock owner pid $owner" "$dir/state/phase-$n/guard.out" \
    || fail "$label: the guard did not report the live owner $owner: $(cat "$dir/state/phase-$n/guard.out")"
  expect_code 1 "$(phase_value "$dir" "$n" lock.rc)" "$label: fm-lock.sh accepted a lock this session does not own"
  grep -q "another live firstmate session holds the lock (pid $owner, session S1)" "$dir/state/phase-$n/lock.out" \
    || fail "$label: the refusal did not name the owner pid and recorded session: $(cat "$dir/state/phase-$n/lock.out")"
  [ "$(phase_value "$dir" "$n" lock-after)" = "$owner" ] || fail "$label: a non-owner rewrote the lock"
}

test_e2e_background_session_keeps_its_lock_across_a_recycled_chain() {
  local dir frontend daemon ptyhost spare i
  dir="$TMP_ROOT/e2e-background-session"
  make_background_session_home "$dir"
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    FM_HOME="$dir" FM_FIXTURE_CLAUDE="$NAMED_CLAUDE" FM_POLL=1 FM_HEARTBEAT=999999 \
    FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=0 \
    bash -c '"$0" "$1" &' "$NAMED_CLAUDE" "$dir/frontend.sh"
  wait_for_file "$dir/state/frontend-lock.rc" "the front-end's lock result"
  wait_for_file "$dir/state/spare-pid" "the bg-spare"
  frontend=$(tr -d '[:space:]' < "$dir/state/frontend-pid")
  daemon=$(tr -d '[:space:]' < "$dir/state/daemon-pid")
  ptyhost=$(tr -d '[:space:]' < "$dir/state/ptyhost-pid")
  spare=$(tr -d '[:space:]' < "$dir/state/spare-pid")
  BG_FIXTURE_PIDS+=("$frontend" "$daemon" "$ptyhost" "$spare")
  expect_code 0 "$(tr -d '[:space:]' < "$dir/state/frontend-lock.rc")" "the front-end could not acquire the lock: $(cat "$dir/state/frontend-lock.out")"
  [ "$(tr -d '[:space:]' < "$dir/state/.lock")" = "$frontend" ] \
    || fail "the front-end's lock names $(cat "$dir/state/.lock"), expected its own pid $frontend"
  [ "$(tr -d '[:space:]' < "$dir/state/.lock-session")" = S1 ] \
    || fail "the front-end did not record its trusted session id beside the lock"
  cp "$dir/state/.lock-session" "$dir/sidecar-initial"

  # Phase 1: the healthy contiguous chain, the session's own id.
  fire_phase "$dir" 1 'export CLAUDE_CODE_SESSION_ID=S1; export CLAUDE_PID=$$'
  grep -qx "$frontend" "$dir/state/phase-1/ancestry" || fail "the healthy chain did not reach the front-end"
  expect_phase_owned "$dir" 1 2 "$frontend" "healthy chain"

  # Recycle the bridge: the daemon ends, the pty-host is reparented to init, and
  # the front-end that holds the lock stays alive.
  kill -TERM "$daemon"
  i=0
  while [ "$i" -lt 200 ] && { kill -0 "$daemon" 2>/dev/null || [ "$(ps -o ppid= -p "$ptyhost" 2>/dev/null | tr -d ' ')" != 1 ]; }; do
    sleep 0.05
    i=$((i + 1))
  done
  [ "$(ps -o ppid= -p "$ptyhost" 2>/dev/null | tr -d ' ')" = 1 ] || fail "the pty-host was not reparented to init after the daemon ended"
  kill -0 "$frontend" 2>/dev/null || fail "the front-end died with the daemon, so the recycled case cannot be exercised"

  # Phases 2-4: before the spare proves anything, a different id, the right id
  # from a CLAUDE_PID outside the run, and no id at all are each a non-owner
  # over the broken chain.
  fire_phase "$dir" 2 'export CLAUDE_CODE_SESSION_ID=S2; export CLAUDE_PID=$$'
  if grep -qx "$frontend" "$dir/state/phase-2/ancestry"; then
    fail "the recycled chain still reached the front-end, so these phases prove nothing"
  fi
  grep -qx "$spare" "$dir/state/phase-2/ancestry" || fail "the hook's ancestry lost its own spare"
  expect_phase_foreign "$dir" 2 2 "$frontend" "recycled chain, different session"
  fire_phase "$dir" 3 "export CLAUDE_CODE_SESSION_ID=S1; export CLAUDE_PID=$frontend"
  expect_phase_foreign "$dir" 3 2 "$frontend" "recycled chain, untrusted id"
  fire_phase "$dir" 4 ''
  expect_phase_foreign "$dir" 4 2 "$frontend" "recycled chain, no id"

  # Phase 5: the same session id over the broken chain - the reported drift. The
  # confirmation re-anchors line 1 from the live non-ancestor front-end onto the
  # spare - the model-loop process - not onto the outermost pty-host.
  fire_phase "$dir" 5 'export CLAUDE_CODE_SESSION_ID=S1; export CLAUDE_PID=$$'
  expect_phase_owned "$dir" 5 4 "$spare" "recycled chain, same session"
  [ "$spare" != "$ptyhost" ] || fail "fixture collapsed the spare into the pty-host"
  kill -0 "$frontend" 2>/dev/null || fail "the front-end exited, so the re-anchor was not over a live owner"

  # Phase 6: /clear - the same spare under a new id while the front-end that
  # first recorded the lock is still alive. Ancestry still proves ownership and
  # the sidecar is re-keyed.
  fire_phase "$dir" 6 'export CLAUDE_CODE_SESSION_ID=S2; export CLAUDE_PID=$$'
  expect_phase_owned "$dir" 6 6 "$spare" "same process after a session-id change" S2

  : > "$dir/state/stop-frontend"
  : > "$dir/state/stop-spare"
  pass "session-lock e2e: a background session keeps its lock and its supervision across a recycled helper chain and a same-process session-id change"
}

# A same-session confirmation must refresh a /clear re-key even while another
# process holds .lock.acquire. The prior-session-sweep-is-finishing refusal is
# a takeover rule and does not apply here; the confirmation waits, then writes
# the new id.
test_same_session_confirmation_refreshes_rekeyed_id_under_claim_lock() {
  local dir session_pid holder_pid confirm_pid
  dir="$TMP_ROOT/confirm-under-claim"
  mkdir -p "$dir/state"
  cat > "$dir/run.sh" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$$" > "$FM_HOME/state/session-pid"
CLAUDE_CODE_SESSION_ID=S1 CLAUDE_PID=$$ "$FM_LOCK" > "$FM_HOME/state/acquire.out" 2>&1
acquire_rc=$?
if [ "$acquire_rc" != 0 ]; then
  printf '%s\n' "$acquire_rc" > "$FM_HOME/state/acquire.rc"
  printf '%s\n' 1 > "$FM_HOME/state/confirm.rc"
  exit 1
fi
cp "$FM_HOME/state/.lock-session" "$FM_HOME/state/sidecar-after-acquire"
printf '%s\n' 0 > "$FM_HOME/state/acquire.rc"

bash -c '
  set -u
  . "$1"
  fm_lock_try_acquire "$2/.lock.acquire" || exit 1
  : > "$2/holder-ready"
  while [ ! -e "$2/release-holder" ] && [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do
    sleep 0.05
  done
  fm_lock_release "$2/.lock.acquire"
' _ "$FM_WAKE" "$FM_HOME/state" &
printf '%s\n' "$!" > "$FM_HOME/state/holder-pid"

i=0
while [ "$i" -lt 400 ] && [ ! -e "$FM_HOME/state/holder-ready" ]; do
  sleep 0.05
  i=$((i + 1))
done
if [ ! -e "$FM_HOME/state/holder-ready" ]; then
  printf '%s\n' 2 > "$FM_HOME/state/confirm.rc"
  exit 2
fi

CLAUDE_CODE_SESSION_ID=S2 CLAUDE_PID=$$ "$FM_LOCK" > "$FM_HOME/state/confirm.out" 2>&1 &
printf '%s\n' "$!" > "$FM_HOME/state/confirm-pid"

i=0
while [ "$i" -lt 20 ]; do
  sleep 0.05
  i=$((i + 1))
done

: > "$FM_HOME/state/release-holder"
wait "$(tr -d '[:space:]' < "$FM_HOME/state/confirm-pid")"
printf '%s\n' "$?" > "$FM_HOME/state/confirm.rc"
wait "$(tr -d '[:space:]' < "$FM_HOME/state/holder-pid")" || true
SH
  chmod +x "$dir/run.sh"

  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    FM_HOME="$dir" FM_LOCK="$ROOT/bin/fm-lock.sh" FM_WAKE="$ROOT/bin/fm-wake-lib.sh" \
    "$NAMED_CLAUDE" "$dir/run.sh" &
  session_pid=$!
  BG_FIXTURE_PIDS+=("$session_pid")
  wait_for_file "$dir/state/acquire.rc" "the initial lock acquisition"
  expect_code 0 "$(tr -d '[:space:]' < "$dir/state/acquire.rc")" \
    "the session could not acquire its lock: $(cat "$dir/state/acquire.out")"
  [ "$(tr -d '[:space:]' < "$dir/state/sidecar-after-acquire")" = S1 ] \
    || fail "the initial acquire did not record S1"
  wait_for_file "$dir/state/holder-pid" "the claim-lock holder pid"
  holder_pid=$(tr -d '[:space:]' < "$dir/state/holder-pid")
  BG_FIXTURE_PIDS+=("$holder_pid")
  wait_for_file "$dir/state/confirm-pid" "the same-session confirmation pid"
  confirm_pid=$(tr -d '[:space:]' < "$dir/state/confirm-pid")
  BG_FIXTURE_PIDS+=("$confirm_pid")
  wait_for_file "$dir/state/confirm.rc" "the contended confirmation result"
  wait "$session_pid" || true
  expect_code 0 "$(tr -d '[:space:]' < "$dir/state/confirm.rc")" \
    "the same-session confirmation failed while the claim lock was held: $(cat "$dir/state/confirm.out")"
  [ "$(tr -d '[:space:]' < "$dir/state/.lock-session")" = S2 ] \
    || fail "the sidecar still names $(cat "$dir/state/.lock-session"), expected the re-keyed id S2"
  [ "$(tr -d '[:space:]' < "$dir/state/.lock")" = "$(tr -d '[:space:]' < "$dir/state/session-pid")" ] \
    || fail "the confirmation rewrote lock line 1"
  grep -q 'lock acquired: harness pid' "$dir/state/confirm.out" \
    || fail "the confirmation did not report acquisition: $(cat "$dir/state/confirm.out")"
  pass "session-lock: a same-session confirmation waits for the claim lock and refreshes a re-keyed id"
}

# If another live session publishes while a confirmation is waiting on the claim
# lock, the waiter must not overwrite that session's sidecar or report success.
test_same_session_confirmation_does_not_steal_after_wait() {
  local dir session_pid holder_pid confirm_pid other_pid
  dir="$TMP_ROOT/confirm-no-steal"
  mkdir -p "$dir/state"
  cat > "$dir/run.sh" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$$" > "$FM_HOME/state/session-pid"
CLAUDE_CODE_SESSION_ID=S1 CLAUDE_PID=$$ "$FM_LOCK" > "$FM_HOME/state/acquire.out" 2>&1
acquire_rc=$?
if [ "$acquire_rc" != 0 ]; then
  printf '%s\n' "$acquire_rc" > "$FM_HOME/state/acquire.rc"
  printf '%s\n' 1 > "$FM_HOME/state/confirm.rc"
  exit 1
fi
cp "$FM_HOME/state/.lock-session" "$FM_HOME/state/sidecar-after-acquire"
printf '%s\n' 0 > "$FM_HOME/state/acquire.rc"

"$FM_CLAUDE" -c '
  printf "%s\n" "$$" > "$FM_HOME/state/other-pid"
  while [ ! -e "$FM_HOME/state/stop-other" ] && [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do
    sleep 0.05
  done
' &
printf '%s\n' "$!" > "$FM_HOME/state/other-bash-pid"
i=0
while [ "$i" -lt 400 ] && [ ! -s "$FM_HOME/state/other-pid" ]; do
  sleep 0.05
  i=$((i + 1))
done
[ -s "$FM_HOME/state/other-pid" ] || {
  printf '%s\n' 2 > "$FM_HOME/state/confirm.rc"
  exit 2
}

bash -c '
  set -u
  . "$1"
  fm_lock_try_acquire "$2/.lock.acquire" || exit 1
  : > "$2/holder-ready"
  while [ ! -e "$2/release-holder" ] && [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do
    sleep 0.05
  done
  fm_lock_release "$2/.lock.acquire"
' _ "$FM_WAKE" "$FM_HOME/state" &
printf '%s\n' "$!" > "$FM_HOME/state/holder-pid"

i=0
while [ "$i" -lt 400 ] && [ ! -e "$FM_HOME/state/holder-ready" ]; do
  sleep 0.05
  i=$((i + 1))
done
if [ ! -e "$FM_HOME/state/holder-ready" ]; then
  printf '%s\n' 2 > "$FM_HOME/state/confirm.rc"
  exit 2
fi

CLAUDE_CODE_SESSION_ID=S2 CLAUDE_PID=$$ "$FM_LOCK" > "$FM_HOME/state/confirm.out" 2>&1 &
printf '%s\n' "$!" > "$FM_HOME/state/confirm-pid"

i=0
while [ "$i" -lt 20 ]; do
  sleep 0.05
  i=$((i + 1))
done

cp "$FM_HOME/state/other-pid" "$FM_HOME/state/.lock"
printf '%s\n' OTHER > "$FM_HOME/state/.lock-session"
: > "$FM_HOME/state/release-holder"
wait "$(tr -d '[:space:]' < "$FM_HOME/state/confirm-pid")"
printf '%s\n' "$?" > "$FM_HOME/state/confirm.rc"
wait "$(tr -d '[:space:]' < "$FM_HOME/state/holder-pid")" || true
: > "$FM_HOME/state/stop-other"
wait "$(tr -d '[:space:]' < "$FM_HOME/state/other-bash-pid")" || true
SH
  chmod +x "$dir/run.sh"

  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    FM_HOME="$dir" FM_LOCK="$ROOT/bin/fm-lock.sh" FM_WAKE="$ROOT/bin/fm-wake-lib.sh" \
    FM_CLAUDE="$NAMED_CLAUDE" \
    "$NAMED_CLAUDE" "$dir/run.sh" &
  session_pid=$!
  BG_FIXTURE_PIDS+=("$session_pid")
  wait_for_file "$dir/state/acquire.rc" "the initial lock acquisition"
  expect_code 0 "$(tr -d '[:space:]' < "$dir/state/acquire.rc")" \
    "the session could not acquire its lock: $(cat "$dir/state/acquire.out")"
  wait_for_file "$dir/state/other-pid" "the other live harness pid"
  other_pid=$(tr -d '[:space:]' < "$dir/state/other-pid")
  BG_FIXTURE_PIDS+=("$other_pid")
  wait_for_file "$dir/state/holder-pid" "the claim-lock holder pid"
  holder_pid=$(tr -d '[:space:]' < "$dir/state/holder-pid")
  BG_FIXTURE_PIDS+=("$holder_pid")
  wait_for_file "$dir/state/confirm-pid" "the same-session confirmation pid"
  confirm_pid=$(tr -d '[:space:]' < "$dir/state/confirm-pid")
  BG_FIXTURE_PIDS+=("$confirm_pid")
  wait_for_file "$dir/state/confirm.rc" "the contended confirmation result"
  wait "$session_pid" || true
  [ "$(tr -d '[:space:]' < "$dir/state/confirm.rc")" != 0 ] \
    || fail "the waiter reported success after another live session published: $(cat "$dir/state/confirm.out")"
  [ "$(tr -d '[:space:]' < "$dir/state/.lock-session")" = OTHER ] \
    || fail "the waiter overwrote the other session's sidecar to $(cat "$dir/state/.lock-session")"
  [ "$(tr -d '[:space:]' < "$dir/state/.lock")" = "$other_pid" ] \
    || fail "the waiter rewrote lock line 1 off the other live session"
  grep -q "another live firstmate session holds the lock (pid $other_pid, session OTHER)" "$dir/state/confirm.out" \
    || fail "the waiter did not refuse the other live owner: $(cat "$dir/state/confirm.out")"
  pass "session-lock: a waiting confirmation does not steal another session's lock"
}

# A failed line-1 write after publishing a new id must restore the previous
# sidecar, not leave the new id beside the unclaimed pid.
test_failed_lock_write_restores_previous_sidecar() {
  local dir stale_pid
  dir="$TMP_ROOT/restore-sidecar"
  mkdir -p "$dir/state"
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    FM_HOME="$dir" FM_LOCK="$ROOT/bin/fm-lock.sh" \
    "$NAMED_CLAUDE" -c '
      CLAUDE_CODE_SESSION_ID=S1 CLAUDE_PID=$$ "$FM_LOCK" > "$FM_HOME/state/acquire.out" 2>&1
      printf "%s\n" "$?" > "$FM_HOME/state/acquire.rc"
      printf "%s\n" "$$" > "$FM_HOME/state/stale-pid"
    '
  expect_code 0 "$(tr -d '[:space:]' < "$dir/state/acquire.rc")" \
    "the first session could not acquire its lock: $(cat "$dir/state/acquire.out")"
  [ "$(tr -d '[:space:]' < "$dir/state/.lock-session")" = S1 ] \
    || fail "the first session did not record S1"
  stale_pid=$(tr -d '[:space:]' < "$dir/state/stale-pid")
  cp "$dir/state/.lock" "$dir/state/lock-before-reclaim"
  chmod a-w "$dir/state/.lock" || fail "could not make the stale lock read-only"
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    FM_HOME="$dir" FM_LOCK="$ROOT/bin/fm-lock.sh" \
    "$NAMED_CLAUDE" -c '
      CLAUDE_CODE_SESSION_ID=S2 CLAUDE_PID=$$ "$FM_LOCK" > "$FM_HOME/state/reclaim.out" 2>&1
      printf "%s\n" "$?" > "$FM_HOME/state/reclaim.rc"
    '
  chmod u+w "$dir/state/.lock" 2>/dev/null || true
  [ "$(tr -d '[:space:]' < "$dir/state/reclaim.rc")" != 0 ] \
    || fail "a read-only stale lock was overwritten: $(cat "$dir/state/reclaim.out")"
  grep -q 'cannot write session lock' "$dir/state/reclaim.out" \
    || fail "the reclaim did not fail on the lock write: $(cat "$dir/state/reclaim.out")"
  [ "$(tr -d '[:space:]' < "$dir/state/.lock-session")" = S1 ] \
    || fail "the failed reclaim left sidecar $(cat "$dir/state/.lock-session"), expected the previous id S1"
  [ "$(tr -d '[:space:]' < "$dir/state/.lock")" = "$stale_pid" ] \
    || fail "the failed reclaim rewrote lock line 1"
  cmp -s "$dir/state/lock-before-reclaim" "$dir/state/.lock" \
    || fail "the failed reclaim changed lock bytes when line 1 was unwritable"
  pass "session-lock: a failed lock write restores the previous sidecar"
}

# A failed line-1 write that had no previous sidecar must not leave the new id
# behind; the lock stays ancestry-only.
test_failed_lock_write_removes_new_sidecar_when_none_existed() {
  local dir
  dir="$TMP_ROOT/restore-absent-sidecar"
  mkdir -p "$dir/state"
  printf '1\n' > "$dir/state/.lock"
  chmod a-w "$dir/state/.lock" || fail "could not make the stale lock read-only"
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    FM_HOME="$dir" FM_LOCK="$ROOT/bin/fm-lock.sh" \
    "$NAMED_CLAUDE" -c '
      CLAUDE_CODE_SESSION_ID=S2 CLAUDE_PID=$$ "$FM_LOCK" > "$FM_HOME/state/reclaim.out" 2>&1
      printf "%s\n" "$?" > "$FM_HOME/state/reclaim.rc"
    '
  chmod u+w "$dir/state/.lock" 2>/dev/null || true
  [ "$(tr -d '[:space:]' < "$dir/state/reclaim.rc")" != 0 ] \
    || fail "a read-only stale lock was overwritten: $(cat "$dir/state/reclaim.out")"
  grep -q 'cannot write session lock' "$dir/state/reclaim.out" \
    || fail "the reclaim did not fail on the lock write: $(cat "$dir/state/reclaim.out")"
  [ ! -e "$dir/state/.lock-session" ] \
    || fail "the failed reclaim left sidecar $(cat "$dir/state/.lock-session"), expected none"
  [ "$(tr -d '[:space:]' < "$dir/state/.lock")" = 1 ] \
    || fail "the failed reclaim rewrote lock line 1"
  pass "session-lock: a failed lock write removes a newly created sidecar"
}

# A completed reclaim must keep the new id beside the new pid after the writer
# exits, so a late signal cannot unwind a verified publication.
test_verified_reclaim_keeps_new_sidecar() {
  local dir
  dir="$TMP_ROOT/verified-reclaim"
  mkdir -p "$dir/state"
  printf '1\n' > "$dir/state/.lock"
  printf 'S1\n' > "$dir/state/.lock-session"
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    FM_HOME="$dir" FM_LOCK="$ROOT/bin/fm-lock.sh" \
    "$NAMED_CLAUDE" -c '
      CLAUDE_CODE_SESSION_ID=S2 CLAUDE_PID=$$ "$FM_LOCK" > "$FM_HOME/state/reclaim.out" 2>&1
      printf "%s\n" "$?" > "$FM_HOME/state/reclaim.rc"
      printf "%s\n" "$$" > "$FM_HOME/state/new-pid"
    '
  expect_code 0 "$(tr -d '[:space:]' < "$dir/state/reclaim.rc")" \
    "the reclaim failed: $(cat "$dir/state/reclaim.out")"
  [ "$(tr -d '[:space:]' < "$dir/state/.lock-session")" = S2 ] \
    || fail "the verified reclaim left sidecar $(cat "$dir/state/.lock-session"), expected S2"
  [ "$(tr -d '[:space:]' < "$dir/state/.lock")" = "$(tr -d '[:space:]' < "$dir/state/new-pid")" ] \
    || fail "the verified reclaim did not record the new anchor pid"
  pass "session-lock: a verified reclaim keeps the new sidecar beside the new pid"
}

# A re-anchor moves leases recorded against the old live line 1 onto the new
# anchor, so the other supervision actor still cannot claim a held task.
test_reanchor_keeps_task_leases_live() {
  local dir front_pid model_pid lease_rc
  dir="$TMP_ROOT/reanchor-leases"
  mkdir -p "$dir/state"
  "$NAMED_CLAUDE" -c '
    printf "%s\n" "$$" > "$0/state/front-pid"
    while [ ! -e "$0/state/stop" ] && [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 0.05; done
  ' "$dir" &
  BG_FIXTURE_PIDS+=("$!")
  wait_for_file "$dir/state/front-pid" "the front-end pid"
  front_pid=$(tr -d '[:space:]' < "$dir/state/front-pid")
  printf '%s\n' "$front_pid" > "$dir/state/.lock"
  printf 'S1\n' > "$dir/state/.lock-session"
  printf 'branch\t%s\t100\n' "$front_pid" > "$dir/state/.lease-t1"
  printf 'main\t%s\t200\n' "$front_pid" > "$dir/state/.lease-t2"
  printf 'branch\t%s\t300\n' "$$" > "$dir/state/.lease-t3"
  cp "$dir/state/.lease-t3" "$dir/state/lease-t3-before"
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    FM_HOME="$dir" FM_LOCK="$ROOT/bin/fm-lock.sh" \
    "$NAMED_CLAUDE" -c '
      CLAUDE_CODE_SESSION_ID=S1 CLAUDE_PID=$$ "$FM_LOCK" > "$FM_HOME/state/reanchor.out" 2>&1
      printf "%s\n" "$?" > "$FM_HOME/state/reanchor.rc"
      printf "%s\n" "$$" > "$FM_HOME/state/model-pid"
      while [ ! -e "$FM_HOME/state/stop" ] && [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 0.05; done
    ' &
  BG_FIXTURE_PIDS+=("$!")
  wait_for_file "$dir/state/model-pid" "the model-loop pid"
  model_pid=$(tr -d '[:space:]' < "$dir/state/model-pid")
  expect_code 0 "$(tr -d '[:space:]' < "$dir/state/reanchor.rc")" \
    "the same-session re-anchor failed: $(cat "$dir/state/reanchor.out")"
  kill -0 "$front_pid" 2>/dev/null || fail "the front-end exited, so the lock line was never live"
  [ "$(tr -d '[:space:]' < "$dir/state/.lock")" = "$model_pid" ] \
    || fail "the re-anchor left lock line 1 at $(cat "$dir/state/.lock"), expected $model_pid"
  [ "$(cat "$dir/state/.lease-t1")" = "$(printf 'branch\t%s\t100' "$model_pid")" ] \
    || fail "the branch lease was not moved to the new anchor: $(cat "$dir/state/.lease-t1")"
  [ "$(cat "$dir/state/.lease-t2")" = "$(printf 'main\t%s\t200' "$model_pid")" ] \
    || fail "the main lease was not moved to the new anchor: $(cat "$dir/state/.lease-t2")"
  cmp -s "$dir/state/lease-t3-before" "$dir/state/.lease-t3" \
    || fail "a lease recorded against another pid changed: $(cat "$dir/state/.lease-t3")"
  env -u FM_SUPERVISION_ACTOR -u FM_LEASE_HOLDER_PID FM_HOME="$dir" \
    "$ROOT/bin/fm-lease.sh" claim t1 > "$dir/state/main-claim.out" 2>&1
  lease_rc=$?
  expect_code 6 "$lease_rc" "main claimed the branch's task after the re-anchor: $(cat "$dir/state/main-claim.out")"
  env -u FM_SUPERVISION_ACTOR FM_HOME="$dir" FM_SUPERVISION_ACTOR=branch FM_LEASE_HOLDER_PID="$model_pid" \
    "$ROOT/bin/fm-lease.sh" claim t2 > "$dir/state/branch-claim.out" 2>&1
  lease_rc=$?
  expect_code 6 "$lease_rc" "the branch claimed main's task after the re-anchor: $(cat "$dir/state/branch-claim.out")"
  : > "$dir/state/stop"
  pass "session-lock: a re-anchor keeps both supervision actors' task leases live"
}

autoarm_midturn_healthy() {  # <state-dir>
  FM_STATE_OVERRIDE="$1" bash -c '. "$0"; fm_autoarm_midturn_healthy "$FM_STATE_OVERRIDE" 300' "$ROOT/bin/fm-wake-lib.sh"
}

# A re-anchor during a rewake handling turn that has outrun grace moves the
# auto-arm ledger's session_pid with line 1 and keeps the ledger's other bytes
# and mtime, so the mid-turn guard still sees healthy supervision.
test_reanchor_keeps_autoarm_midturn_healthy() {
  local dir front_pid model_pid
  dir="$TMP_ROOT/reanchor-autoarm"
  mkdir -p "$dir/state"
  "$NAMED_CLAUDE" -c '
    printf "%s\n" "$$" > "$0/state/front-pid"
    while [ ! -e "$0/state/stop" ] && [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 0.05; done
  ' "$dir" &
  BG_FIXTURE_PIDS+=("$!")
  wait_for_file "$dir/state/front-pid" "the front-end pid"
  front_pid=$(tr -d '[:space:]' < "$dir/state/front-pid")
  printf '%s\n' "$front_pid" > "$dir/state/.lock"
  printf 'S1\n' > "$dir/state/.lock-session"
  printf 'epoch=7 owner_pid=1 outcome=rewake updated_at=1 session_pid=%s recovery_generation=g1\nidentity-1\n' \
    "$front_pid" > "$dir/state/.claude-autoarm-epoch"
  printf 'acked:handling:g1\n' > "$dir/state/.watcher-down"
  touch -t 201901010000 "$dir/state/.last-watcher-beat"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch" "$dir/state/epoch-mtime"
  autoarm_midturn_healthy "$dir/state" || fail "the rewake fixture is not healthy before the re-anchor, so this case proves nothing"
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    FM_HOME="$dir" FM_LOCK="$ROOT/bin/fm-lock.sh" \
    "$NAMED_CLAUDE" -c '
      CLAUDE_CODE_SESSION_ID=S1 CLAUDE_PID=$$ "$FM_LOCK" > "$FM_HOME/state/reanchor.out" 2>&1
      printf "%s\n" "$?" > "$FM_HOME/state/reanchor.rc"
      printf "%s\n" "$$" > "$FM_HOME/state/model-pid"
      while [ ! -e "$FM_HOME/state/stop" ] && [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 0.05; done
    ' &
  BG_FIXTURE_PIDS+=("$!")
  wait_for_file "$dir/state/model-pid" "the model-loop pid"
  model_pid=$(tr -d '[:space:]' < "$dir/state/model-pid")
  expect_code 0 "$(tr -d '[:space:]' < "$dir/state/reanchor.rc")" \
    "the same-session re-anchor failed: $(cat "$dir/state/reanchor.out")"
  kill -0 "$front_pid" 2>/dev/null || fail "the front-end exited, so the lock line was never live"
  [ "$(tr -d '[:space:]' < "$dir/state/.lock")" = "$model_pid" ] \
    || fail "the re-anchor left lock line 1 at $(cat "$dir/state/.lock"), expected $model_pid"
  [ "$(cat "$dir/state/.claude-autoarm-epoch")" = "$(printf 'epoch=7 owner_pid=1 outcome=rewake updated_at=1 session_pid=%s recovery_generation=g1\nidentity-1' "$model_pid")" ] \
    || fail "the rewake was not moved to the new anchor intact: $(cat "$dir/state/.claude-autoarm-epoch")"
  if [ "$dir/state/.claude-autoarm-epoch" -nt "$dir/state/epoch-mtime" ] \
    || [ "$dir/state/.claude-autoarm-epoch" -ot "$dir/state/epoch-mtime" ]; then
    fail "the rewake move changed the ledger mtime"
  fi
  autoarm_midturn_healthy "$dir/state" \
    || fail "the mid-turn guard rejects the rewake after the re-anchor: $(cat "$dir/state/reanchor.out")"
  : > "$dir/state/stop"
  pass "session-lock: a re-anchor during a rewake turn keeps the mid-turn auto-arm proof healthy"
}

# omp's daemon broker (`omp __omp_worker_daemon_broker`) runs every bash call
# made with `name`, carries the bare name `omp`, and is shared by every omp in
# one project directory, so it outlives sessions and its parent is whichever
# omp started it. Recording it as the lock owner pinned a home's lock for days
# (omp 18.8.0-18.8.4). The table is: tool shell 900 -> broker 800 -> session 700.
test_omp_daemon_worker_is_never_the_session() {
  local dir fakebin got
  dir="$TMP_ROOT/omp-daemon-worker"
  fakebin=$(fm_fakebin "$dir")
  mkdir -p "$dir/state"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) field=$2; shift 2 ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
case "$pid:$field:${FM_TEST_OMP_SHAPE:-broker}" in
  800:comm=:*) printf '%s\n' /opt/homebrew/Cellar/omp/18.8.4/bin/omp ;;
  800:args=:*) printf '%s\n' '/opt/homebrew/Cellar/omp/18.8.4/bin/omp __omp_worker_daemon_broker' ;;
  800:ppid=:*) printf '%s\n' 700 ;;
  700:comm=:*) printf '%s\n' omp ;;
  700:args=:*) printf '%s\n' 'omp --resume 01a0d36d' ;;
  700:ppid=:*) printf '%s\n' 1 ;;
  *:comm=:*) printf '%s\n' bash ;;
  *:args=:*) printf '%s\n' 'bash /repo/bin/fm-lock.sh' ;;
  *:ppid=:broker) printf '%s\n' 800 ;;
  *:ppid=:direct) printf '%s\n' 700 ;;
esac
SH
  chmod +x "$fakebin/ps"

  # Non-vacuity: an ordinary tool call straight under the session resolves it.
  got=$(FM_TEST_OMP_SHAPE=direct lib_eval "$fakebin" 'fm_harness_ancestry_pid') \
    || fail "an omp session directly above the tool shell was not found"
  [ "$got" = 700 ] || fail "direct ancestry resolved '$got', expected the omp session pid 700"
  if FM_TEST_OMP_SHAPE=direct lib_eval "$fakebin" 'fm_harness_ancestry_under_omp_worker'; then
    fail "a direct tool call was reported as running under an omp daemon worker"
  fi

  # Under the broker the walk must stop with no verdict, not climb to 700: the
  # broker's parent is not necessarily the session that asked for the command.
  if got=$(lib_eval "$fakebin" 'fm_harness_ancestry_pid'); then
    fail "a broker-hosted command resolved harness pid '$got'; the walk must stop at the omp daemon worker"
  fi
  lib_eval "$fakebin" 'fm_harness_ancestry_under_omp_worker' \
    || fail "a broker-hosted command was not reported as running under an omp daemon worker"

  # A lock pinned to the broker is stale, so the next session can reclaim it.
  if lib_eval "$fakebin" 'fm_harness_pid_alive 800'; then
    fail "a live omp daemon broker was recognized as a harness"
  fi
  lib_eval "$fakebin" 'fm_harness_pid_alive 700' \
    || fail "a live omp session was not recognized as a harness"
  printf '800\n' > "$dir/state/.lock"
  got=$(lib_eval "$fakebin" "fm_session_lock_inspect '$dir/state'; printf '%s' \"\$FM_LOCK_INSPECT_STATE\"")
  [ "$got" != held ] || fail "a lock recorded with the omp daemon broker pid read as held"
  pass "session-lock: an omp daemon worker is never the session, and a lock pinned to one is stale"
}

# The same shape through the real bin/fm-lock.sh, in a real process tree. The
# fake worker is invoked exactly as omp starts one - `omp __omp_worker_daemon_broker`
# - by running a script of that name from its own directory. Under it the
# acquisition must fail and say why instead of recording the worker; the session
# acquiring directly must then reclaim a lock that a live worker pid pinned.
test_e2e_fm_lock_under_omp_daemon_worker() {
  local dir session_pid
  dir="$TMP_ROOT/e2e-omp-daemon-worker"
  mkdir -p "$dir/state" "$dir/worker"
  cat > "$dir/worker/__omp_worker_daemon_broker" <<'SH'
case "$WORKER_MODE" in
  lock)
    "$FM_LOCK" > "$FM_HOME/state/worker.out" 2>&1
    printf '%s\n' "$?" > "$FM_HOME/state/worker.rc"
    ;;
  hold) sleep 30 ;;
esac
SH
  cat > "$dir/session.sh" <<'SH'
cd "$FM_HOME/worker" || exit 1
WORKER_MODE=lock "$OMP" __omp_worker_daemon_broker
printf '%s\n' "$$" > "$FM_HOME/state/session-pid"
WORKER_MODE=hold "$OMP" __omp_worker_daemon_broker &
held=$!
printf '%s\n' "$held" > "$FM_HOME/state/.lock"
"$FM_LOCK" > "$FM_HOME/state/session.out" 2>&1
printf '%s\n' "$?" > "$FM_HOME/state/session.rc"
kill "$held" 2>/dev/null
SH
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    FM_HOME="$dir" FM_LOCK="$ROOT/bin/fm-lock.sh" OMP="$NAMED_OMP" \
    "$NAMED_OMP" "$dir/session.sh"
  expect_code 1 "$(tr -d '[:space:]' < "$dir/state/worker.rc")" \
    "fm-lock.sh under an omp daemon worker must refuse: $(cat "$dir/state/worker.out")"
  grep -q 'omp daemon worker' "$dir/state/worker.out" \
    || fail "the refusal does not name the omp daemon worker: $(cat "$dir/state/worker.out")"
  session_pid=$(tr -d '[:space:]' < "$dir/state/session-pid")
  expect_code 0 "$(tr -d '[:space:]' < "$dir/state/session.rc")" \
    "the session could not reclaim a lock pinned to a live omp daemon worker: $(cat "$dir/state/session.out")"
  [ "$(tr -d '[:space:]' < "$dir/state/.lock")" = "$session_pid" ] \
    || fail "the reclaimed lock names $(cat "$dir/state/.lock"), expected the omp session $session_pid"
  pass "session-lock e2e: fm-lock.sh refuses under an omp daemon worker and the session reclaims a worker-pinned lock"
}

# --- OpenCode 2 pty runtime layer ---------------------------------------------
#
# OpenCode 2 hosts a session's tool shells in a per-session `opencode-pty`
# runtime daemon whose own parent is that session's `opencode serve`, and a
# shared `opencode serve --service` daemon hosts daemons for the sessions
# attached to it. Both carry the opencode name, so anchoring the lock on a
# daemon instead of the session stranded a live home behind a read-only
# refusal (2026-12, firstmate home fm-watch-restart). The table reproduces
# the live chain: tool shell -> pty daemon -> session serve -> --standalone
# TUI, plus the shared-service and dead-serve variants.
test_opencode_pty_daemon_extends_the_run_and_shared_service_anchors_nothing() {
  local dir fakebin comm_shape got
  dir="$TMP_ROOT/opencode-pty-anchor"
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) field=$2; shift 2 ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
shape=${FM_TEST_OC_SHAPE:-standalone}
ocname() {
  case "${FM_TEST_OC_COMM:-macos}" in
    linux) printf '%s\n' "$1" ;;
    *) printf '%s\n' "/opt/homebrew/bin/$1" ;;
  esac
}
# A spaced install path (mise XDG dirs, a volume with spaces, a spaced
# $HOME): the same launches as above from "/Users/u/My Apps/..." (or the
# Linux equivalent), where the argv0 prefix swallows a naive word split.
ocspaced() {
  case "${FM_TEST_OC_COMM:-macos}" in
    linux) printf '%s\n' "/home/u/My Apps/$1" ;;
    *) printf '%s\n' "/Users/u/My Apps/$1" ;;
  esac
}
occomm_spaced() {
  case "${FM_TEST_OC_COMM:-macos}" in
    linux) printf '%s\n' "$1" ;;
    *) ocspaced "$1" ;;
  esac
}
case "$pid:${field%%=*}" in
  4999:comm) ocname opencode-pty ;;
  4999:args) printf '%s\n' /opt/homebrew/bin/opencode-pty ;;
  4999:ppid) case "$shape" in
    service) printf '%s\n' 4997 ;;
    orphan-pty) printf '%s\n' 1 ;;
    pid1-serve) printf '%s\n' 1 ;;
    deep-daemons) printf '%s\n' 6001 ;;
    unreadable-parent) printf '%s\n' 5100 ;;
    *) printf '%s\n' 4998 ;;
  esac ;;
  5100:*) exit 1 ;;
  600[0-9]:comm) ocname opencode-pty ;;
  600[0-9]:args) printf '%s\n' '/opt/homebrew/bin/opencode-pty pty-daemon' ;;
  600[1-7]:ppid) printf '%s\n' "$((pid + 1))" ;;
  6008:ppid) printf '%s\n' 1 ;;
  4998:comm) ocname opencode ;;
  4998:args) printf '%s\n' '/opt/homebrew/bin/opencode serve --stdio --port 0' ;;
  4998:ppid) case "$shape" in
    standalone) printf '%s\n' 4996 ;;
    *) printf '%s\n' 1 ;;
  esac ;;
  4997:comm) ocname opencode ;;
  4997:args) printf '%s\n' '/opt/homebrew/bin/opencode serve --service --port 0' ;;
  4997:ppid) printf '%s\n' 1 ;;
  4996:comm) ocname opencode ;;
  4996:args) printf '%s\n' 'opencode --standalone --prompt Fix the --service anchoring in the pty walk' ;;
  4996:ppid) printf '%s\n' 1 ;;
  1:comm) case "$shape" in
    pid1-serve) ocname opencode ;;
    spaced-pid1-service) occomm_spaced opencode ;;
    *) printf '%s\n' launchd ;;
  esac ;;
  1:args) case "$shape" in
    pid1-serve) printf '%s\n' '/opt/homebrew/bin/opencode serve --stdio --port 0' ;;
    spaced-pid1-service) printf '%s\n' "$(ocspaced opencode) serve --service --port 0" ;;
    *) printf '%s\n' '/sbin/launchd' ;;
  esac ;;
  4993:comm) occomm_spaced opencode-pty ;;
  4993:args) printf '%s\n' "$(ocspaced opencode-pty)" ;;
  4993:ppid) case "$shape" in
    spaced-pid1-service) printf '%s\n' 1 ;;
    *) printf '%s\n' 4994 ;;
  esac ;;
  4994:comm) occomm_spaced opencode ;;
  4994:args) printf '%s\n' "$(ocspaced opencode) serve --service --port 0" ;;
  4994:ppid) printf '%s\n' 1 ;;
  4995:comm) occomm_spaced opencode ;;
  4995:args) printf '%s\n' "$(ocspaced opencode) --standalone --prompt Fix the --service anchoring in the walk" ;;
  4995:ppid) printf '%s\n' 1 ;;
  1:ppid) printf '\n' ;;
  *:comm) printf '%s\n' bash ;;
  *:args) printf '%s\n' 'bash -c source-lock-lib' ;;
  *:ppid) case "$shape" in
    noppty) printf '%s\n' 4998 ;;
    service-direct) printf '%s\n' 4997 ;;
    tui-prompt) printf '%s\n' 4996 ;;
    spaced-service) printf '%s\n' 4994 ;;
    spaced-service-pty) printf '%s\n' 4993 ;;
    spaced-pid1-service) printf '%s\n' 4993 ;;
    spaced-tui) printf '%s\n' 4995 ;;
    *) printf '%s\n' 4999 ;;
  esac ;;
esac
SH
  chmod +x "$fakebin/ps"

  for comm_shape in macos linux; do
    # The live chain: the daemon is transparent, the session serve above it
    # anchors, and the daemon stays listed so a lock already pinned to a live
    # daemon still reads as owned by this session.
    got=$(FM_TEST_OC_SHAPE=standalone FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_harness_ancestry_pids | tr "\n" " "') \
      || fail "($comm_shape) the pty chain found no harness"
    [ "$got" = '4999 4998 ' ] \
      || fail "($comm_shape) pty-chain ancestry was '$got', expected the runtime daemon 4999 then the session serve 4998"
    got=$(FM_TEST_OC_SHAPE=standalone FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_anchor_pid') \
      || fail "($comm_shape) the pty chain resolved no anchor"
    [ "$got" = 4998 ] \
      || fail "($comm_shape) the pty chain anchored '$got', expected the session serve 4998 rather than the runtime daemon 4999"
    # The same chain with no TUI above the serve process anchors identically.
    got=$(FM_TEST_OC_SHAPE=topless FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_anchor_pid') \
      || fail "($comm_shape) the topless pty chain resolved no anchor"
    [ "$got" = 4998 ] || fail "($comm_shape) the topless pty chain anchored '$got', expected 4998"
    # Without a pty daemon the walk is unchanged: the innermost serve match.
    got=$(FM_TEST_OC_SHAPE=noppty FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_anchor_pid') \
      || fail "($comm_shape) a shell directly under the session serve resolved no anchor"
    [ "$got" = 4998 ] || fail "($comm_shape) the daemonless chain anchored '$got', expected 4998"
    # A real --standalone session whose prompt text merely contains the word
    # --service is still the session: the serve-first structural check, not a
    # substring, decides.
    got=$(FM_TEST_OC_SHAPE=tui-prompt FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_anchor_pid') \
      || fail "($comm_shape) a --standalone session whose prompt mentions --service resolved no anchor"
    [ "$got" = 4996 ] || fail "($comm_shape) the prompt-text chain anchored '$got', expected the session 4996"
    # The shared --service daemon and the pty daemon below it belong to no
    # single session: the walk must refuse outright, which every caller reads
    # as the read-only fallback, instead of anchoring on either.
    if FM_TEST_OC_SHAPE=service FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_anchor_pid' >/dev/null; then
      fail "($comm_shape) a shell under a pty daemon of the shared --service daemon resolved an anchor"
    fi
    if FM_TEST_OC_SHAPE=service-direct FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_anchor_pid' >/dev/null; then
      fail "($comm_shape) a shell directly under the shared --service daemon resolved an anchor"
    fi
    # A pty daemon whose serve process died fronts a session that is gone:
    # no verdict, so its lock reads as reclaimable rather than held by a daemon.
    if FM_TEST_OC_SHAPE=orphan-pty FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_anchor_pid' >/dev/null; then
      fail "($comm_shape) a lone pty daemon with no serve above it resolved an anchor"
    fi
    # The recorded-owner reclaim decision reads the same structure: a daemon
    # backed by a live serve still blocks, a daemon below the shared
    # --service daemon still blocks, and a daemon backed by nothing does not.
    FM_TEST_OC_SHAPE=standalone FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_pid_blocks_reclaim 4999' \
      || fail "($comm_shape) a pty daemon backed by a live serve stopped blocking reclaim"
    if FM_TEST_OC_SHAPE=orphan-pty FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_pid_blocks_reclaim 4999'; then
      fail "($comm_shape) an orphaned pty daemon still blocked reclaim"
    fi
    FM_TEST_OC_SHAPE=service FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_pid_blocks_reclaim 4999' \
      || fail "($comm_shape) a pty daemon below the shared --service daemon stopped blocking reclaim"
    FM_TEST_OC_SHAPE=service-direct FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_pid_blocks_reclaim 4997' \
      || fail "($comm_shape) the shared --service daemon itself stopped blocking reclaim"
    # Greptile's second P1 on PR 9082: inside a container the session's serve
    # IS pid 1, so the top of the chain must be inspected like every other
    # ancestor. This shape and orphan-pty above differ only in what the pid-1
    # inspection reads: a harness-shaped pid 1 backs the daemon, and only an
    # inspected non-harness one (launchd here) answers "orphaned".
    FM_TEST_OC_SHAPE=pid1-serve FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_pid_blocks_reclaim 4999' \
      || fail "($comm_shape) a pty daemon whose live serve is pid 1 stopped blocking reclaim"
    # An ancestor the caller cannot read is not proof of orphanhood either...
    FM_TEST_OC_SHAPE=unreadable-parent FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_pid_blocks_reclaim 4999' \
      || fail "($comm_shape) an unreadable ancestor above the daemon read as orphaned"
    # ...and neither is a harness-shaped chain longer than the walk's hop bound.
    FM_TEST_OC_SHAPE=deep-daemons FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_pid_blocks_reclaim 4999' \
      || fail "($comm_shape) hop-bound exhaustion through pty daemons read as orphaned"
    # Review finding F4 (P1): installs under a path containing a space shift
    # every naive word split past argv0, so the shared --service daemon must
    # be recognized from the words AFTER the exact argv0 prefix, not from
    # position 1 of a blind split. The spaced shapes carry "/Users/u/My Apps/"
    # (Linux: "/home/u/My Apps/"): a shell directly under the shared daemon,
    # a shell under its pty runtime daemon, and the same shared daemon
    # running as pid 1 must all refuse to anchor, while a spaced --standalone
    # session whose prompt mentions --service still anchors to itself.
    if FM_TEST_OC_SHAPE=spaced-service FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_anchor_pid' >/dev/null; then
      fail "($comm_shape) a shell directly under a spaced-path shared --service daemon resolved an anchor"
    fi
    if FM_TEST_OC_SHAPE=spaced-service-pty FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_anchor_pid' >/dev/null; then
      fail "($comm_shape) a shell under a pty daemon of a spaced-path shared --service daemon resolved an anchor"
    fi
    if FM_TEST_OC_SHAPE=spaced-pid1-service FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_anchor_pid' >/dev/null; then
      fail "($comm_shape) a spaced-path shared --service daemon at pid 1 resolved an anchor"
    fi
    FM_TEST_OC_SHAPE=spaced-pid1-service FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_pid_blocks_reclaim 4993' \
      || fail "($comm_shape) a pty daemon hosted by a spaced-path shared --service daemon at pid 1 stopped blocking reclaim"
    got=$(FM_TEST_OC_SHAPE=spaced-tui FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" 'fm_session_lock_anchor_pid') \
      || fail "($comm_shape) a spaced-path --standalone session resolved no anchor"
    [ "$got" = 4995 ] || fail "($comm_shape) the spaced-path prompt-text chain anchored '$got', expected the session 4995"
    # Review finding F5: the read-only classification must not contradict the
    # reclaim decision on the same facts. A lock recorded on an orphaned pty
    # daemon reads stale/not-live (so fm-lock.sh acquisition and primary boot
    # proceed); the same lock with a live serve behind the daemon stays
    # held/live. Both directions, so neither half passes vacuously.
    mkdir -p "$dir/state"
    printf '%s\n' 4999 > "$dir/state/.lock"
    got=$(FM_TEST_OC_SHAPE=orphan-pty FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" \
      "fm_session_lock_inspect '$dir/state'; printf '%s %s' \"\$FM_LOCK_INSPECT_STATE\" \"\$FM_LOCK_INSPECT_LIVE_HARNESS\"") \
      || fail "($comm_shape) inspect failed outright on an orphaned-pty-daemon lock"
    [ "$got" = 'stale false' ] \
      || fail "($comm_shape) inspect read an orphaned pty daemon's lock as '$got', expected 'stale false' to agree with reclaim"
    got=$(FM_TEST_OC_SHAPE=standalone FM_TEST_OC_COMM=$comm_shape lib_eval "$fakebin" \
      "fm_session_lock_inspect '$dir/state'; printf '%s %s' \"\$FM_LOCK_INSPECT_STATE\" \"\$FM_LOCK_INSPECT_LIVE_HARNESS\"") \
      || fail "($comm_shape) inspect failed outright on a hosted-pty-daemon lock"
    [ "$got" = 'held true' ] \
      || fail "($comm_shape) inspect read a live session's pty-daemon lock as '$got', expected 'held true'"
  done
  pass "session-lock: an opencode pty runtime daemon extends the run to the session above it, and the shared --service daemon anchors nothing"
}

# Real-process counterpart of the fake-ps cases above. The harness processes
# are bash started through symlinks named opencode and opencode-pty, so their
# comm and argv0 both carry those names on either platform, and the scripts
# are invoked by bare name so the harness executable's first argument is
# exactly `serve` or `pty-daemon`, exactly as a real launch reads in ps.
write_oc_runtime_tree() {  # <dir>
  local dir=$1
  mkdir -p "$dir/bin"
  ln -s /bin/bash "$dir/bin/opencode"
  ln -s /bin/bash "$dir/bin/opencode-pty"
  cat > "$dir/serve" <<'SH'
# Plays `opencode serve`: stay alive while the pty runtime daemon I host runs.
# With OC_SERVE_EXIT=1 exit right after starting it, orphaning the daemon the
# way a session crash or reboot does.
printf '%s\n' "$$" > "$OC_DIR/serve.pid"
PATH="$OC_DIR:$PATH" "$OC_DIR/bin/opencode-pty" pty-daemon &
[ "${OC_SERVE_EXIT:-}" = 1 ] || wait
SH
  cat > "$dir/pty-daemon" <<'SH'
printf '%s\n' "$$" > "$OC_DIR/pty.pid"
bash "$OC_DIR/probe.sh"
sleep "${OC_DAEMON_SLEEP:-5}"
SH
  cat > "$dir/probe.sh" <<'SH'
. "$OC_LIB"
printf '%s\n' "$$" > "$OC_DIR/probe.pid"
ps -o ppid= -p "$$" | tr -d ' ' > "$OC_DIR/probe.ppid"
fm_harness_ancestry_pids > "$OC_DIR/ancestry"
printf '%s\n' "$?" > "$OC_DIR/prc"
fm_session_lock_anchor_pid > "$OC_DIR/anchor"
printf '%s\n' "$?" > "$OC_DIR/arc"
SH
  # A replacement session: one live opencode-named process asking the real
  # bin/fm-lock.sh to acquire the home. OC_TAG separates repeated attempts'
  # result files; OC_CASE names which reclaim outcome it belongs to.
  cat > "$dir/session" <<'SH'
printf '%s\n' "$$" > "$OC_DIR/replace-$OC_CASE.pid"
"$FM_LOCK" > "$OC_DIR/replace-$OC_CASE.out" 2>&1
printf '%s\n' "$?" > "$OC_DIR/replace-$OC_CASE.rc"
sleep "${OC_DAEMON_SLEEP:-5}"
SH
}

# Run one replacement session and wait for its fm-lock verdict.
run_oc_replacement_session() {  # <dir> <case-name>
  local dir=$1 case=$2
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID OC_DIR="$dir" OC_LIB="$LIB" \
    OC_CASE="$case" FM_HOME="$dir" FM_LOCK="$ROOT/bin/fm-lock.sh" \
    sh -c 'cd "$OC_DIR" && PATH="$OC_DIR:$PATH" exec "$OC_DIR/bin/opencode" session' &
  BG_FIXTURE_PIDS+=("$!")
  local i
  for ((i = 0; i < 300; i++)); do
    [ -f "$dir/replace-$case.rc" ] && return 0
    sleep 0.1
  done
  return 1
}

# Start the tree above and wait for the probe verdict. The extra arguments
# become the serve process's arguments after `serve` itself. OC_SERVE_EXIT=1
# orphans the daemon (the serve exits after starting it) and
# OC_DAEMON_SLEEP=<s> stretches how long the fixtures live; both pass
# through from the caller's environment only when set.
start_oc_runtime_tree() {  # <dir> [serve-arg ...]
  local dir=$1
  shift
  local -a tree_env=()
  [ -z "${OC_SERVE_EXIT:-}" ] || tree_env+=("OC_SERVE_EXIT=$OC_SERVE_EXIT")
  [ -z "${OC_DAEMON_SLEEP:-}" ] || tree_env+=("OC_DAEMON_SLEEP=$OC_DAEMON_SLEEP")
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID OC_DIR="$dir" OC_LIB="$LIB" \
    ${tree_env[@]+"${tree_env[@]}"} \
    sh -c 'cd "$OC_DIR" && PATH="$OC_DIR:$PATH" exec "$OC_DIR/bin/opencode" serve "$@"' sh "$@" &
  BG_FIXTURE_PIDS+=("$!")
  local i
  for ((i = 0; i < 150; i++)); do
    [ -f "$dir/arc" ] && return 0
    sleep 0.1
  done
  return 1
}

test_e2e_opencode_pty_daemon_is_transparent_in_a_real_tree() {
  local dir serve_pid pty_pid got
  dir="$TMP_ROOT/e2e-opencode-pty"
  write_oc_runtime_tree "$dir"
  start_oc_runtime_tree "$dir" --stdio --port 0 \
    || fail "the opencode runtime fixture never produced a probe verdict: $(ls "$dir")"
  serve_pid=$(cat "$dir/serve.pid")
  pty_pid=$(cat "$dir/pty.pid")
  # Non-vacuity against the real kernel table: probe under daemon under serve.
  [ "$(ps -o ppid= -p "$pty_pid" | tr -d ' ')" = "$serve_pid" ] \
    || fail "the fixture's pty daemon is not a child of its serve process"
  [ "$(cat "$dir/probe.ppid")" = "$pty_pid" ] \
    || fail "the fixture's probe shell is not a child of the pty daemon"
  [ "$(cat "$dir/arc")" = 0 ] \
    || fail "the probe resolved no anchor under the live session serve: ancestry '$(cat "$dir/ancestry")'"
  [ "$(cat "$dir/anchor")" = "$serve_pid" ] \
    || fail "the anchor was $(cat "$dir/anchor"), expected the session serve $serve_pid rather than the pty runtime daemon $pty_pid"
  got=$(tr '\n' ' ' < "$dir/ancestry")
  [ "$got" = "$pty_pid $serve_pid " ] \
    || fail "ancestry was '$got', expected the pty daemon $pty_pid then the session serve $serve_pid"
  kill "$serve_pid" "$pty_pid" 2>/dev/null
  pass "session-lock e2e: an opencode pty runtime daemon extends the run to the session serve above it"
}

test_e2e_shared_opencode_service_anchors_nothing_in_a_real_tree() {
  local dir serve_pid pty_pid
  dir="$TMP_ROOT/e2e-opencode-shared-service"
  write_oc_runtime_tree "$dir"
  start_oc_runtime_tree "$dir" --service --port 0 \
    || fail "the shared-service fixture never produced a probe verdict: $(ls "$dir")"
  serve_pid=$(cat "$dir/serve.pid")
  pty_pid=$(cat "$dir/pty.pid")
  if [ "$(cat "$dir/prc")" = 0 ]; then
    fail "the walk below a pty daemon of the shared --service daemon reported a harness run: '$(cat "$dir/ancestry")'"
  fi
  if [ "$(cat "$dir/arc")" = 0 ]; then
    fail "a shell under the shared --service daemon anchored '$(cat "$dir/anchor")'; the home must fall back to read-only"
  fi
  kill "$serve_pid" "$pty_pid" 2>/dev/null
  pass "session-lock e2e: the shared opencode --service daemon yields no lock anchor, and the walk refuses"
}

# The same daemon from the recorded-owner side. A lock written before the
# anchor fix can record the pty runtime daemon's pid. Greptile's P1 on PR
# 9082: while that daemon is still alive, the name-shaped reclaim check read
# it as a live harness owner forever, so a replacement session could never
# reclaim the home - the same stranded-home symptom, arriving through the
# recorded-owner path. Both halves run against real processes and assert
# the divergence: the identical live daemon blocks the replacement while a
# real session is behind it and must not block it after that session dies.
test_e2e_orphaned_opencode_pty_daemon_lock_is_reclaimable() {
  local dir serve_pid pty_pid rcA rcB rcC
  # Backed half: a live session behind the daemon. A legacy lock recording
  # the daemon's pid stays that session's lock, and one recording the live
  # serve's pid likewise.
  dir="$TMP_ROOT/e2e-opencode-pty-reclaim-backed"
  write_oc_runtime_tree "$dir"
  mkdir -p "$dir/state"
  OC_DAEMON_SLEEP=60 start_oc_runtime_tree "$dir" --stdio --port 0 \
    || fail "the backed-daemon fixture never produced a probe verdict: $(ls "$dir")"
  serve_pid=$(cat "$dir/serve.pid")
  pty_pid=$(cat "$dir/pty.pid")
  printf '%s\n' "$pty_pid" > "$dir/state/.lock"
  run_oc_replacement_session "$dir" hosted \
    || fail "the hosted-half replacement never produced an fm-lock verdict"
  rcB=$(cat "$dir/replace-hosted.rc")
  [ "$rcB" != 0 ] \
    || fail "a replacement acquired a lock recorded on a pty daemon that still hosts the live session $serve_pid"
  [ "$(cat "$dir/state/.lock")" = "$pty_pid" ] \
    || fail "the refused hosted-half attempt rewrote .lock to $(cat "$dir/state/.lock"), expected the daemon $pty_pid untouched"
  printf '%s\n' "$serve_pid" > "$dir/state/.lock"
  run_oc_replacement_session "$dir" live-session \
    || fail "the live-session-half replacement never produced an fm-lock verdict"
  rcC=$(cat "$dir/replace-live-session.rc")
  [ "$rcC" != 0 ] || fail "a replacement acquired a lock recorded on the live session $serve_pid"
  [ "$(cat "$dir/state/.lock")" = "$serve_pid" ] \
    || fail "the refused live-session-half attempt rewrote .lock to $(cat "$dir/state/.lock"), expected $serve_pid untouched"
  kill "$serve_pid" "$pty_pid" 2>/dev/null
  # Orphan half: the daemon outlives its serve and is reparented, fronting a
  # session that is gone. The same replacement session must now reclaim.
  dir="$TMP_ROOT/e2e-opencode-pty-reclaim-orphan"
  write_oc_runtime_tree "$dir"
  mkdir -p "$dir/state"
  OC_SERVE_EXIT=1 OC_DAEMON_SLEEP=60 start_oc_runtime_tree "$dir" --stdio --port 0 \
    || fail "the orphan-daemon fixture never produced a probe verdict: $(ls "$dir")"
  pty_pid=$(cat "$dir/pty.pid")
  kill -0 "$pty_pid" 2>/dev/null \
    || fail "the orphan fixture's daemon died too early; the divergence needs it alive"
  printf '%s\n' "$pty_pid" > "$dir/state/.lock"
  run_oc_replacement_session "$dir" orphan \
    || fail "the orphan-half replacement never produced an fm-lock verdict"
  rcA=$(cat "$dir/replace-orphan.rc")
  [ "$rcA" = 0 ] \
    || fail "a replacement session could not reclaim a lock pinned by an orphaned pty daemon $pty_pid (fm-lock said: $(cat "$dir/replace-orphan.out"))"
  kill -0 "$pty_pid" 2>/dev/null \
    || fail "the reclaim only worked because the daemon died; it must stay alive to prove the structural rule"
  [ "$(cat "$dir/state/.lock")" = "$(cat "$dir/replace-orphan.pid")" ] \
    || fail "the acquired .lock holds $(cat "$dir/state/.lock"), expected the replacement session $(cat "$dir/replace-orphan.pid")"
  kill "$pty_pid" 2>/dev/null
  pass "session-lock e2e: a live session's lock stays refused but an orphaned pty daemon's lock is reclaimed by a replacement session"
}

test_version_named_session_is_identified_on_both_platforms
test_harness_at_namespace_pid1_is_examined
test_capitalized_claude_launch_is_identified
test_bun_run_omp_is_identified_on_both_platforms
test_desktop_app_ccd_cli_session_is_identified
test_ordinary_paths_are_never_harness_processes
test_harness_beyond_a_gap_never_owns_the_lock
test_competing_version_named_session_is_seen_as_live
test_thread_id_of_a_live_process_is_not_a_lock_owner
test_same_session_id_owns_a_recycled_background_chain
test_anchor_pid_is_the_model_loop_process_only_for_a_trusted_id
test_windows_session_is_identified_from_its_published_pid
test_windows_published_pid_is_confirmed_before_it_is_trusted
test_windows_pid_is_never_resolved_as_a_cygwin_pid
test_a_published_identity_is_accepted_by_the_gates_that_read_the_lock
test_windows_tagged_holder_is_a_live_foreign_owner
test_windows_tagged_lock_acquisition_uses_the_shared_owner_verdict
test_windows_published_pid_needs_its_claude_session_id
test_windows_clear_rekeys_the_lock_under_the_same_pid
test_tagged_lock_is_inert_off_windows
test_windows_task_lease_follows_a_tagged_lock_holder
test_cygwin_ps_without_o_still_resolves_a_local_harness
test_e2e_version_named_session_claims_the_home
test_e2e_daemon_parented_session_claims_the_home
test_e2e_daemon_parented_version_named_session_keeps_its_lock
test_e2e_background_session_keeps_its_lock_across_a_recycled_chain
test_same_session_confirmation_refreshes_rekeyed_id_under_claim_lock
test_same_session_confirmation_does_not_steal_after_wait
test_failed_lock_write_restores_previous_sidecar
test_failed_lock_write_removes_new_sidecar_when_none_existed
test_verified_reclaim_keeps_new_sidecar
test_reanchor_keeps_task_leases_live
test_reanchor_keeps_autoarm_midturn_healthy
test_omp_daemon_worker_is_never_the_session
test_e2e_fm_lock_under_omp_daemon_worker
test_opencode_pty_daemon_extends_the_run_and_shared_service_anchors_nothing
test_e2e_opencode_pty_daemon_is_transparent_in_a_real_tree
test_e2e_shared_opencode_service_anchors_nothing_in_a_real_tree
test_e2e_orphaned_opencode_pty_daemon_lock_is_reclaimable
