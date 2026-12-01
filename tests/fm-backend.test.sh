#!/usr/bin/env bash
# tests/fm-backend.test.sh - P1 runtime-backend extraction conformance
# (data/fm-backend-design-d7/report.md, herdr-addendum.md "events as the core
# abstraction"). bin/fm-backend.sh and bin/backends/tmux.sh move the tmux
# command sequences that fm-send.sh, fm-peek.sh, fm-spawn.sh, and
# fm-teardown.sh used to run inline into named adapter functions. This suite:
#
#   1. Unit-tests bin/fm-backend.sh's selection, meta, and dispatch helpers.
#   2. Runs the PRE-REFACTOR versions of fm-send.sh, fm-peek.sh, fm-spawn.sh,
#      and fm-teardown.sh (checked out from the merge-base with `main`, the
#      commit this branch started from) against the SAME fake tmux/treehouse
#      binaries and fixtures as the REFACTORED versions in this checkout, then
#      diffs the two command logs byte-for-byte - the report's P1 checklist
#      item "run current main scripts and refactored scripts against the same
#      fake tools and compare command logs". The teardown old-vs-new case also
#      overlays a content-historical permissive tmux kill fixture: after the
#      exact-selector change lands on the default branch, merge-base with main
#      collapses to HEAD and can no longer supply that baseline.
#   3. Asserts the `--backend`/`FM_BACKEND` selection refuses unknown backends
#      and the blocked `codex-app` backend loudly.
#
# fm-watch.sh's signal/stale/check/heartbeat wake-string contract is already
# exercised end-to-end against this refactor by tests/fm-watch-triage.test.sh
# and tests/wake-helpers.sh (same fake-tmux convention, run against the
# now-refactored bin/fm-watch.sh); this suite adds one direct old-vs-new
# diff for the stale-pane path specifically, since that is the one wake path
# that now calls through fm_backend_capture instead of tmux directly.
# The real tmux smoke test (create session, send text + Enter, capture, list,
# kill) lives in tests/fm-backend-tmux-smoke.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"

TMP_ROOT=$(fm_test_tmproot fm-backend-tests)
# A claude spawn writes workspace trust into the launching user's own store,
# and the script resolves it as ${CLAUDE_CONFIG_DIR:-${HOME:-}}, so the value
# is pinned EMPTY beside the throwaway HOME: an inherited one would beat that
# HOME and reach the developer's real store, while empty falls through to it
# and adds no launch prefix, since fm-spawn only prefixes a non-empty value.
SPAWN_HOME="$TMP_ROOT/user-home"
mkdir -p "$SPAWN_HOME"

# Ambient Herdr-app/hc markers are scrubbed for the whole suite: a developer
# running these tests inside a real hc terminal, or beside a live Herdr.app
# window on this host, would otherwise leak an app detection into the many
# "undetected" expectations below (mirrors FAKE_NONDARWIN_BIN's cmux role).
# Per-case fixtures set their own HERDR_APP_HOME / HC_TERMINAL_* claims and
# pin XDG_RUNTIME_DIR to name the core a spawn would bind.
unset HC_TERMINAL_ID HC_TERMINAL_SOCKET HC_SCOPE HC_SESSION HERDR_APP_HOME FM_HC_SOCKET
export XDG_CONFIG_HOME="$TMP_ROOT/xdg-config-null"
mkdir -p "$XDG_CONFIG_HOME"

write_spawn_brief() {  # <file> <id>
  cat > "$1" <<EOF
# Task
## Captain's intent
Exercise backend dispatch for $2.

## Firstmate spec
Verify backend selection without changing task intent.
EOF
}

# fm_backend_detect's cmux fallback (bundle id + process ancestry,
# docs/cmux-backend.md "Runtime auto-detection") consults uname, lsappinfo,
# and ps. FAKE_NONDARWIN_BIN pins uname to Linux so the whole fallback is
# deterministically inert for every assertion that expects NO detection,
# regardless of the ambient runtime this suite itself executes inside (a real
# cmux tab would otherwise leak a bundle-id or ancestry match into results).
FAKE_NONDARWIN_BIN="$TMP_ROOT/fake-nondarwin-bin"
mkdir -p "$FAKE_NONDARWIN_BIN"
printf '#!/bin/sh\necho Linux\n' > "$FAKE_NONDARWIN_BIN/uname"
chmod +x "$FAKE_NONDARWIN_BIN/uname"

# make_cmux_fallback_fakebin: PATH fakes for the DETECTING side of the cmux
# fallback - uname pinned to Darwin, lsappinfo echoing $FM_FAKE_LSAPPINFO_OUT
# (empty output mirrors the real lsappinfo's app-not-running behavior: prints
# nothing, exit 0), and a ps answering `-o ppid=/-o comm= -p <pid>` from the
# tab-separated "pid ppid comm" table file named by $FM_FAKE_PS_TABLE.
make_cmux_fallback_fakebin() {  # <dir> -> echoes fakebin dir
  local fb="$1/fakebin-cmux-fallback"
  mkdir -p "$fb"
  printf '#!/bin/sh\necho Darwin\n' > "$fb/uname"
  cat > "$fb/lsappinfo" <<'SH'
#!/bin/sh
[ -n "${FM_FAKE_LSAPPINFO_OUT:-}" ] && printf '%s\n' "$FM_FAKE_LSAPPINFO_OUT"
exit 0
SH
  cat > "$fb/ps" <<'SH'
#!/bin/sh
# supports exactly: ps -o ppid= -p <pid> / ps -o comm= -p <pid>
field=${2:-} pid=${4:-}
while IFS="	" read -r tpid tppid tcomm; do
  if [ "$tpid" = "$pid" ]; then
    case "$field" in
      ppid=) printf '%s\n' "$tppid" ;;
      comm=) printf '%s\n' "$tcomm" ;;
    esac
    exit 0
  fi
done < "${FM_FAKE_PS_TABLE:?}"
exit 1
SH
  chmod +x "$fb/uname" "$fb/lsappinfo" "$fb/ps"
  printf '%s\n' "$fb"
}

# The commit this branch started from - the P1 "current main" baseline.
# Suitable for byte-identical old-vs-new checks while a branch still diverges
# from main. After a squash lands, merge-base(HEAD, main) collapses to HEAD, so
# callers that need a true pre-change fixture must not rely on this alone.
resolve_base_ref() {
  local ref base
  for ref in main refs/heads/main origin/main refs/remotes/origin/main origin/HEAD refs/remotes/origin/HEAD; do
    if git -C "$ROOT" rev-parse --verify -q "$ref^{commit}" >/dev/null; then
      base=$(git -C "$ROOT" merge-base HEAD "$ref" 2>/dev/null) || continue
      [ -n "$base" ] || continue
      printf '%s\n' "$base"
      return 0
    fi
  done
  return 1
}
BASE_REF=

backend_base_ref() {
  if [ -z "${BASE_REF:-}" ]; then
    BASE_REF=$(resolve_base_ref) \
      || fail "fm-backend baseline requires local main or origin/main; fetch the default branch before running this test"
  fi
  printf '%s\n' "$BASE_REF"
}

# Newest first-parent revision whose bin/backends/tmux.sh still uses the
# pre-exact permissive kill-window target. Content-addressed from history so the
# fixture stays historical on default-branch CI and on branches cut after the
# exact-selector change, where merge-base with main is self-referential.
resolve_permissive_tmux_kill_ref() {
  local commit body
  while IFS= read -r commit; do
    [ -n "$commit" ] || continue
    body=$(git -C "$ROOT" show "$commit:bin/backends/tmux.sh" 2>/dev/null) || continue
    # shellcheck disable=SC2016
    case "$body" in
      *'tmux kill-window -t "=$session:=$window"'*) continue ;;
    esac
    # shellcheck disable=SC2016
    case "$body" in
      *'tmux kill-window -t "$1"'*|*'tmux kill-window -t "$target"'*)
        printf '%s\n' "$commit"
        return 0
        ;;
    esac
  done < <(git -C "$ROOT" log --first-parent --format='%H' HEAD -- bin/backends/tmux.sh)
  return 1
}

# --- shared: a pre-refactor bin/ shim --------------------------------------
#
# build_old_bin echoes a directory whose bin/ subdir is the complete bin/ tree
# from BASE_REF.
# Materializing the whole historical tree keeps every entrypoint and sourced
# sibling on the same revision, while avoiding a hand-maintained dependency
# list that can omit a newly sourced helper and make the old process abort
# before it reaches the behavior under test.
# FM_ROOT_OVERRIDE pointed at this dir's root makes
# "$FM_ROOT/bin/fm-project-mode.sh" (etc.) resolve correctly.
# The teardown conformance case applies its explicitly historical tmux adapter
# after this complete baseline has been materialized.

build_old_bin() {  # <name> -> echoes root dir (root/bin/<script> is the entry point)
  local name=$1 root archive base_ref
  root="$TMP_ROOT/$name"
  archive="$root/bin.tar"
  mkdir -p "$root"
  base_ref=$(backend_base_ref)
  git -C "$ROOT" archive --format=tar "$base_ref" bin > "$archive" \
    || fail "old-bin shim: could not archive bin/ from $base_ref"
  tar -xf "$archive" -C "$root" \
    || fail "old-bin shim: could not extract bin/ from $base_ref"
  rm -f "$archive"
  printf '%s\n' "$root"
}

# --- fm-backend.sh unit tests ------------------------------------------------

test_backend_name_precedence() {
  local dir cfg
  dir="$TMP_ROOT/name-precedence"; cfg="$dir/config"
  mkdir -p "$cfg"

  # TMUX/HERDR_ENV/CMUX_WORKSPACE_ID explicitly unset in a subshell so this
  # stays deterministic regardless of the runtime this test suite itself
  # happens to execute inside (e.g. a real tmux pane, which is the normal case
  # for a captain's session).
  # fm_backend_name reads FM_BACKEND_CONFIG_DIR (bound once, at fm-backend.sh
  # source time, from FM_CONFIG_OVERRIDE); a later FM_CONFIG_OVERRIDE=... prefix
  # on the function call itself does not re-bind it, so these calls set
  # FM_BACKEND_CONFIG_DIR directly.
  [ "$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier PASEO_AGENT_ID; PATH="$FAKE_NONDARWIN_BIN:$PATH" FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name)" = tmux ] \
    || fail "fm_backend_name should default to tmux with no env/config/detection markers"

  printf 'tmux\n' > "$cfg/backend"
  [ "$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name)" = tmux ] \
    || fail "fm_backend_name should read config/backend"

  [ "$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; FM_BACKEND=tmux FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name)" = tmux ] \
    || fail "FM_BACKEND env should win over config/backend"

  pass "fm_backend_name: FM_BACKEND env > config/backend > default tmux"
}

# fm_backend_detect: environment-marker runtime auto-detection (mirrors
# fm-harness.sh's detect_own layer). Every case explicitly controls TMUX,
# HERDR_ENV, and CMUX_WORKSPACE_ID - and, where no detection is expected, the
# cmux fallback inputs (__CFBundleIdentifier plus a non-Darwin uname fake) -
# so results never depend on the ambient shell this suite runs inside (a real
# tmux pane or cmux tab, both normal cases for a captain's session).
test_backend_detect_t3_explicit_only() (
  FM_BACKEND_CONFIG_DIR="$TMP_ROOT/t3-detect-config"
  mkdir -p "$FM_BACKEND_CONFIG_DIR"
  FM_HOME="$TMP_ROOT/t3-home"
  mkdir -p "$FM_HOME"
  unset TMUX HERDR_ENV CMUX_WORKSPACE_ID FM_BACKEND
  # shellcheck disable=SC2329 # Called by the sourced backend detector.
  fm_backend_detect_cmux_fallback() { return 1; }
  if fm_backend_detect; then fail 'T3 must not auto-detect without its bearer'; fi
  printf 'test-bearer\n' > "$FM_BACKEND_CONFIG_DIR/t3code-token"
  if fm_backend_detect; then fail 'T3 must not auto-detect with its bearer'; fi
  printf 't3code\n' > "$FM_BACKEND_CONFIG_DIR/backend"
  [ "$(fm_backend_name)" = t3code ] || fail 'configured T3 must be selected explicitly'
  # shellcheck disable=SC2034 # Read by the sourced backend selector.
  FM_BACKEND=orca
  [ "$(fm_backend_name)" = orca ] || fail 'explicit Orca remains selectable ahead of T3'
  pass 'T3 requires explicit backend selection even with a configured server'
)

test_backend_detect_precedence() {
  local out

  if out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier PASEO_AGENT_ID; PATH="$FAKE_NONDARWIN_BIN:$PATH" fm_backend_detect); then
    fail "fm_backend_detect should return 1 (undetected) with no markers set, got '$out'"
  fi

  out=$(unset TMUX CMUX_WORKSPACE_ID PASEO_AGENT_ID; HERDR_ENV=1 fm_backend_detect) \
    || fail "fm_backend_detect should succeed when HERDR_ENV=1"
  [ "$out" = herdr ] || fail "fm_backend_detect should report herdr for HERDR_ENV=1 alone, got '$out'"

  out=$(unset HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; TMUX='fake,1,0' fm_backend_detect) \
    || fail "fm_backend_detect should succeed when \$TMUX is set"
  [ "$out" = tmux ] || fail "fm_backend_detect should report tmux for \$TMUX alone, got '$out'"

  out=$(unset TMUX HERDR_ENV PASEO_AGENT_ID; CMUX_WORKSPACE_ID='fake-uuid' fm_backend_detect) \
    || fail "fm_backend_detect should succeed when CMUX_WORKSPACE_ID is set"
  [ "$out" = cmux ] || fail "fm_backend_detect should report cmux for CMUX_WORKSPACE_ID alone, got '$out'"

  # Nesting: tmux started inside a herdr pane carries BOTH markers. Innermost
  # (tmux) must win, since that is the surface firstmate is actually running on.
  out=$(unset CMUX_WORKSPACE_ID PASEO_AGENT_ID; TMUX='fake,1,0' HERDR_ENV=1 fm_backend_detect) \
    || fail "fm_backend_detect should succeed with both markers present"
  [ "$out" = tmux ] || fail "fm_backend_detect should resolve nesting innermost-first (tmux over herdr), got '$out'"

  # Nesting: tmux started inside a cmux-provided shell carries BOTH markers.
  # cmux is a terminal application, not a nestable multiplexer, so the
  # innermost multiplexer (tmux) must still win.
  out=$(unset HERDR_ENV PASEO_AGENT_ID; TMUX='fake,1,0' CMUX_WORKSPACE_ID='fake-uuid' fm_backend_detect) \
    || fail "fm_backend_detect should succeed with tmux and cmux markers present"
  [ "$out" = tmux ] || fail "fm_backend_detect should resolve nesting innermost-first (tmux over cmux), got '$out'"

  # Nesting: herdr started inside a cmux-provided shell carries BOTH markers.
  # Same reasoning: herdr (the innermost multiplexer) must win over cmux.
  out=$(unset TMUX PASEO_AGENT_ID; HERDR_ENV=1 CMUX_WORKSPACE_ID='fake-uuid' fm_backend_detect) \
    || fail "fm_backend_detect should succeed with herdr and cmux markers present"
  [ "$out" = herdr ] || fail "fm_backend_detect should resolve nesting innermost-first (herdr over cmux), got '$out'"

  # Pathological: all three markers present. tmux still wins (innermost of all).
  out=$(TMUX='fake,1,0' HERDR_ENV=1 CMUX_WORKSPACE_ID='fake-uuid' fm_backend_detect) \
    || fail "fm_backend_detect should succeed with all three markers present"
  [ "$out" = tmux ] || fail "fm_backend_detect should resolve nesting innermost-first with all three markers (tmux wins), got '$out'"

  pass "fm_backend_detect: no markers -> undetected, HERDR_ENV=1 -> herdr, \$TMUX -> tmux, CMUX_WORKSPACE_ID -> cmux, nested combinations resolve innermost-first"
}

# fm_backend_detect's cmux FALLBACK signals (docs/cmux-backend.md "Runtime
# auto-detection"): cmux's bundled claude wrapper strips every CMUX_* env var
# on its passthrough path, so a claude-under-cmux firstmate has no
# CMUX_WORKSPACE_ID; detection then falls back to __CFBundleIdentifier and,
# after that, a process-ancestry walk - macOS-only, and never outranking the
# $TMUX/HERDR_ENV innermost-first checks.
test_backend_detect_cmux_fallback_bundle_id() {
  local dir fb out
  dir="$TMP_ROOT/detect-fallback-bundle"; mkdir -p "$dir"
  fb=$(make_cmux_fallback_fakebin "$dir")

  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$fb:$PATH" __CFBundleIdentifier='com.cmuxterm.app' fm_backend_detect) \
    || fail "fm_backend_detect should fall back to the cmux bundle id when CMUX_WORKSPACE_ID is absent"
  [ "$out" = cmux ] || fail "bundle-id fallback should report cmux, got '$out'"

  (
    unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID
    PATH="$fb:$PATH" __CFBundleIdentifier='com.cmuxterm.app' fm_backend_detect >/dev/null || exit 1
    [ "$FM_BACKEND_DETECT_SIGNAL" = bundle-id ] || exit 2
  ) || fail "bundle-id fallback should set FM_BACKEND_DETECT_SIGNAL=bundle-id (subshell exit $?)"

  # A foreign bundle id (an ordinary terminal app) must not match.
  if out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$fb:$PATH" FM_FAKE_PS_TABLE="$dir/no-table" __CFBundleIdentifier='com.apple.Terminal' fm_backend_detect); then
    fail "a non-cmux __CFBundleIdentifier should not detect cmux, got '$out'"
  fi

  pass "fm_backend_detect: falls back to __CFBundleIdentifier=com.cmuxterm.app when CMUX_WORKSPACE_ID is absent (signal bundle-id; foreign bundle ids rejected)"
}

test_backend_detect_cmux_fallback_requires_darwin() {
  local out
  if out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$FAKE_NONDARWIN_BIN:$PATH" __CFBundleIdentifier='com.cmuxterm.app' fm_backend_detect); then
    fail "the cmux fallback must be macOS-only (cmux itself is), got '$out' on a non-Darwin uname"
  fi
  pass "fm_backend_detect: the cmux fallback signals are macOS-only (inert on a non-Darwin uname)"
}

# The false positive the innermost-first ordering must keep absorbing: a tmux
# server started from a cmux tab inherits __CFBundleIdentifier=com.cmuxterm.app
# into every pane (verified live, docs/cmux-backend.md), so the bundle-id
# fallback WILL match inside such panes - $TMUX winning first is what keeps
# the result correct. Same for a herdr pane whose server was started from a
# cmux tab.
test_backend_detect_cmux_fallback_tmux_nested_false_positive() {
  local dir fb out
  dir="$TMP_ROOT/detect-fallback-nested"; mkdir -p "$dir"
  fb=$(make_cmux_fallback_fakebin "$dir")

  out=$(unset HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$fb:$PATH" TMUX='fake,1,0' __CFBundleIdentifier='com.cmuxterm.app' fm_backend_detect) \
    || fail "fm_backend_detect should still succeed with \$TMUX plus an inherited cmux bundle id"
  [ "$out" = tmux ] || fail "\$TMUX must win over an inherited cmux bundle id (tmux-inside-cmux pane), got '$out'"

  out=$(unset TMUX CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$fb:$PATH" HERDR_ENV=1 __CFBundleIdentifier='com.cmuxterm.app' fm_backend_detect) \
    || fail "fm_backend_detect should still succeed with HERDR_ENV=1 plus an inherited cmux bundle id"
  [ "$out" = herdr ] || fail "HERDR_ENV=1 must win over an inherited cmux bundle id (herdr-inside-cmux pane), got '$out'"

  pass "fm_backend_detect: an inherited cmux bundle id never outranks \$TMUX or HERDR_ENV (tmux/herdr-inside-cmux false positive absorbed)"
}

test_backend_detect_cmux_fallback_ancestry_pid_match() {
  local dir fb table
  dir="$TMP_ROOT/detect-ancestry-pid"; mkdir -p "$dir"
  fb=$(make_cmux_fallback_fakebin "$dir")
  table="$dir/ps-table"
  # $$ is this test script's own pid - the walk starts there. The cmux app
  # pid (66666) is matched via the lsappinfo bundle-id resolution, with a
  # deliberately non-standard install path so only the pid can match.
  printf '%s\t77777\t/bin/zsh\n77777\t66666\t/usr/bin/login\n66666\t1\t/home/x/Custom.app/Contents/MacOS/custom\n' "$$" > "$table"

  (
    unset TMUX HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier PASEO_AGENT_ID
    PATH="$fb:$PATH" FM_FAKE_PS_TABLE="$table" FM_FAKE_LSAPPINFO_OUT='"pid"=66666' fm_backend_detect >/dev/null || exit 1
    [ "$FM_BACKEND_DETECTED" = cmux ] || exit 2
    [ "$FM_BACKEND_DETECT_SIGNAL" = ancestry ] || exit 3
  ) || fail "ancestry fallback should detect cmux via the lsappinfo-resolved app pid (subshell exit $?)"

  pass "fm_backend_detect: ancestry fallback matches the lsappinfo-resolved (bundle-id) cmux app pid in the parent chain"
}

test_backend_detect_cmux_fallback_ancestry_comm_match() {
  local dir fb table
  dir="$TMP_ROOT/detect-ancestry-comm"; mkdir -p "$dir"
  fb=$(make_cmux_fallback_fakebin "$dir")
  table="$dir/ps-table"
  # lsappinfo resolves nothing (empty output, like the real one for a
  # non-running or non-GUI-visible app); the bundle-shaped comm path is the
  # remaining match, at a non-/Applications install location on purpose.
  printf '%s\t77777\t/bin/zsh\n77777\t66666\t/usr/bin/login\n66666\t1\t/home/x/Applications/cmux.app/Contents/MacOS/cmux\n' "$$" > "$table"

  (
    unset TMUX HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier FM_FAKE_LSAPPINFO_OUT PASEO_AGENT_ID
    PATH="$fb:$PATH" FM_FAKE_PS_TABLE="$table" fm_backend_detect >/dev/null || exit 1
    [ "$FM_BACKEND_DETECTED" = cmux ] || exit 2
    [ "$FM_BACKEND_DETECT_SIGNAL" = ancestry ] || exit 3
  ) || fail "ancestry fallback should detect cmux via a bundle-shaped comm path when lsappinfo resolves nothing (subshell exit $?)"

  pass "fm_backend_detect: ancestry fallback matches a bundle-shaped cmux comm path at any install location when lsappinfo cannot resolve a pid"
}

# From inside tmux, ancestry can never reach cmux: the tmux server reparents
# to launchd (verified live - the reference machine's own tmux server, started
# from a cmux tab, has ppid 1), so the walk stops at ppid 1 undetected. This
# pins the walk's launchd stop as the structural guarantee behind that.
test_backend_detect_cmux_fallback_ancestry_stops_at_launchd() {
  local dir fb table out
  dir="$TMP_ROOT/detect-ancestry-stop"; mkdir -p "$dir"
  fb=$(make_cmux_fallback_fakebin "$dir")
  table="$dir/ps-table"
  printf '%s\t77777\t/bin/zsh\n77777\t1\ttmux\n' "$$" > "$table"

  if out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier FM_FAKE_LSAPPINFO_OUT PASEO_AGENT_ID; PATH="$fb:$PATH" FM_FAKE_PS_TABLE="$table" fm_backend_detect); then
    fail "ancestry fallback should stop undetected at a launchd-reparented chain, got '$out'"
  fi
  pass "fm_backend_detect: ancestry fallback stops undetected at launchd (a reparented tmux server never reaches cmux)"
}

# The auto-detect NOTICE must say when cmux was selected via a fallback
# signal, so a captain can tell a wrapper-stripped claude-under-cmux spawn
# apart from the primary-marker case.
test_backend_name_cmux_fallback_notice() {
  local dir cfg fb out errfile
  dir="$TMP_ROOT/name-fallback-notice"; cfg="$dir/config-empty"; mkdir -p "$cfg"
  fb=$(make_cmux_fallback_fakebin "$dir")
  errfile="$dir/err.txt"

  : > "$errfile"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$fb:$PATH" __CFBundleIdentifier='com.cmuxterm.app' FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name 2>"$errfile")
  [ "$out" = cmux ] || fail "fm_backend_name should auto-detect cmux via the bundle-id fallback, got '$out'"
  assert_contains "$(cat "$errfile")" "FALLBACK signal __CFBundleIdentifier" \
    "the fallback-detected cmux notice did not name the bundle-id fallback signal"
  assert_contains "$(cat "$errfile")" "EXPERIMENTAL cmux backend" \
    "the fallback-detected cmux notice lost the experimental warning"
  assert_contains "$(cat "$errfile")" "--backend tmux" \
    "the fallback-detected cmux notice lost the opt-out"

  # The primary-marker notice is unchanged: it names CMUX_WORKSPACE_ID and
  # carries no FALLBACK wording.
  : > "$errfile"
  out=$(unset TMUX HERDR_ENV PASEO_AGENT_ID; CMUX_WORKSPACE_ID='fake-uuid' FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name 2>"$errfile")
  [ "$out" = cmux ] || fail "fm_backend_name should auto-detect cmux from CMUX_WORKSPACE_ID, got '$out'"
  assert_contains "$(cat "$errfile")" "(CMUX_WORKSPACE_ID)" \
    "the primary-marker cmux notice no longer names CMUX_WORKSPACE_ID"
  case "$(cat "$errfile")" in
    *FALLBACK*) fail "the primary-marker cmux notice must not carry FALLBACK wording" ;;
  esac

  pass "fm_backend_name: a fallback-detected cmux prints a NOTICE naming the fallback signal; the primary-marker notice is unchanged"
}

# fm_backend_name's auto-detect step: fires only when FM_BACKEND/config/backend
# are both absent, selects between the three markers exactly as
# fm_backend_detect does, and is loud only when it selects experimental cmux -
# never when it selects verified herdr or tmux (today's default-path behavior
# must stay byte-for-byte silent).
test_backend_name_autodetect_notice() {
  local dir cfg out errfile

  dir="$TMP_ROOT/name-autodetect"; cfg="$dir/config-empty"; mkdir -p "$cfg"
  errfile="$dir/err.txt"

  : > "$errfile"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier PASEO_AGENT_ID; PATH="$FAKE_NONDARWIN_BIN:$PATH" FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name 2>"$errfile")
  [ "$out" = tmux ] || fail "fm_backend_name should default to tmux with no detection markers, got '$out'"
  [ -s "$errfile" ] && fail "fm_backend_name must stay silent with no detection markers"$'\n'"$(cat "$errfile")"

  : > "$errfile"
  out=$(unset TMUX CMUX_WORKSPACE_ID PASEO_AGENT_ID; HERDR_ENV=1 FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name 2>"$errfile")
  [ "$out" = herdr ] || fail "fm_backend_name should auto-detect herdr from HERDR_ENV=1, got '$out'"
  [ ! -s "$errfile" ] || fail "fm_backend_name must keep verified Herdr auto-detection silent"$'\n'"$(cat "$errfile")"

  : > "$errfile"
  out=$(unset HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; TMUX='fake,1,0' FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name 2>"$errfile")
  [ "$out" = tmux ] || fail "fm_backend_name should auto-detect tmux from \$TMUX, got '$out'"
  [ -s "$errfile" ] && fail "auto-detecting tmux must stay silent (today's unchanged default-path behavior)"$'\n'"$(cat "$errfile")"

  : > "$errfile"
  out=$(unset TMUX HERDR_ENV PASEO_AGENT_ID; CMUX_WORKSPACE_ID='fake-uuid' FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name 2>"$errfile")
  [ "$out" = cmux ] || fail "fm_backend_name should auto-detect cmux from CMUX_WORKSPACE_ID, got '$out'"
  assert_contains "$(cat "$errfile")" "EXPERIMENTAL cmux backend" \
    "fm_backend_name did not print a loud notice when auto-detecting cmux"
  assert_contains "$(cat "$errfile")" "config/backend" \
    "fm_backend_name's cmux auto-detect notice did not name the opt-out"
  assert_contains "$(cat "$errfile")" "--backend tmux" \
    "fm_backend_name's cmux auto-detect notice did not name the --backend tmux opt-out"

  : > "$errfile"
  out=$(unset CMUX_WORKSPACE_ID PASEO_AGENT_ID; TMUX='fake,1,0' HERDR_ENV=1 FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name 2>"$errfile")
  [ "$out" = tmux ] || fail "nested tmux-in-herdr should auto-detect tmux (innermost first), got '$out'"
  [ -s "$errfile" ] && fail "nested tmux-in-herdr auto-detect (result tmux) must stay silent"$'\n'"$(cat "$errfile")"

  : > "$errfile"
  out=$(unset HERDR_ENV PASEO_AGENT_ID; TMUX='fake,1,0' CMUX_WORKSPACE_ID='fake-uuid' FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name 2>"$errfile")
  [ "$out" = tmux ] || fail "nested tmux-in-cmux should auto-detect tmux (innermost first), got '$out'"
  [ -s "$errfile" ] && fail "nested tmux-in-cmux auto-detect (result tmux) must stay silent"$'\n'"$(cat "$errfile")"

  pass "fm_backend_name: verified Herdr and tmux stay silent while experimental cmux remains loud"
}

# Paseo is explicit-only (docs/paseo-backend.md "Selection is explicit"):
# its ambient markers (PASEO_AGENT_ID, the sh.paseo.desktop bundle id) leak
# into every descendant process, so they must never select it. Only
# FM_BACKEND, config/backend, or --backend reach paseo.
test_backend_paseo_is_never_autodetected() {
  local dir cfg cfg_paseo out errfile

  dir="$TMP_ROOT/paseo-explicit-only"; cfg="$dir/config-empty"; cfg_paseo="$dir/config-paseo"
  mkdir -p "$cfg" "$cfg_paseo"; printf 'paseo\n' > "$cfg_paseo/backend"
  errfile="$dir/err.txt"

  if out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier; PATH="$FAKE_NONDARWIN_BIN:$PATH" PASEO_AGENT_ID=agent-1 fm_backend_detect); then
    fail "fm_backend_detect must not report a backend from PASEO_AGENT_ID alone, got '$out'"
  fi
  if out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$FAKE_NONDARWIN_BIN:$PATH" __CFBundleIdentifier=sh.paseo.desktop fm_backend_detect); then
    fail "fm_backend_detect must not report a backend from the sh.paseo.desktop bundle id, got '$out'"
  fi
  if out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID; PATH="$FAKE_NONDARWIN_BIN:$PATH" PASEO_AGENT_ID=agent-1 PASEO_TERMINAL_ID=t-1 PASEO_WORKSPACE_ID=wks_1 __CFBundleIdentifier=sh.paseo.desktop fm_backend_detect); then
    fail "fm_backend_detect must not report a backend from any combination of Paseo markers, got '$out'"
  fi

  : > "$errfile"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID; PATH="$FAKE_NONDARWIN_BIN:$PATH" PASEO_AGENT_ID=agent-1 __CFBundleIdentifier=sh.paseo.desktop FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name 2>"$errfile")
  [ "$out" = tmux ] || fail "fm_backend_name inside a Paseo environment with nothing configured must default to tmux, got '$out'"
  [ -s "$errfile" ] && fail "the tmux default inside Paseo must stay silent"$'\n'"$(cat "$errfile")"

  out=$(unset HERDR_ENV CMUX_WORKSPACE_ID; TMUX='fake,1,0' PASEO_AGENT_ID=agent-1 fm_backend_detect)
  [ "$out" = tmux ] || fail "tmux started from a Paseo tab still detects tmux, got '$out'"

  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier; FM_BACKEND=paseo FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name)
  [ "$out" = paseo ] || fail "FM_BACKEND=paseo must select paseo, got '$out'"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier; FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg_paseo" fm_backend_name)
  [ "$out" = paseo ] || fail "config/backend=paseo must select paseo, got '$out'"

  pass "fm_backend_detect/fm_backend_name: paseo is never auto-detected from PASEO_* markers or its bundle id (tmux default stays silent); only FM_BACKEND or config/backend select it"
}

# Rex auto-detection (docs/rex-backend.md "Auto-detection"): TERM_PROGRAM=rex
# with REX_BLOCK selects rex silently; tmux and herdr nested inside a Rex block
# win (innermost first), and a nested tmux keeps the inherited REX_BLOCK while
# rewriting TERM_PROGRAM, so REX_BLOCK alone must never select rex.
test_backend_rex_autodetect() {
  local dir cfg cfg_tmux out errfile rex_block
  dir="$TMP_ROOT/rex-autodetect"; cfg="$dir/config-empty"; cfg_tmux="$dir/config-tmux"
  mkdir -p "$cfg" "$cfg_tmux"; printf 'tmux\n' > "$cfg_tmux/backend"
  errfile="$dir/err.txt"
  rex_block='block:01a161a0-3364-72a7-8f87-97e42e4e5ea6'

  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; TERM_PROGRAM=rex REX_BLOCK="$rex_block" fm_backend_detect) \
    || fail "fm_backend_detect should succeed inside a Rex block"
  [ "$out" = rex ] || fail "fm_backend_detect should report rex for TERM_PROGRAM=rex with REX_BLOCK, got '$out'"

  : > "$errfile"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; TERM_PROGRAM=rex REX_BLOCK="$rex_block" FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name 2>"$errfile")
  [ "$out" = rex ] || fail "fm_backend_name should auto-detect rex, got '$out'"
  [ -s "$errfile" ] && fail "Rex auto-detection must stay silent"$'\n'"$(cat "$errfile")"

  if out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier PASEO_AGENT_ID; PATH="$FAKE_NONDARWIN_BIN:$PATH" TERM_PROGRAM=tmux REX_BLOCK="$rex_block" fm_backend_detect); then
    fail "an inherited REX_BLOCK without TERM_PROGRAM=rex must not detect a backend, got '$out'"
  fi
  if out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier PASEO_AGENT_ID REX_BLOCK; PATH="$FAKE_NONDARWIN_BIN:$PATH" TERM_PROGRAM=rex fm_backend_detect); then
    fail "TERM_PROGRAM=rex without REX_BLOCK must not detect rex, got '$out'"
  fi

  out=$(unset HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; TMUX='fake,1,0' TERM_PROGRAM=rex REX_BLOCK="$rex_block" fm_backend_detect)
  [ "$out" = tmux ] || fail "tmux nested in a Rex block should detect tmux, got '$out'"
  out=$(unset TMUX CMUX_WORKSPACE_ID PASEO_AGENT_ID; HERDR_ENV=1 TERM_PROGRAM=rex REX_BLOCK="$rex_block" fm_backend_detect)
  [ "$out" = herdr ] || fail "herdr nested in a Rex block should detect herdr, got '$out'"
  out=$(unset TMUX HERDR_ENV PASEO_AGENT_ID; CMUX_WORKSPACE_ID='fake-uuid' TERM_PROGRAM=rex REX_BLOCK="$rex_block" fm_backend_detect)
  [ "$out" = rex ] || fail "Rex running inside a cmux shell should detect rex (the innermost multiplexer), got '$out'"

  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; TERM_PROGRAM=rex REX_BLOCK="$rex_block" FM_BACKEND=tmux FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name)
  [ "$out" = tmux ] || fail "FM_BACKEND must win over Rex auto-detection, got '$out'"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; TERM_PROGRAM=rex REX_BLOCK="$rex_block" FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg_tmux" fm_backend_name)
  [ "$out" = tmux ] || fail "config/backend must win over Rex auto-detection, got '$out'"

  fm_backend_validate_spawn rex 2>/dev/null || fail "rex must be a known spawn-capable backend"

  pass "fm_backend_detect/fm_backend_name: TERM_PROGRAM=rex + REX_BLOCK -> rex (silent); nested tmux/herdr win; REX_BLOCK alone never selects rex; explicit config wins"
}

# Herdr app auto-detection (docs/hc-backend.md "Runtime auto-detection"):
# the app-terminal signal is the terminal's own herdr.space label read from a
# live core socket (never a bare HC_TERMINAL_* marker set), bound to the
# already-running core a spawn reaches - hc's measured layout puts the
# default session at $XDG_RUNTIME_DIR/herdr-core/default.sock - so a
# terminal on another core never selects (the adapter would otherwise start
# that core). A live herdr-app.sock or open window is NOT a signal: it
# reaches every host process, so a marker-less firstmate must stay
# undetected however the app home and spawn core look.
test_backend_detect_herdr_app() {
  local dir fb cfg cfg_tmux out errfile sockdir sock run other apphome lpid opid
  command -v python3 >/dev/null 2>&1 || { pass "skip: python3 absent; the herdr-app probes need its unix connect"; return; }
  command -v jq >/dev/null 2>&1 || { pass "skip: jq absent; the hc toolchain check needs it"; return; }

  dir="$TMP_ROOT/herdr-app-detect"; fb="$dir/fakebin"; cfg="$dir/config-empty"; cfg_tmux="$dir/config-tmux"
  mkdir -p "$dir" "$fb" "$cfg" "$cfg_tmux"; printf 'tmux\n' > "$cfg_tmux/backend"
  errfile="$dir/err.txt"
  # AF_UNIX paths cap near 104 bytes; deep tmp roots overflow them, so every
  # bound socket lives under a short /tmp dir.
  sockdir=$(mktemp -d /tmp/fm-be.XXXXXX) || fail "mktemp for the socket dir failed"
  # A fake herdr-core: --version self-identifies as `hc $FM_FAKE_HC_VERSION`
  # (9.9.9 default); `get` echoes the record in $FM_FAKE_HC_GET. Every other
  # call fails, so detection plumbing is all this stub can ever answer.
  cat > "$fb/herdr-core" <<'SH'
#!/bin/sh
case "${1:-}" in
  --version) printf 'hc %s\n' "${FM_FAKE_HC_VERSION:-9.9.9}" ;;
  get) printf '%s\n' "${FM_FAKE_HC_GET:-{\}}" ;;
  *) exit 3 ;;
esac
SH
  chmod +x "$fb/herdr-core"

  # live_sock <path>: park a real listening unix socket for the probes.
  live_sock() {
    python3 -c 'import socket,sys,time; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(5); time.sleep(300)' "$1" >/dev/null 2>&1 &
    echo $!
  }

  # --- app-terminal: the terminal's own core record carries herdr.space ----
  run="$sockdir/run"; mkdir -p "$run/herdr-core"
  sock="$run/herdr-core/default.sock"
  lpid=$(live_sock "$sock"); sleep 0.2
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$fb:$PATH" XDG_RUNTIME_DIR="$run" \
    FM_FAKE_HC_GET='{"labels":{"herdr.space":"fm-app","herdr.tab":"x"}}' \
    HC_TERMINAL_ID=t2 HC_TERMINAL_SOCKET="$sock" fm_backend_detect \
    && [ "$FM_BACKEND_DETECT_SIGNAL" = app-terminal ]) \
    || fail "fm_backend_detect should detect an app-projected terminal with signal app-terminal"
  [ "$out" = hc ] || fail "an app-projected terminal must detect hc, got '$out'"

  # A labeled terminal on a core other than the one a spawn reaches (here the
  # session named by HC_SESSION, or the FM_HC_SOCKET pin) never selects: the
  # spawn would land on, or start, a different core.
  other="$run/herdr-core/other.sock"
  opid=$(live_sock "$other"); sleep 0.2
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$fb:$PATH" XDG_RUNTIME_DIR="$run" \
    FM_FAKE_HC_GET='{"labels":{"herdr.space":"fm-app"}}' HC_SESSION=elsewhere \
    HC_TERMINAL_ID=t2 HC_TERMINAL_SOCKET="$sock" fm_backend_detect) \
    && fail "a terminal whose core is not the spawn session's core must not select hc, got '$out'"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$fb:$PATH" XDG_RUNTIME_DIR="$run" \
    FM_FAKE_HC_GET='{"labels":{"herdr.space":"fm-app"}}' FM_HC_SOCKET="$other" \
    HC_TERMINAL_ID=t2 HC_TERMINAL_SOCKET="$sock" fm_backend_detect) \
    && fail "a terminal off the FM_HC_SOCKET-pinned core must not select hc, got '$out'"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$fb:$PATH" XDG_RUNTIME_DIR="$run" \
    FM_FAKE_HC_GET='{"labels":{"herdr.space":"fm-app"}}' HC_SESSION=other \
    HC_TERMINAL_ID=t2 HC_TERMINAL_SOCKET="$other" fm_backend_detect \
    && [ "$FM_BACKEND_DETECT_SIGNAL" = app-terminal ]) \
    || fail "a labeled terminal on the HC_SESSION core must select hc with signal app-terminal"
  kill "$opid" 2>/dev/null; wait "$opid" 2>/dev/null
  kill "$lpid" 2>/dev/null; wait "$lpid" 2>/dev/null

  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$fb:$PATH" XDG_RUNTIME_DIR="$run" \
    HC_TERMINAL_ID=t2 HC_TERMINAL_SOCKET="$sock" fm_backend_detect) \
    && fail "the app-terminal check must skip a dead socket (and must not autostart a core), got '$out'"
  # A dead socket is never probed further: nothing may have replaced the file
  # and no core may have been spawned for it.
  [ ! -e "$sock" ] || [ -S "$sock" ] || fail "the app-terminal probe created state at the dead socket path"
  rm -f "$sock"

  lpid=$(live_sock "$sock"); sleep 0.2
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$fb:$PATH" XDG_RUNTIME_DIR="$run" \
    FM_FAKE_HC_GET='{"labels":{"herdr.space":"","herdr.tab":"x"}}' \
    HC_TERMINAL_ID=t2 HC_TERMINAL_SOCKET="$sock" fm_backend_detect) \
    && fail "an empty herdr.space label is not an app-terminal claim, got '$out'"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$fb:$PATH" XDG_RUNTIME_DIR="$run" \
    FM_FAKE_HC_GET='{"labels":{"probe":"cli"}}' \
    HC_TERMINAL_ID=t1 HC_TERMINAL_SOCKET="$sock" fm_backend_detect) \
    && fail "an unlabeled hc terminal is not an app-terminal claim, got '$out'"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$fb:$PATH" \
    FM_FAKE_HC_GET='{"labels":{"herdr.space":"fm-app"}}' \
    HC_TERMINAL_ID=t2 fm_backend_detect) \
    && fail "HC_TERMINAL_ID without a socket never reaches the record check, got '$out'"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="/usr/bin:/bin" XDG_RUNTIME_DIR="$run" \
    HC_TERMINAL_ID=t2 HC_TERMINAL_SOCKET="$sock" FM_HC_BIN=/nonexistent/hc fm_backend_detect && exit 9; \
    [ "${FM_BACKEND_DETECT_SIGNAL:-}" = app-terminal-unusable ]) \
    || fail "a live terminal with no usable hc must stay undetected with signal app-terminal-unusable, got '$out'"
  [ -z "$out" ] || fail "a live terminal with no usable hc must print no backend, got '$out'"
  # A self-identifying binary BELOW the adapter's verified minimum is equally
  # unusable: the spawn's container gate would only refuse it later.
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$fb:$PATH" XDG_RUNTIME_DIR="$run" \
    FM_FAKE_HC_VERSION=0.1.13 FM_FAKE_HC_GET='{"labels":{"herdr.space":"fm-app"}}' \
    HC_TERMINAL_ID=t2 HC_TERMINAL_SOCKET="$sock" fm_backend_detect && exit 9; \
    [ "${FM_BACKEND_DETECT_SIGNAL:-}" = app-terminal-unusable ]) \
    || fail "a live terminal with a below-minimum hc must stay undetected with signal app-terminal-unusable, got '$out'"
  [ -z "$out" ] || fail "a live terminal with a below-minimum hc must print no backend, got '$out'"
  kill "$lpid" 2>/dev/null; wait "$lpid" 2>/dev/null

  # --- earlier surface markers still win over the app signals --------------
  rm -f "$sock"
  lpid=$(live_sock "$sock"); sleep 0.2
  out=$(unset HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$fb:$PATH" \
    FM_FAKE_HC_GET='{"labels":{"herdr.space":"fm-app"}}' \
    TMUX='fake,1,0' HC_TERMINAL_ID=t2 HC_TERMINAL_SOCKET="$sock" fm_backend_detect)
  [ "$out" = tmux ] || fail "tmux nested inside an app terminal must keep tmux, got '$out'"
  out=$(unset TMUX CMUX_WORKSPACE_ID PASEO_AGENT_ID; PATH="$fb:$PATH" \
    FM_FAKE_HC_GET='{"labels":{"herdr.space":"fm-app"}}' \
    HERDR_ENV=1 HC_TERMINAL_ID=t2 HC_TERMINAL_SOCKET="$sock" fm_backend_detect)
  [ "$out" = herdr ] || fail "a herdr marker inside an app terminal must keep herdr, got '$out'"
  kill "$lpid" 2>/dev/null; wait "$lpid" 2>/dev/null

  # --- app-window is not a signal: a live herdr-app.sock or open window ---
  # reaches every process on the host, so it cannot tell a firstmate inside
  # an app terminal from one on a bare shell while the window is open
  # elsewhere (verified live against the real app). With no app-terminal
  # claim a marker-less process must stay undetected - and record no
  # signal - however the app home and spawn core look.
  apphome="$sockdir/apphome"; mkdir -p "$apphome"
  lpid=$(live_sock "$apphome/herdr-app.sock"); sleep 0.2
  rm -f "$sock"
  opid=$(live_sock "$sock"); sleep 0.2
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID HC_TERMINAL_ID HC_TERMINAL_SOCKET; PATH="$fb:$PATH" \
    XDG_RUNTIME_DIR="$run" HERDR_APP_HOME="$apphome" fm_backend_detect && exit 9; \
    [ -z "${FM_BACKEND_DETECT_SIGNAL:-}" ]) \
    || fail "a live app window over a running spawn core must not select hc and must record no signal, got '$out' signal '${FM_BACKEND_DETECT_SIGNAL:-}'"
  [ -z "$out" ] || fail "a marker-less process must print no backend while a window is open, got '$out'"

  # The same non-verdict under XDG_CONFIG_HOME resolution, over a session
  # with no running core, and under the state-dir socket layout: no app-home
  # or core shape can substitute for a terminal-level claim, and detection
  # may create no state.
  mkdir -p "$sockdir/xdg/herdr-app"; ln -sf "$apphome/herdr-app.sock" "$sockdir/xdg/herdr-app/herdr-app.sock" 2>/dev/null || :
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID HC_TERMINAL_ID HC_TERMINAL_SOCKET; PATH="$fb:$PATH" \
    XDG_RUNTIME_DIR="$run" XDG_CONFIG_HOME="$sockdir/xdg" fm_backend_detect) \
    && fail "an app window resolved under XDG_CONFIG_HOME must not select hc, got '$out'"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID HC_TERMINAL_ID HC_TERMINAL_SOCKET; PATH="$fb:$PATH" \
    XDG_RUNTIME_DIR="$run" HC_SESSION=app1 HERDR_APP_HOME="$apphome" fm_backend_detect) \
    && fail "a live window over a session with no running core must not select hc, got '$out'"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID HC_TERMINAL_ID HC_TERMINAL_SOCKET XDG_RUNTIME_DIR; PATH="$fb:$PATH" \
    XDG_STATE_HOME="$sockdir/state" HERDR_APP_HOME="$apphome" fm_backend_detect) \
    && fail "a live window under the state-dir layout must not select hc, got '$out'"
  [ ! -e "$run/herdr-core/app1.sock" ] && [ ! -e "$sockdir/state" ] \
    || fail "detection created core state for a session that was not running"
  mkdir -p "$sockdir/state/herdr-core/default"
  kill "$opid" 2>/dev/null; wait "$opid" 2>/dev/null
  opid=$(live_sock "$sockdir/state/herdr-core/default/default.sock"); sleep 0.2
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID HC_TERMINAL_ID HC_TERMINAL_SOCKET XDG_RUNTIME_DIR; PATH="$fb:$PATH" \
    XDG_STATE_HOME="$sockdir/state" HERDR_APP_HOME="$apphome" fm_backend_detect) \
    && fail "a live window over a running state-dir core must not select hc, got '$out'"
  kill "$opid" 2>/dev/null; wait "$opid" 2>/dev/null

  # A stale socket file changes nothing - the app home is never probed for
  # selection at all.
  kill "$lpid" 2>/dev/null; wait "$lpid" 2>/dev/null
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID HC_TERMINAL_ID HC_TERMINAL_SOCKET; PATH="$fb:$PATH" \
    HERDR_APP_HOME="$apphome" fm_backend_detect) \
    && fail "a stale herdr-app.sock must not select hc, got '$out'"
  rm -f "$apphome/herdr-app.sock" "$sockdir/xdg/herdr-app/herdr-app.sock"

  # An unusable hc toolchain beside a live window is equally silent: there
  # is no candidate, so there is nothing to name.
  lpid=$(live_sock "$apphome/herdr-app.sock"); sleep 0.2
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID HC_TERMINAL_ID HC_TERMINAL_SOCKET; PATH="/usr/bin:/bin" \
    HERDR_APP_HOME="$apphome" FM_HC_BIN=/nonexistent/hc fm_backend_detect && exit 9; \
    [ -z "${FM_BACKEND_DETECT_SIGNAL:-}" ]) \
    || fail "a live window with no usable hc must stay silently undetected, got signal '${FM_BACKEND_DETECT_SIGNAL:-}'"
  [ -z "$out" ] || fail "a live window with no usable hc must print no backend, got '$out'"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID HC_TERMINAL_ID HC_TERMINAL_SOCKET; PATH="$fb:$PATH" \
    FM_FAKE_HC_VERSION=0.1.13 HERDR_APP_HOME="$apphome" fm_backend_detect && exit 9; \
    [ -z "${FM_BACKEND_DETECT_SIGNAL:-}" ]) \
    || fail "a live window with a below-minimum hc must stay silently undetected, got signal '${FM_BACKEND_DETECT_SIGNAL:-}'"
  [ -z "$out" ] || fail "a live window with a below-minimum hc must print no backend, got '$out'"
  kill "$lpid" 2>/dev/null; wait "$lpid" 2>/dev/null
  rm -rf "$sockdir"

  pass "fm_backend_detect: app-terminal (live spawn core + herdr.space label) selects hc; a live herdr-app.sock or open window is never a signal for a marker-less process; another core, a stopped core, dead/stale/missing evidence, and unusable toolchains never switch"
}

# fm_backend_name notices and explicit precedence for the Herdr app signal:
# an auto-selected hc names its signal and the opt-out, while a live app
# window that cannot identify this process as an app terminal resolves the
# default silently. A live app-terminal candidate with an unusable
# toolchain prints the missing piece instead of switching.
test_backend_name_herdr_app() {
  local dir fb cfg cfg_tmux out errfile apphome lpid cpid sockdir run
  command -v python3 >/dev/null 2>&1 || { pass "skip: python3 absent; the herdr-app probes need its unix connect"; return; }
  command -v jq >/dev/null 2>&1 || { pass "skip: jq absent; the hc toolchain check needs it"; return; }

  dir="$TMP_ROOT/herdr-app-name"; fb="$dir/fakebin"; cfg="$dir/config-empty"; cfg_tmux="$dir/config-tmux"
  mkdir -p "$dir" "$fb" "$cfg" "$cfg_tmux"; printf 'tmux\n' > "$cfg_tmux/backend"
  errfile="$dir/err.txt"; : > "$errfile"
  sockdir=$(mktemp -d /tmp/fm-bn.XXXXXX) || fail "mktemp for the socket dir failed"
  cat > "$fb/herdr-core" <<'SH'
#!/bin/sh
case "${1:-}" in
  --version) printf 'hc %s\n' "${FM_FAKE_HC_VERSION:-9.9.9}" ;;
  get) printf '%s\n' "${FM_FAKE_HC_GET:-{\}}" ;;
  *) exit 3 ;;
esac
SH
  chmod +x "$fb/herdr-core"
  live_sock() {
    python3 -c 'import socket,sys,time; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(5); time.sleep(300)' "$1" >/dev/null 2>&1 &
    echo $!
  }

  apphome="$sockdir/apphome"; mkdir -p "$apphome"
  run="$sockdir/run"; mkdir -p "$run/herdr-core"
  lpid=$(live_sock "$apphome/herdr-app.sock"); sleep 0.2
  cpid=$(live_sock "$run/herdr-core/default.sock"); sleep 0.2
  : > "$errfile"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID HC_TERMINAL_ID HC_TERMINAL_SOCKET; PATH="$fb:$PATH" \
    XDG_RUNTIME_DIR="$run" HERDR_APP_HOME="$apphome" FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name 2>"$errfile")
  [ "$out" = tmux ] || fail "a live app window must keep a marker-less process on the default backend, got '$out'"
  [ -s "$errfile" ] && fail "a live app window alone resolves silently - no signal, no notice"$'\n'"$(cat "$errfile")"

  # Explicit settings win without detection or a notice.
  : > "$errfile"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID HC_TERMINAL_ID HC_TERMINAL_SOCKET; PATH="$fb:$PATH" \
    HERDR_APP_HOME="$apphome" FM_BACKEND=herdr FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name 2>"$errfile")
  [ "$out" = herdr ] || fail "FM_BACKEND must win over app detection, got '$out'"
  [ -s "$errfile" ] && fail "an explicit FM_BACKEND must not print the auto-detect notice"$'\n'"$(cat "$errfile")"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID HC_TERMINAL_ID HC_TERMINAL_SOCKET; PATH="$fb:$PATH" \
    HERDR_APP_HOME="$apphome" FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg_tmux" fm_backend_name 2>"$errfile")
  [ "$out" = tmux ] || fail "config/backend must win over app detection, got '$out'"

  # A live window with no usable toolchain: still no candidate, still silent.
  : > "$errfile"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID HC_TERMINAL_ID HC_TERMINAL_SOCKET; PATH="/usr/bin:/bin" \
    HERDR_APP_HOME="$apphome" FM_HC_BIN=/nonexistent/hc FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name 2>"$errfile")
  [ "$out" = tmux ] || fail "an unusable hc toolchain must keep the default backend, got '$out'"
  [ -s "$errfile" ] && fail "a live window with an unusable toolchain resolves silently - there is no candidate to name"$'\n'"$(cat "$errfile")"

  # A live hc terminal with no usable toolchain: no switch, notice names the gap.
  : > "$errfile"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID HERDR_APP_HOME; PATH="/usr/bin:/bin" \
    XDG_RUNTIME_DIR="$run" HC_TERMINAL_ID=t4 HC_TERMINAL_SOCKET="$run/herdr-core/default.sock" \
    FM_HC_BIN=/nonexistent/hc FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name 2>"$errfile")
  [ "$out" = tmux ] || fail "a live hc terminal with an unusable toolchain must keep the default backend, got '$out'"
  grep -q 'running in a live hc terminal (default:t4) but no usable hc toolchain' "$errfile" \
    || fail "the terminal unusable notice must name the terminal and the missing toolchain"$'\n'"$(cat "$errfile")"

  # A live window whose spawn session has no running core: still no
  # candidate, silently, and no core gets started.
  : > "$errfile"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID PASEO_AGENT_ID HC_TERMINAL_ID HC_TERMINAL_SOCKET; PATH="$fb:$PATH" \
    XDG_RUNTIME_DIR="$run" HC_SESSION=app1 HERDR_APP_HOME="$apphome" FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name 2>"$errfile")
  [ "$out" = tmux ] || fail "a live window with no running spawn core must keep the default backend, got '$out'"
  [ -s "$errfile" ] && fail "a live window with no running core resolves silently"$'\n'"$(cat "$errfile")"
  [ ! -e "$run/herdr-core/app1.sock" ] || fail "resolving the backend must not start the app1 core"
  kill "$cpid" 2>/dev/null; wait "$cpid" 2>/dev/null
  kill "$lpid" 2>/dev/null; wait "$lpid" 2>/dev/null
  rm -rf "$sockdir"

  pass "fm_backend_name: a live app window never selects hc for a marker-less process and resolves silently; explicit settings win; a live app-terminal candidate with an unusable toolchain names the missing piece"
}

# Tern is explicit-only (docs/tern-backend.md "Selection is explicit"): the
# TERM_PROGRAM=tern and TERN_PANE markers reach every descendant process of a
# Tern block, including a tmux server or Herdr client started inside it, so they
# must never select it. Only FM_BACKEND, config/backend, or --backend reach tern.
test_backend_tern_is_never_autodetected() {
  local dir cfg cfg_tern out errfile

  dir="$TMP_ROOT/tern-explicit-only"; cfg="$dir/config-empty"; cfg_tern="$dir/config-tern"
  mkdir -p "$cfg" "$cfg_tern"; printf 'tern\n' > "$cfg_tern/backend"
  errfile="$dir/err.txt"

  if out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier; PATH="$FAKE_NONDARWIN_BIN:$PATH" TERM_PROGRAM=tern TERN_PANE=9223372036854775807 fm_backend_detect); then
    fail "fm_backend_detect must not report a backend from the Tern block markers, got '$out'"
  fi
  if out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier; PATH="$FAKE_NONDARWIN_BIN:$PATH" TERM_PROGRAM=tern TERN_PANE=7 TERN_PANE_SOCKET=/run/tern/pane.sock TERN_WINDOW_KEY=win-key TERN_WINDOW_SOCKET=/run/tern/window.sock TERN_IDENTITY=ident fm_backend_detect); then
    fail "fm_backend_detect must not report a backend from any combination of Tern markers, got '$out'"
  fi

  : > "$errfile"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier; PATH="$FAKE_NONDARWIN_BIN:$PATH" TERM_PROGRAM=tern TERN_PANE=7 FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name 2>"$errfile")
  [ "$out" = tmux ] || fail "fm_backend_name inside a Tern block with nothing configured must default to tmux, got '$out'"
  [ -s "$errfile" ] && fail "the tmux default inside a Tern block must stay silent"$'\n'"$(cat "$errfile")"

  # A multiplexer started inside a Tern block still detects itself.
  out=$(unset HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier; PATH="$FAKE_NONDARWIN_BIN:$PATH" TMUX='fake,1,0' TERM_PROGRAM=tern TERN_PANE=7 fm_backend_detect)
  [ "$out" = tmux ] || fail "tmux started inside a Tern block still detects tmux, got '$out'"
  out=$(unset TMUX CMUX_WORKSPACE_ID __CFBundleIdentifier; PATH="$FAKE_NONDARWIN_BIN:$PATH" HERDR_ENV=1 TERM_PROGRAM=tern TERN_PANE=7 fm_backend_detect)
  [ "$out" = herdr ] || fail "herdr started inside a Tern block still detects herdr, got '$out'"

  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier; FM_BACKEND=tern FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name)
  [ "$out" = tern ] || fail "FM_BACKEND=tern must select tern, got '$out'"
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier; FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg_tern" fm_backend_name)
  [ "$out" = tern ] || fail "config/backend=tern must select tern, got '$out'"

  # An explicit choice of another backend beats the ambient Tern markers.
  out=$(unset TMUX HERDR_ENV CMUX_WORKSPACE_ID __CFBundleIdentifier; PATH="$FAKE_NONDARWIN_BIN:$PATH" TERM_PROGRAM=tern TERN_PANE=7 FM_BACKEND=tmux FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name)
  [ "$out" = tmux ] || fail "FM_BACKEND=tmux should win over ambient Tern markers, got '$out'"

  pass "fm_backend_detect/fm_backend_name: tern is never auto-detected from TERM_PROGRAM/TERN_PANE (tmux default stays silent, a nested tmux or herdr still detects itself); only FM_BACKEND or config/backend select it"
}

test_backend_dispatch_tables_include_tern() {
  local tools
  tools=$(fm_backend_required_tools tern) || fail "fm_backend_required_tools should know tern"
  [ "$tools" = 'tern jq treehouse' ] || fail "tern should require exactly its CLI, jq and treehouse, got '$tools'"
  fm_backend_visible_capture_supported tern || fail "tern should advertise a viewport-only capture (capture without --scrollback)"
  fm_backend_has_push tern && fail "tern must not claim a native push stream (tern events has no verified agent-transition kinds)"
  pass "fm_backend dispatch tables: tern requires tern+jq+treehouse, has visible capture, declares no push stream"
}

# Explicit configuration (FM_BACKEND env or config/backend) always wins over
# runtime auto-detection, even when a detection marker points the other way.
test_backend_name_explicit_beats_detection() {
  local dir cfg out

  dir="$TMP_ROOT/name-explicit-beats-detect"
  cfg="$dir/config-tmux"; mkdir -p "$cfg"; printf 'tmux\n' > "$cfg/backend"
  mkdir -p "$dir/config-empty"

  # fm_backend_name reads FM_BACKEND_CONFIG_DIR (bound once, at fm-backend.sh
  # source time, from FM_CONFIG_OVERRIDE); a later FM_CONFIG_OVERRIDE=... prefix
  # on the function call itself does not re-bind it, so these calls set
  # FM_BACKEND_CONFIG_DIR directly to control which config dir is checked.
  out=$(unset TMUX; HERDR_ENV=1 FM_BACKEND=tmux FM_BACKEND_CONFIG_DIR="$dir/config-empty" fm_backend_name)
  [ "$out" = tmux ] || fail "FM_BACKEND=tmux should win over an ambient HERDR_ENV=1 auto-detect marker, got '$out'"

  out=$(unset TMUX; HERDR_ENV=1 FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name)
  [ "$out" = tmux ] || fail "config/backend=tmux should win over an ambient HERDR_ENV=1 auto-detect marker, got '$out'"

  # The same opt-out must work for an ambient cmux auto-detect marker: a
  # captain who is running firstmate inside a cmux terminal but explicitly
  # wants tmux is never overridden by CMUX_WORKSPACE_ID.
  out=$(unset TMUX HERDR_ENV PASEO_AGENT_ID; CMUX_WORKSPACE_ID='fake-uuid' FM_BACKEND=tmux FM_BACKEND_CONFIG_DIR="$dir/config-empty" fm_backend_name)
  [ "$out" = tmux ] || fail "FM_BACKEND=tmux should win over an ambient CMUX_WORKSPACE_ID auto-detect marker, got '$out'"

  out=$(unset TMUX HERDR_ENV PASEO_AGENT_ID; CMUX_WORKSPACE_ID='fake-uuid' FM_BACKEND='' FM_BACKEND_CONFIG_DIR="$cfg" fm_backend_name)
  [ "$out" = tmux ] || fail "config/backend=tmux should win over an ambient CMUX_WORKSPACE_ID auto-detect marker, got '$out'"

  pass "fm_backend_name: an explicit FM_BACKEND or config/backend setting always wins over runtime auto-detection, including an ambient cmux marker"
}

test_backend_validate_refuses_unknown() {
  fm_backend_validate tmux 2>/dev/null || fail "fm_backend_validate should accept tmux"
  fm_backend_validate orca 2>/dev/null || fail "fm_backend_validate should accept orca"
  fm_backend_validate tern 2>/dev/null || fail "fm_backend_validate should accept tern"
  local out
  # bogus names a backend with no adapter at all; tmux, herdr, zellij, orca,
  # and cmux are all known adapters and spawn-supported.
  out=$(fm_backend_validate bogus 2>&1) && fail "fm_backend_validate should refuse bogus (no such adapter)"
  assert_contains "$out" "unknown backend 'bogus'" "fm_backend_validate did not name the rejected backend"
  out=$(fm_backend_validate codex-app 2>&1) && fail "fm_backend_validate should refuse codex-app"
  assert_contains "$out" "unknown backend 'codex-app'" "fm_backend_validate accepted codex-app"
  out=$(fm_backend_validate "tmux herdr" 2>&1) && fail "fm_backend_validate should refuse a multi-token backend name"
  assert_contains "$out" "unknown backend 'tmux herdr'" "fm_backend_validate accepted a multi-token backend name"
  pass "fm_backend_validate: implemented adapters accepted, unknown and blocked codex-app backends refused loudly"
}

# The capability table must give every built-in backend exactly the answer the
# per-name lists it replaced gave. Each expected set below is one of those
# lists, copied from the call site that used to hold it.
test_backend_capability_table_matches_prior_name_lists() {
  local backend cap yes_list want got rc keys tools
  local flag_caps="visible-capture push state-verified exit relaunch secondmate remote-secondmate supervisor"
  for backend in $FM_BACKEND_KNOWN; do
    for cap in $flag_caps; do
      case "$cap" in
        visible-capture) yes_list="tmux herdr zellij rex tern hc" ;;
        push) yes_list="herdr rex t3code" ;;
        state-verified) yes_list="tmux herdr rex t3code" ;;
        exit) yes_list="tmux herdr zellij orca cmux paseo rex tern hc" ;;
        relaunch) yes_list="tmux herdr rex" ;;
        secondmate) yes_list="tmux herdr zellij rex t3code" ;;
        remote-secondmate) yes_list="herdr rex" ;;
        supervisor) yes_list="tmux herdr rex t3code" ;;
      esac
      want=no
      fm_backend_list_contains "$yes_list" "$backend" && want=yes
      got=$(fm_backend_capability "$backend" "$cap") || fail "fm_backend_capability refused $backend $cap"
      [ "$got" = "$want" ] || fail "$backend $cap should answer '$want', got '$got'"
      rc=0
      fm_backend_capable "$backend" "$cap" || rc=$?
      if [ "$want" = yes ]; then expect_code 0 "$rc" "fm_backend_capable $backend $cap"; else expect_code 1 "$rc" "fm_backend_capable $backend $cap"; fi
    done
    case "$backend" in
      tmux|herdr|zellij|cmux|paseo|rex|tern|hc) keys='Escape Enter C-c C-u' ;;
      orca) keys='Enter C-c' ;;
      t3code) keys='Escape Enter C-c' ;;
      *) fail "no prior key list for known backend $backend" ;;
    esac
    case "$backend" in
      tmux) tools='tmux treehouse' ;;
      herdr) tools='herdr jq treehouse' ;;
      zellij) tools='zellij jq treehouse' ;;
      cmux) tools='cmux jq treehouse' ;;
      paseo) tools='paseo jq treehouse' ;;
      rex) tools='rex jq treehouse' ;;
      tern) tools='tern jq treehouse' ;;
      hc) tools='hc jq treehouse' ;;
      orca) tools='orca' ;;
      t3code) tools='node treehouse' ;;
      *) fail "no prior required-tools set for known backend $backend" ;;
    esac
    got=$(fm_backend_capability "$backend" keys) || fail "fm_backend_capability refused $backend keys"
    [ "$got" = "$keys" ] || fail "$backend keys should be '$keys', got '$got'"
    for cap in Escape Enter C-c C-u; do
      rc=0
      fm_backend_capable "$backend" keys "$cap" || rc=$?
      if fm_backend_list_contains "$keys" "$cap"; then expect_code 0 "$rc" "$backend keys $cap"; else expect_code 1 "$rc" "$backend keys $cap"; fi
    done
    got=$(fm_backend_capability "$backend" required-tools) || fail "fm_backend_capability refused $backend required-tools"
    [ "$got" = "$tools" ] || fail "$backend required-tools should be '$tools', got '$got'"
  done
  pass "fm_backend_capability: every built-in backend answers every capability exactly as the name lists it replaced did"
}

test_backend_capability_refuses_unknown_names() {
  local out err rc name
  for name in bogus codex-app '' 'tmux herdr'; do
    rc=0
    out=$(fm_backend_capability "$name" push 2>"$TMP_ROOT/capability.err") || rc=$?
    err=$(cat "$TMP_ROOT/capability.err")
    expect_code 1 "$rc" "fm_backend_capability '$name' push"
    [ -z "$out" ] || fail "a refused backend '$name' must print no answer, got '$out'"
    assert_contains "$err" "error: backend '$name' has no capability answers" "the refusal must name backend '$name'"
    rc=0
    fm_backend_capable "$name" push 2>/dev/null || rc=$?
    expect_code 2 "$rc" "fm_backend_capable '$name' push"
  done
  for name in bogus '' pane Push; do
    rc=0
    out=$(fm_backend_capability tmux "$name" 2>"$TMP_ROOT/capability.err") || rc=$?
    err=$(cat "$TMP_ROOT/capability.err")
    expect_code 1 "$rc" "fm_backend_capability tmux '$name'"
    [ -z "$out" ] || fail "a refused capability '$name' must print no answer, got '$out'"
    assert_contains "$err" "error: unknown backend capability '$name'" "the refusal must name capability '$name'"
    rc=0
    fm_backend_capable tmux "$name" 2>/dev/null || rc=$?
    expect_code 2 "$rc" "fm_backend_capable tmux '$name'"
  done
  # A list asked as a yes-or-no flag is refused too, never read as yes or no.
  rc=0
  err=$(fm_backend_capable tmux keys 2>&1) || rc=$?
  expect_code 2 "$rc" "fm_backend_capable tmux keys with no word"
  assert_contains "$err" "is a list" "a list asked as a flag must say why it was refused"
  # The answer check the table goes through: a missing or malformed answer
  # fails it, so it can never reach a caller.
  fm_backend_capability_answer_valid flag yes || fail "yes is a flag answer"
  fm_backend_capability_answer_valid flag no || fail "no is a flag answer"
  for name in '' maybe YES 'yes no'; do
    fm_backend_capability_answer_valid flag "$name" && fail "'$name' must not pass as a flag answer"
  done
  fm_backend_capability_answer_valid list 'tmux treehouse' || fail "a word list is a list answer"
  for name in '' ' tmux' 'tmux ' 'tmux  jq' 'tmux;jq' "tmux"$'\n'"jq"; do
    fm_backend_capability_answer_valid list "$name" && fail "'$name' must not pass as a list answer"
  done
  if command -v zsh >/dev/null 2>&1; then
    out=$(zsh -c "source '$ROOT/bin/fm-backend.sh' && fm_backend_capability orca keys && fm_backend_capable herdr push && ! fm_backend_capable tmux push" 2>&1) \
      || fail "fm_backend_capability must answer under zsh too: $out"
    [ "$out" = 'Enter C-c' ] || fail "zsh should read orca keys as 'Enter C-c', got '$out'"
  fi
  pass "fm_backend_capability: unknown backends, unknown capabilities, and malformed answers are refused with an error, never answered by default"
}

test_backend_source_shell_portable() {
  local out status stub probe
  # zsh does not word-split unquoted expansions; sourcing fm-backend.sh from
  # an interactive zsh session must still recognize known backend names.
  # The claim is name matching and the sibling precheck only: the adapters
  # find their own siblings through BASH_SOURCE, so zsh is not a full load.
  if command -v zsh >/dev/null 2>&1; then
    zsh -c "cd '$ROOT' && source bin/fm-backend.sh && fm_backend_source herdr" >/dev/null 2>&1 \
      || fail "zsh: fm_backend_source herdr should accept the known backend name and find its sibling libraries"
    out=$(zsh -c "cd '$ROOT' && source bin/fm-backend.sh && fm_backend_source bogus" 2>&1) \
      && fail "zsh: fm_backend_source bogus should fail"
    assert_contains "$out" "unknown backend 'bogus'" \
      "zsh: fm_backend_source did not reject bogus with the expected error"
    pass "zsh: fm_backend_source recognizes known backends and rejects unknown ones"

    # zsh ties the lowercase `path` array to PATH; a backend loaded while
    # fm_backend_source clobbers PATH cannot resolve external commands.
    stub="$TMP_ROOT/zsh-source-path"
    probe="$stub/probe"
    mkdir -p "$stub/backends"
    printf 'command -v dirname > "%s"\n' "$probe" > "$stub/backends/orca.sh"
    : > "$stub/fm-composer-lib.sh"
    zsh -c "cd '$ROOT' && source bin/fm-backend.sh && FM_BACKEND_LIB_DIR='$stub' && fm_backend_source orca" >/dev/null 2>&1 \
      || fail "zsh: fm_backend_source orca should load a stub adapter"
    [ -s "$probe" ] \
      || fail "zsh: fm_backend_source clobbered PATH while loading a backend adapter"
    pass "zsh: fm_backend_source keeps PATH intact while loading a backend adapter"
  else
    pass "zsh: shell-portable backend matching skipped (zsh not found)"
  fi

  bash -c "cd '$ROOT' && source bin/fm-backend.sh && fm_backend_source herdr && declare -F fm_backend_herdr_capture >/dev/null" 2>/dev/null \
    || fail "bash: fm_backend_source herdr should load the adapter when sourced"
  out=$(bash -c "cd '$ROOT' && source bin/fm-backend.sh && fm_backend_source bogus" 2>&1) \
    && fail "bash: fm_backend_source bogus should fail"
  assert_contains "$out" "unknown backend 'bogus'" \
    "bash: fm_backend_source did not reject bogus with the expected error"
  pass "bash: fm_backend_source recognizes known backends and rejects unknown ones"
}

# One adapter-precheck condition. Each case is its own TAP test so the
# stock-bash completeness check counts both without a hard-coded 2 in CI.
_backend_source_adapter_condition() {  # missing|unreadable
  local dir adapter exit_status continuation out rc condition test_bash
  condition=$1
  dir="$TMP_ROOT/adapter-precheck"
  adapter="$dir/backends/tmux.sh"
  test_bash=${FM_TEST_BASH:-${BASH:-bash}}
  mkdir -p "$dir/backends"

  if [ "$condition" = unreadable ]; then
    printf ':\n' > "$adapter"
    chmod 000 "$adapter"
    if [ -r "$adapter" ]; then
      pass "fm_backend_source: unreadable adapter case skipped (this user can read mode-000 files)"
      return 0
    fi
  fi
  exit_status="$dir/$condition.exit"
  continuation="$dir/$condition.continued"
  # shellcheck disable=SC2016 # The child Bash expands $1..$4 and $? at runtime.
  out=$("$test_bash" -c '
    . "$1"
    FM_BACKEND_LIB_DIR=$2
    trap '\''printf "%s\n" "$?" > "$3"'\'' EXIT
    set -e
    fm_backend_source tmux
    : > "$4"
  ' _ "$ROOT/bin/fm-backend.sh" "$dir" "$exit_status" "$continuation" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "fm_backend_source returned success for a $condition adapter: $out"
  [ -f "$exit_status" ] || fail "fm_backend_source did not record the $condition adapter exit status"
  [ "$(cat "$exit_status")" -ne 0 ] || fail "fm_backend_source lost the $condition adapter failure at EXIT"
  [ ! -e "$continuation" ] || fail "fm_backend_source continued the lifecycle after a $condition adapter"
  pass "fm_backend_source: $condition adapter fails before lifecycle continuation"
}

test_backend_source_requires_missing_adapter_file() {
  _backend_source_adapter_condition missing
}

test_backend_source_requires_unreadable_adapter_file() {
  _backend_source_adapter_condition unreadable
}

_backend_source_hermes_helper_condition() {  # missing|unreadable
  local condition=$1 dir backend helper marker continued rc test_bash
  dir="$TMP_ROOT/hermes-helper-$condition"
  test_bash=${FM_TEST_BASH:-${BASH:-bash}}
  mkdir -p "$dir"
  cp -R "$ROOT/bin" "$dir/bin"
  helper="$dir/bin/fm-hermes-process-lib.sh"
  if [ "$condition" = missing ]; then
    rm "$helper"
  else
    chmod 000 "$helper"
    if [ -r "$helper" ]; then
      pass "fm_backend_source: unreadable Hermes helper skipped (mode-000 files remain readable)"
      return 0
    fi
  fi
  for backend in tmux herdr rex tern hc; do
    marker="$dir/$backend.loaded"
    continued="$dir/$backend.continued"
    printf ': > "%s"\n' "$marker" > "$dir/bin/backends/$backend.sh"
    # The sentinel adapter would load successfully without the sibling check.
    # shellcheck disable=SC2016 # Positional parameters belong to the child.
    "$test_bash" -c '
      . "$1"
      FM_BACKEND_LIB_DIR=$2
      set -e
      fm_backend_source "$3"
      : > "$4"
    ' _ "$ROOT/bin/fm-backend.sh" "$dir/bin" "$backend" "$continued" >/dev/null 2>&1
    rc=$?
    [ "$rc" -ne 0 ] && [ ! -e "$marker" ] && [ ! -e "$continued" ] \
      || fail "$backend loaded or continued with a $condition Hermes helper"
  done
  rm -f "$helper"
  cp "$ROOT/bin/fm-hermes-process-lib.sh" "$helper"
  for backend in tmux herdr rex tern hc; do
    # shellcheck disable=SC2016 # Positional parameters belong to the child.
    "$test_bash" -c '. "$1"; FM_BACKEND_LIB_DIR=$2; fm_backend_source "$3"' \
      _ "$ROOT/bin/fm-backend.sh" "$dir/bin" "$backend" \
      || fail "$backend did not load with its Hermes helper restored"
    [ -e "$dir/$backend.loaded" ] || fail "$backend did not reach its sentinel adapter"
  done
  pass "fm_backend_source: $condition Hermes helper refuses every dependent backend before sourcing"
}

test_backend_source_requires_missing_hermes_helper() {
  _backend_source_hermes_helper_condition missing
}

test_backend_source_requires_unreadable_hermes_helper() {
  _backend_source_hermes_helper_condition unreadable
}

test_backend_validate_spawn_accepts_orca() {
  local out
  fm_backend_validate_spawn tmux 2>/dev/null || fail "fm_backend_validate_spawn should accept tmux"
  fm_backend_validate_spawn herdr 2>/dev/null || fail "fm_backend_validate_spawn should accept herdr"
  fm_backend_validate_spawn zellij 2>/dev/null || fail "fm_backend_validate_spawn should accept zellij"
  fm_backend_validate_spawn orca 2>/dev/null || fail "fm_backend_validate_spawn should accept orca"
  fm_backend_validate_spawn cmux 2>/dev/null || fail "fm_backend_validate_spawn should accept cmux"
  fm_backend_validate_spawn t3code 2>/dev/null || fail "fm_backend_validate_spawn should accept t3code"
  [ "$(fm_backend_required_tools t3code)" = 'node treehouse' ] || fail "t3code should require node and treehouse"
  fm_backend_validate_spawn tern 2>/dev/null || fail "fm_backend_validate_spawn should accept tern"
  out=$(fm_backend_validate_spawn bogus 2>&1) && fail "fm_backend_validate_spawn should still refuse unknown backends"
  assert_contains "$out" "unknown backend 'bogus'" "fm_backend_validate_spawn did not preserve unknown-backend validation"
  out=$(fm_backend_validate_spawn codex-app 2>&1) && fail "fm_backend_validate_spawn should refuse codex-app"
  assert_contains "$out" "unknown backend 'codex-app'" "fm_backend_validate_spawn accepted codex-app"
  out=$(fm_backend_validate_spawn "tmux herdr" 2>&1) && fail "fm_backend_validate_spawn should refuse a multi-token backend name"
  assert_contains "$out" "unknown backend 'tmux herdr'" "fm_backend_validate_spawn accepted a multi-token backend name"
  pass "fm_backend_validate_spawn: all implemented lifecycle backends are spawn-supported"
}

test_meta_get_and_backend_of_meta() {
  local meta=$TMP_ROOT/meta-get.meta edge=$TMP_ROOT/meta-get-edge.meta
  fm_write_meta "$meta" "window=firstmate:fm-x1" "harness=claude"
  [ "$(fm_meta_get "$meta" window)" = "firstmate:fm-x1" ] || fail "fm_meta_get did not read window="
  [ "$(fm_meta_get "$meta" missing)" = "" ] || fail "fm_meta_get should print nothing for an absent key"
  [ "$(fm_backend_of_meta "$meta")" = tmux ] || fail "fm_backend_of_meta should default absent backend= to tmux"

  printf 'backend=tmux\n' >> "$meta"
  [ "$(fm_backend_of_meta "$meta")" = tmux ] || fail "fm_backend_of_meta should read an explicit backend=tmux"

  printf 'token=first\ntoken=last=value' > "$edge"
  [ "$(fm_meta_get "$edge" token)" = "last=value" ] \
    || fail "fm_meta_get did not preserve last-value or no-final-newline semantics"

  pass "fm_meta_get / fm_backend_of_meta: read last key=value and default backend to tmux"
}

test_resolve_selector_three_forms() {
  local state=$TMP_ROOT/resolve-state fakebin out
  mkdir -p "$state"
  fm_write_meta "$state/task1.meta" "window=firstmate:fm-task1"
  fm_write_meta "$state/dotfiles-d6.meta" "window=default:wA:p2" "backend=herdr"
  fm_write_meta "$state/fm-turnend-all-harnesses-v9.meta" "window=default:wB:p3" "backend=herdr"

  [ "$(fm_backend_resolve_selector 'sess:win' "$state")" = "sess:win" ] \
    || fail "explicit session:window should be used as-is"

  [ "$(fm_backend_resolve_selector 'dotfiles-d6' "$state")" = "default:wA:p2" ] \
    || fail "bare non-fm task id should resolve through exact metadata"
  [ "$(fm_backend_of_selector 'dotfiles-d6' 'default:wA:p2' "$state")" = herdr ] \
    || fail "bare non-fm task id should use its recorded backend"
  [ "$(fm_backend_expected_label_of_selector 'dotfiles-d6' "$state")" = "fm-dotfiles-d6" ] \
    || fail "bare non-fm task id should report the spawned fm-<id> label"

  [ "$(fm_backend_resolve_selector 'fm-turnend-all-harnesses-v9' "$state")" = "default:wB:p3" ] \
    || fail "exact fm-* task id should resolve through its exact metadata"
  [ "$(fm_backend_of_selector 'fm-turnend-all-harnesses-v9' 'default:wB:p3' "$state")" = herdr ] \
    || fail "exact fm-* task id should use exact metadata without stripping fm-"
  [ "$(fm_backend_expected_label_of_selector 'fm-turnend-all-harnesses-v9' "$state")" = "fm-fm-turnend-all-harnesses-v9" ] \
    || fail "exact fm-* task id should report the spawned fm-<id> label"

  [ "$(fm_backend_resolve_selector 'fm-task1' "$state")" = "firstmate:fm-task1" ] \
    || fail "legacy fm-<id> label should resolve through <id>.meta's window="
  [ "$(fm_backend_expected_label_of_selector 'fm-task1' "$state")" = "fm-task1" ] \
    || fail "legacy fm-<id> label should preserve its backend label"

  out=$(fm_backend_resolve_selector 'fm-missing' "$state" 2>&1) && fail "fm-<id> with no meta should fail"
  assert_contains "$out" "no metadata for fm-missing" "missing-meta error text changed"

  fakebin="$TMP_ROOT/resolve-fakebin"; mkdir -p "$fakebin"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) printf 'firstmate:adhoc\nother:otherwin\n' ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  out=$(PATH="$fakebin:$PATH" fm_backend_resolve_selector 'fm-adhoc' "$state" 2>&1) || true
  # fm-adhoc carries no meta file, so it is NOT the bare-name fallback path - it
  # is the fm-* meta-miss error path after exact-id and legacy-label metadata
  # lookup both miss.
  # Only a NON fm-* bare name falls through to the live-window search.
  assert_contains "$out" "no metadata for fm-adhoc" "an fm-* selector must always require meta, not silently fall back to a live search"

  out=$(PATH="$fakebin:$PATH" fm_backend_resolve_selector 'adhoc' "$state")
  [ "$out" = "firstmate:adhoc" ] || fail "an ad hoc bare name should resolve via the tmux live-window fallback, got '$out'"

  pass "fm_backend_resolve_selector: session:window literal, exact task id first, legacy fm-<id> label fallback, ad hoc bare name via tmux list-windows"
}

test_backend_of_selector_matches_explicit_target_meta() {
  local state=$TMP_ROOT/backend-selector-state
  mkdir -p "$state"
  fm_write_meta "$state/herdr-task.meta" "window=default:w1:p2" "backend=herdr"
  fm_write_meta "$state/dotfiles-d6.meta" "window=default:wA:p2" "backend=herdr"
  fm_write_meta "$state/fm-turnend-all-harnesses-v9.meta" "window=default:wB:p3" "backend=herdr"
  fm_write_meta "$state/tmux-task.meta" "window=firstmate:fm-tmux-task"
  fm_write_meta "$state/custom-window-task.meta" "window=custom-window"
  fm_write_meta "$state/orca-task.meta" "window=fm-orca-task" "terminal=term-orca-task" "backend=orca"
  fm_write_meta "$state/t3-task.meta" "window=fm-t3-task" "t3_thread_id=6f1c2b3a-0000-4000-8000-00000000c0de" "backend=t3code"

  [ "$(fm_backend_of_selector 'dotfiles-d6' 'default:wA:p2' "$state")" = herdr ] \
    || fail "bare non-fm task id selector should use its recorded backend"
  [ "$(fm_backend_of_selector 'fm-turnend-all-harnesses-v9' 'default:wB:p3' "$state")" = herdr ] \
    || fail "exact fm-* task id selector should use exact metadata before legacy stripping"
  [ "$(fm_backend_of_selector 'fm-herdr-task' 'default:w1:p2' "$state")" = herdr ] \
    || fail "legacy fm-<id> selector should use its recorded backend"
  [ "$(fm_backend_resolve_selector 'fm-orca-task' "$state")" = term-orca-task ] \
    || fail "Orca fm-<id> selector should resolve to terminal=, not window="
  [ "$(fm_backend_resolve_selector 'term-orca-task' "$state")" = term-orca-task ] \
    || fail "raw Orca terminal selector should resolve through metadata"
  [ "$(fm_backend_resolve_selector 'custom-window' "$state")" = custom-window ] \
    || fail "raw window selector matching metadata should not require tmux fallback"
  [ "$(fm_backend_of_selector 'term-orca-task' 'term-orca-task' "$state")" = orca ] \
    || fail "matching an explicit Orca terminal handle should inherit metadata backend"
  [ "$(fm_backend_resolve_selector 'fm-t3-task' "$state")" = 6f1c2b3a-0000-4000-8000-00000000c0de ] \
    || fail "t3code fm-<id> selector should resolve to t3_thread_id=, not window="
  [ "$(fm_backend_of_selector '6f1c2b3a-0000-4000-8000-00000000c0de' '6f1c2b3a-0000-4000-8000-00000000c0de' "$state")" = t3code ] \
    || fail "matching an explicit T3 thread id should inherit metadata backend"
  [ "$(fm_backend_of_selector 'default:w1:p2' 'default:w1:p2' "$state")" = herdr ] \
    || fail "explicit backend target matching metadata should use that task's backend"
  [ "$(fm_backend_of_selector 'firstmate:fm-tmux-task' 'firstmate:fm-tmux-task' "$state")" = tmux ] \
    || fail "explicit tmux-shaped target with absent backend= should default to tmux"
  [ "$(fm_backend_of_selector 'manual:outside' 'manual:outside' "$state")" = tmux ] \
    || fail "explicit target with no matching metadata should keep the tmux compatibility default"

  pass "fm_backend_of_selector: exact task ids, legacy fm-<id> labels, and matching explicit targets inherit metadata backend"
}

# --- old vs new: fm-send.sh --------------------------------------------------

make_send_fakebin() {  # <dir> -> echoes fakebin dir; logs every tmux call to $FM_TMUX_LOG
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
{ printf 'tmux'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "${FM_TMUX_LOG:?}"
case "${1:-}" in
  send-keys) exit 0 ;;
  display-message)
    for a in "$@"; do case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac; done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    start= end=
    while [ $# -gt 0 ]; do
      case "$1" in
        -S) start=$2; shift 2 ;;
        -E) end=$2; shift 2 ;;
        *) shift ;;
      esac
    done
    if [ "$start" = 1 ] && [ "$end" = 1 ]; then
      printf '│    │\n'
    else
      printf '╭────╮\n│    │\n╰────╯\n'
    fi
    exit 0 ;;
  list-windows) printf 'win\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  printf '%s\n' "$fb"
}

run_send_case() {  # <bin-root> <fakebin> <log> <home> -- <send args...>
  local bin=$1 fb=$2 log=$3 home=$4; shift 4
  [ "${1:-}" = -- ] && shift
  : > "$log"
  env PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$bin" FM_HOME="$home" FM_TMUX_LOG="$log" \
    FM_SEND_SETTLE=0 FM_SEND_SLEEP=0 \
    "$bin/bin/fm-send.sh" "$@" >/dev/null 2>&1
}

strip_send_preflight() {  # <log>
  local preflight
  preflight=$'tmux\x1flist-windows\x1f-t\x1f=sess\x1f-F\x1f#{window_name}'
  awk -v preflight="$preflight" '$0 != preflight { print }' "$1"
}

# The byte-identical old-vs-new tmux log comparison this test used to run
# covered the P1 backend extraction, which promised an unchanged command
# sequence. The composer consolidation (fm-composer-thin-adapter-refactor-r1)
# deliberately changed that sequence - the submit core reads a busy baseline
# before typing (its idle-to-busy turn-started confirmation) and the composer
# verdict comes from one full styled capture instead of a second band capture -
# so the current contract is asserted directly instead.
test_send_tmux_contract() {
  local fb log home rc
  fb=$(make_send_fakebin "$TMP_ROOT/send-fake")
  home="$TMP_ROOT/send-home"; mkdir -p "$home/state"
  log="$TMP_ROOT/send-new.log"

  # Case 1: --key path - target verified, named key sent, no typing.
  run_send_case "$ROOT" "$fb" "$log" "$home" -- "sess:win" --key Escape
  rc=$?
  expect_code 0 "$rc" "fm-send --key should succeed against a live fake pane"
  assert_contains "$(cat "$log")" $'\x1f''list-windows'$'\x1f''-t'$'\x1f''=sess'$'\x1f''-F'$'\x1f''#{window_name}' \
    "fm-send --key did not verify the explicit tmux target before sending"
  assert_contains "$(cat "$log")" $'\x1f''Escape' "fm-send --key did not send the named key"
  assert_not_contains "$(cat "$log")" $'\x1f''-l'$'\x1f' "fm-send --key must not type literal text"

  # Case 2: plain text - typed literally exactly once, submitted with Enter,
  # confirmed against the bordered-empty fake composer.
  run_send_case "$ROOT" "$fb" "$log" "$home" -- "sess:win" hello captain
  rc=$?
  expect_code 0 "$rc" "fm-send plain text should confirm against the empty fake composer"
  assert_contains "$(cat "$log")" $'\x1f''send-keys'$'\x1f''-t'$'\x1f''sess:win'$'\x1f''-l'$'\x1f''hello captain' \
    "fm-send did not send the literal text with send-keys -l"
  [ "$(grep -c $'\x1f''-l'$'\x1f' "$log")" -eq 1 ] \
    || fail "fm-send must type the text exactly once (Enter-only retries, never a retype)"
  assert_contains "$(cat "$log")" $'\x1f''Enter' "fm-send did not submit with Enter"

  # Case 3: a slash command still opens the popup-settle path (verified in
  # tests/fm-send-popup-settle.test.sh) and ends in the same command shape:
  # one literal type, then Enter.
  run_send_case "$ROOT" "$fb" "$log" "$home" -- "sess:win" /some-skill
  rc=$?
  expect_code 0 "$rc" "fm-send /skill should confirm against the empty fake composer"
  assert_contains "$(cat "$log")" $'\x1f''send-keys'$'\x1f''-t'$'\x1f''sess:win'$'\x1f''-l'$'\x1f''/some-skill' \
    "fm-send /skill did not type the literal slash command"
  [ "$(grep -c $'\x1f''-l'$'\x1f' "$log")" -eq 1 ] \
    || fail "fm-send /skill must type the text exactly once"

  pass "fm-send.sh: explicit tmux targets are verified; text types once and submits with Enter"
}

# --- old vs new: fm-peek.sh --------------------------------------------------

make_peek_fakebin() {  # <dir> <capture-output> -> echoes fakebin dir
  local dir=$1 payload=$2 fb="$1/fakebin"
  mkdir -p "$fb"
  printf '%s' "$payload" > "$dir/capture.out"
  cat > "$fb/tmux" <<SH
#!/usr/bin/env bash
set -u
{ printf 'tmux'; for a in "\$@"; do printf '\\x1f%s' "\$a"; done; printf '\\n'; } >> "\${FM_TMUX_LOG:?}"
case "\${1:-}" in
  capture-pane) cat "$dir/capture.out" ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  printf '%s\n' "$fb"
}

test_peek_conformance_old_vs_new() {
  local old_bin fb log_old log_new home out_old out_new payload neutral_root
  payload=$'line one\nline two\ncaptain on deck'
  old_bin=$(build_old_bin peek-old)
  fb=$(make_peek_fakebin "$TMP_ROOT/peek-fake" "$payload")
  home="$TMP_ROOT/peek-home"; mkdir -p "$home/state"
  log_old="$TMP_ROOT/peek-old.log"; log_new="$TMP_ROOT/peek-new.log"
  # A fresh non-git dir keeps fm-guard.sh's worktree-tangle check inert (it warns
  # to stderr, discarded below) - neither run needs FM_ROOT for anything beyond
  # that guard, since STATE/HOME are already overridden directly.
  neutral_root="$TMP_ROOT/peek-neutral-root"; mkdir -p "$neutral_root"

  : > "$log_old"
  out_old=$(PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$neutral_root" FM_HOME="$home" FM_TMUX_LOG="$log_old" \
    "$old_bin/bin/fm-peek.sh" "sess:win" 25 2>/dev/null)
  : > "$log_new"
  out_new=$(PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$neutral_root" FM_HOME="$home" FM_TMUX_LOG="$log_new" \
    "$ROOT/bin/fm-peek.sh" "sess:win" 25 2>/dev/null)

  [ "$out_old" = "$out_new" ] || fail "fm-peek output differs old vs new"$'\n'"--- old ---"$'\n'"$out_old"$'\n'"--- new ---"$'\n'"$out_new"
  [ "$out_new" = "$payload" ] || fail "fm-peek did not pass through the fake capture-pane output exactly"
  diff -u "$log_old" "$log_new" > "$TMP_ROOT/peek-diff.txt" 2>&1 \
    || fail "fm-peek: tmux command log differs old vs new"$'\n'"$(cat "$TMP_ROOT/peek-diff.txt")"
  assert_contains "$(cat "$log_new")" $'\x1f''capture-pane'$'\x1f''-p'$'\x1f''-t'$'\x1f''sess:win'$'\x1f''-S'$'\x1f''-25' \
    "fm-peek did not call capture-pane -p -t <target> -S -<lines> exactly"

  pass "fm-peek.sh: capture-pane invocation and output are byte-identical old vs new"
}

# --- old vs new: fm-spawn.sh --------------------------------------------------

make_spawn_fakebin() {  # <dir> <fake-worktree-path> -> echoes fakebin dir
  local dir=$1 wt=$2 fb="$1/fakebin" window_file="$1/window-name"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<SH
#!/usr/bin/env bash
set -u
{ printf 'tmux'; for a in "\$@"; do printf '\\x1f%s' "\$a"; done; printf '\\n'; } >> "\${FM_TMUX_LOG:?}"
case "\${1:-}" in
  display-message)
    for a in "\$@"; do case "\$a" in *pane_current_path*) printf '%s\\n' "$wt"; exit 0 ;; esac; done
    printf 'firstmate\\n'; exit 0 ;;
  new-window)
    _name=
    _previous=
    for _arg in "\$@"; do
      [ "\$_previous" = -n ] && _name=\$_arg
      _previous=\$_arg
    done
    printf '%s\\n' "\$_name" > "$window_file"
    printf '@1\\n'
    exit 0 ;;
  list-windows)
    [ -s "$window_file" ] || exit 0
    case "\$*" in
      *'#{window_id}'*) printf '@1\\n' ;;
      *) cat "$window_file" ;;
    esac
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  fm_fake_exit0 "$fb" treehouse
  printf '%s\n' "$fb"
}

run_spawn_case() {  # <bin-root> <fakebin> <log> <state> <data> <config> <proj> -- <spawn args...>
  local bin=$1 fb=$2 log=$3 state=$4 data=$5 config=$6 proj=$7 home; shift 7
  [ "${1:-}" = -- ] && shift
  home="$TMP_ROOT/spawn-home"
  mkdir -p "$home/state"
  : > "$log"
  env PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$bin" FM_HOME="$home" HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    FM_PROJECTS_OVERRIDE="$TMP_ROOT/unused-projects" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_TMUX_LOG="$log" \
    "$bin/bin/fm-spawn.sh" "$@"
}

# NOTE: the old-vs-new spawn command-log conformance test that used to live here
# was retired. It asserted the P1 backend refactor was a byte-for-byte pure
# extraction of the spawn window-creation/targeting sequence, but that sequence
# is now DELIBERATELY changed: fm-spawn drives the tmux backend to capture a
# stable window id, pin the window name (automatic-rename/allow-rename off), and
# target that id for the rename-critical spawn steps (robustness under a
# captain's non-default tmux config). A byte-identical old-vs-new diff can no
# longer hold there by design. That intended sequence is now authoritatively and
# comprehensively verified - via a recording fake-tmux - by
# tests/fm-tangle-guard.test.sh ("fm-spawn: appends windows by session-colon,
# pins the name, and targets the window id"), and the real tmux create/kill path
# by tests/fm-backend-tmux-smoke.test.sh. The send/peek/teardown conformance
# tests below remain pure extractions and stay. (make_spawn_fakebin and
# run_spawn_case are retained: test_spawn_default_backend_writes_no_meta_field
# uses make_spawn_fakebin, and #294's run_spawn_symlink_case uses run_spawn_case.)

# --- symlinked project prefix must not false-refuse the isolation guard -----
#
# docs/herdr-backend.md "Known gaps": a real backend's pane_current_path read
# (tmux, herdr) reports the OS-level PHYSICALLY-resolved cwd. When the project
# itself lives under a symlinked prefix (e.g. macOS's /tmp -> /private/tmp),
# fm-spawn.sh's PROJ_ABS - a logical `cd && pwd` - differs string-for-string
# from that physical read even before treehouse moves the pane at all, so the
# worktree-discovery poll used to mistake an UNMOVED pane for one that had
# already left the project, handing validate_spawn_worktree the project's own
# directory as "the worktree" and tripping its false isolation refusal.
# make_spawn_symlink_fakebin's tmux stub returns an unmoved project path on the
# first pane_current_path poll, then the real worktree path from the second poll
# onward, so this test fails loudly if the PROJ_ABS/PROJ_ABS_REAL
# canonicalization in bin/fm-spawn.sh ever regresses.
make_spawn_symlink_fakebin() {  # <dir> <initial-project-path> <worktree-path> <window-name> -> echoes fakebin dir
  local dir=$1 initial_path=$2 wt=$3 window_name=$4 fb="$1/fakebin" counter="$1/poll-count"
  mkdir -p "$fb"
  : > "$counter"
  cat > "$fb/tmux" <<SH
#!/usr/bin/env bash
set -u
{ printf 'tmux'; for a in "\$@"; do printf '\\x1f%s' "\$a"; done; printf '\\n'; } >> "\${FM_TMUX_LOG:?}"
case "\${1:-}" in
  display-message)
    for a in "\$@"; do case "\$a" in *pane_current_path*)
      printf x >> "$counter"
      if [ "\$(wc -c < "$counter")" -le 1 ]; then
        printf '%s\\n' "$initial_path"
      else
        printf '%s\\n' "$wt"
      fi
      exit 0
    ;; esac; done
    printf 'firstmate\\n'; exit 0 ;;
  new-window)
    : > "$counter.window-created"
    printf '@1\\n'
    exit 0 ;;
  list-windows)
    [ -e "$counter.window-created" ] || exit 0
    case "\$*" in
      *'#{window_id}'*) printf '@1\\n' ;;
      *) printf '%s\\n' "$window_name" ;;
    esac
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  fm_fake_exit0 "$fb" treehouse
  printf '%s\n' "$fb"
}

run_spawn_symlink_case() {  # <label> <physical|logical>
  local label=$1 first_reply=$2 real_root link_root proj wt id fb data state config log out rc proj_phys initial_path
  real_root="$TMP_ROOT/symlink-real-$label"; link_root="$TMP_ROOT/symlink-link-$label"
  mkdir -p "$real_root"
  ln -s "$real_root" "$link_root"
  proj="$link_root/proj"
  wt="$TMP_ROOT/symlink-wt-$label"
  id="spawnsymlink$label"
  fm_git_worktree "$real_root/proj" "$wt" "fm/$id"
  # TMP_ROOT itself can already sit behind an OS-level symlink (e.g. macOS's
  # /var -> /private/var), so resolve the fakebin's "physical" reply with
  # pwd -P rather than string concatenation - it must match exactly what
  # fm-spawn.sh's own PROJ_ABS_REAL computes, including any symlink layers
  # ABOVE this test's own synthetic real_root/link_root pair.
  proj_phys=$(cd "$real_root/proj" && pwd -P)
  case "$first_reply" in
    physical) initial_path=$proj_phys ;;
    logical) initial_path=$proj ;;
    *) fail "unknown symlink first-reply mode: $first_reply" ;;
  esac
  fb=$(make_spawn_symlink_fakebin "$TMP_ROOT/symlink-fake-$label" "$initial_path" "$wt" "fm-$id")
  data="$TMP_ROOT/symlink-data-$label"
  mkdir -p "$data/$id"
  write_spawn_brief "$data/$id/brief.md" "$id"
  state="$TMP_ROOT/symlink-state-$label"; config="$TMP_ROOT/symlink-config-$label"
  mkdir -p "$state" "$config"
  log="$TMP_ROOT/symlink-spawn-$label.log"

  out=$(run_spawn_case "$ROOT" "$fb" "$log" "$state" "$data" "$config" "$proj" -- "$id" "$proj" claude --mode no-mistakes --yolo off 2>&1)
  rc=$?
  expect_code 0 "$rc" "fm-spawn.sh should succeed for a project reached through a symlinked prefix when the backend reports $first_reply cwd"$'\n'"$out"
  assert_contains "$out" "worktree=$wt" \
    "fm-spawn.sh did not resolve a symlinked-prefix project to its real worktree when the backend reports $first_reply cwd"

  rm -rf "/tmp/fm-$id"
}

test_spawn_symlinked_project_prefix_avoids_false_refusal() {
  run_spawn_symlink_case physical physical
  run_spawn_symlink_case logical logical
  pass "fm-spawn.sh: a project reached through a symlinked prefix (e.g. macOS /tmp -> /private/tmp) does not trip the isolation guard's false refusal"
}

# --- old vs new: fm-teardown.sh ----------------------------------------------

make_teardown_fakebin() {  # <dir> -> echoes fakebin dir; logs tmux+treehouse calls
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
{ printf 'tmux'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "${FM_TMUX_LOG:?}"
exit 0
SH
  cat > "$fb/treehouse" <<'SH'
#!/usr/bin/env bash
set -u
{ printf 'treehouse'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "${FM_TMUX_LOG:?}"
exit 0
SH
  cat > "$fb/tasks-axi" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  --version) printf '0.2.6\n'; exit 0 ;;
  hold) [ "${2:-}" = --help ] && { printf '%s\n' 'usage: tasks-axi hold <id> --reason <text> --kind captain'; exit 0; } ;;
  update) [ "${2:-}" = --help ] && { printf '%s\n' 'usage: tasks-axi update <id> --body-file <path> --archive-body'; exit 0; } ;;
  mv) [ "${2:-}" = --help ] && { printf '%s\n' 'usage: tasks-axi mv <id> [<id>...] --to <path-or-dir>'; exit 0; } ;;
esac
exit 0
SH
  chmod +x "$fb/tmux" "$fb/treehouse" "$fb/tasks-axi"
  printf '%s\n' "$fb"
}

# run_teardown_case <script> <fm-root-override> <fakebin> <log> <state> <data> <config> <id>
# FM_ROOT_OVERRIDE is passed separately from <script> so both the old and new
# runs can point it at the SAME neutral (non-git) shim root - that root's
# bin/fm-guard.sh is a symlink to the real, unchanged script, so the
# worktree-tangle check runs identically (and silently) for both, regardless
# of which fm-teardown.sh (old or new) is actually being invoked.
run_teardown_case() {
  local script=$1 fmroot=$2 fb=$3 log=$4 state=$5 data=$6 config=$7 id=$8
  : > "$log"
  env PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$fmroot" \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    FM_TMUX_LOG="$log" \
    "$script" "$id"
}

test_teardown_conformance_old_vs_new() {
  local old_bin fb proj wt id old_tmux_ref saved_base_ref
  local state_old state_new config_old config_new data log_old log_new out_old out_new rc_old rc_new
  # Force the post-squash topology inside this case: merge-base with main may
  # equal HEAD on default-branch CI, and that must not make the legacy kill
  # fixture self-referential. build_old_bin still uses BASE_REF for entrypoints;
  # only the tmux kill adapter is pinned to the content-historical permissive ref.
  saved_base_ref=$BASE_REF
  BASE_REF=$(git -C "$ROOT" rev-parse HEAD)
  old_tmux_ref=$(resolve_permissive_tmux_kill_ref) \
    || { BASE_REF=$saved_base_ref; fail "unable to locate a historical bin/backends/tmux.sh with permissive kill-window selectors"; }
  old_bin=$(build_old_bin teardown-old)
  git -C "$ROOT" show "$old_tmux_ref:bin/backends/tmux.sh" > "$old_bin/bin/backends/tmux.sh" \
    || { BASE_REF=$saved_base_ref; fail "could not materialize historical tmux adapter from $old_tmux_ref"; }
  BASE_REF=$saved_base_ref
  proj="$TMP_ROOT/teardown-project"; wt="$TMP_ROOT/teardown-wt"
  id="teardownconform1"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  fb=$(make_teardown_fakebin "$TMP_ROOT/teardown-fake")

  data="$TMP_ROOT/teardown-data"
  mkdir -p "$data/$id"
  printf 'scout findings\n' > "$data/$id/report.md"

  state_old="$TMP_ROOT/teardown-state-old"; state_new="$TMP_ROOT/teardown-state-new"
  config_old="$TMP_ROOT/teardown-config-old"; config_new="$TMP_ROOT/teardown-config-new"
  mkdir -p "$state_old" "$state_new" "$config_old" "$config_new"

  fm_write_meta "$state_old/$id.meta" \
    "window=firstmate:fm-$id" "worktree=$wt" "project=$proj" "harness=claude" "kind=scout" "mode=no-mistakes" "yolo=off" \
    "decisions_reviewed=1" "decision_keys="
  fm_write_meta "$state_new/$id.meta" \
    "window=firstmate:fm-$id" "worktree=$wt" "project=$proj" "harness=claude" "kind=scout" "mode=no-mistakes" "yolo=off" \
    "decisions_reviewed=1" "decision_keys="
  touch "$state_old/.last-watcher-beat" "$state_new/.last-watcher-beat"

  log_old="$TMP_ROOT/teardown-old.log"; log_new="$TMP_ROOT/teardown-new.log"
  out_old=$(run_teardown_case "$old_bin/bin/fm-teardown.sh" "$old_bin" "$fb" "$log_old" "$state_old" "$data" "$config_old" "$id" 2>&1)
  rc_old=$?
  out_new=$(run_teardown_case "$ROOT/bin/fm-teardown.sh" "$old_bin" "$fb" "$log_new" "$state_new" "$data" "$config_new" "$id" 2>&1)
  rc_new=$?

  expect_code 0 "$rc_old" "old fm-teardown.sh (scout, report present) should succeed"$'\n'"$out_old"
  expect_code 0 "$rc_new" "new fm-teardown.sh (scout, report present) should succeed"$'\n'"$out_new"
  assert_contains "$(cat "$log_new")" "treehouse"$'\x1f''return'$'\x1f''--force'$'\x1f'"$wt" \
    "teardown did not call treehouse return --force <worktree>"
  # The legacy fixture's adapter comes from BASE_REF, so its selector form is
  # whatever the merge-base carried: permissive while the exact-selector change
  # was still on a branch, exact for every branch cut after it landed on main.
  # Pinning the old form here would make this case pass once and then fail
  # forever, so the '=' exactness markers are normalized away and the legacy run
  # is only required to have reached tmux window cleanup for this task. The
  # exact-selector contract belongs to the current script, asserted below.
  assert_contains "$(tr -d '=' < "$log_old")" "tmux"$'\x1f''kill-window'$'\x1f''-t'$'\x1f'"firstmate:fm-$id" \
    "legacy teardown fixture did not exercise tmux window cleanup for the task"
  assert_contains "$(cat "$log_new")" "tmux"$'\x1f''kill-window'$'\x1f''-t'$'\x1f'"=firstmate:=fm-$id" \
    "teardown did not call tmux kill-window with exact session and window selectors"

  pass "fm-teardown.sh: treehouse return remains compatible while tmux cleanup uses exact selectors"
}

# --- backend selection loudly refuses an unknown backend --------------------

test_spawn_refuses_unknown_backend_flag() {
  local out status
  # bogus names a backend with no adapter at all; zellij and orca both
  # graduated to real adapters and have their own spawn tests.
  out=$(FM_ROOT_OVERRIDE='' FM_HOME='' FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' \
    FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" nope-backend-z1 projects/none claude --mode no-mistakes --yolo off --backend bogus 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "fm-spawn --backend bogus should refuse"
  assert_contains "$out" "unknown backend 'bogus'" "fm-spawn did not name the rejected backend"
  pass "fm-spawn.sh --backend bogus is refused loudly"
}

test_spawn_refuses_codex_app_backend_flag() {
  local out status
  out=$(FM_ROOT_OVERRIDE='' FM_HOME='' FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' \
    FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" nope-codex-app-z1 projects/none claude --mode no-mistakes --yolo off --backend codex-app 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "fm-spawn --backend codex-app should refuse"
  assert_contains "$out" "unknown backend 'codex-app'" "fm-spawn did not preserve the blocked codex-app contract"
  pass "fm-spawn.sh --backend codex-app is refused"
}

test_spawn_refuses_unknown_fm_backend_env() {
  local out status
  out=$(FM_ROOT_OVERRIDE='' FM_HOME='' FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' \
    FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' FM_SPAWN_NO_GUARD=1 FM_BACKEND=bogus \
    "$ROOT/bin/fm-spawn.sh" nope-backend-z2 projects/none claude --mode no-mistakes --yolo off 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "FM_BACKEND=bogus should refuse"
  assert_contains "$out" "unknown backend 'bogus'" "fm-spawn did not name the rejected FM_BACKEND"
  pass "fm-spawn.sh honors FM_BACKEND and refuses an unimplemented value loudly"
}

test_spawn_default_backend_writes_no_meta_field() {
  local proj wt data id state config out
  proj="$TMP_ROOT/nobackend-project"; wt="$TMP_ROOT/nobackend-wt"; data="$TMP_ROOT/nobackend-data"
  id="nobackendz3"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  local fb
  fb=$(make_spawn_fakebin "$TMP_ROOT/nobackend-fake" "$wt")
  mkdir -p "$data/$id"; write_spawn_brief "$data/$id/brief.md" "$id"
  state="$TMP_ROOT/nobackend-state"; config="$TMP_ROOT/nobackend-config"
  mkdir -p "$state" "$config"

  out=$(PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$ROOT" HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    FM_PROJECTS_OVERRIDE="$TMP_ROOT/unused-projects" FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" \
    FM_TMUX_LOG="$TMP_ROOT/nobackend.log" \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --mode no-mistakes --yolo off --backend tmux 2>&1)
  expect_code 0 $? "explicit --backend tmux should spawn successfully"$'\n'"$out"
  assert_no_grep 'backend=' "$state/$id.meta" \
    "an explicit --backend tmux (the default) must not write backend= to meta (P1 compatibility contract)"
  rm -rf "/tmp/fm-$id"
  pass "fm-spawn.sh: an explicit --backend tmux resolves silently and writes no backend= (missing means tmux)"
}

test_spawn_explicit_backend_flag_beats_autodetect_herdr_env() {
  local proj wt data id state config out fb
  proj="$TMP_ROOT/explicit-backend-project"; wt="$TMP_ROOT/explicit-backend-wt"; data="$TMP_ROOT/explicit-backend-data"
  id="explicitbackendz4"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  fb=$(make_spawn_fakebin "$TMP_ROOT/explicit-backend-fake" "$wt")
  mkdir -p "$data/$id"; write_spawn_brief "$data/$id/brief.md" "$id"
  state="$TMP_ROOT/explicit-backend-state"; config="$TMP_ROOT/explicit-backend-config"
  mkdir -p "$state" "$config"

  # HERDR_ENV=1 is present (as if firstmate itself were running under herdr),
  # but an explicit --backend tmux flag must still win outright.
  out=$(PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$ROOT" HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    FM_PROJECTS_OVERRIDE="$TMP_ROOT/unused-projects" FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" HERDR_ENV=1 \
    FM_TMUX_LOG="$TMP_ROOT/explicit-backend.log" \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --mode no-mistakes --yolo off --backend tmux 2>&1)
  expect_code 0 $? "explicit --backend tmux should spawn successfully even with HERDR_ENV=1 set"$'\n'"$out"
  assert_no_grep 'backend=' "$state/$id.meta" \
    "an explicit --backend tmux must win over an ambient HERDR_ENV=1 auto-detect marker"
  rm -rf "/tmp/fm-$id"
  pass "fm-spawn.sh: explicit --backend tmux wins over an ambient HERDR_ENV=1 auto-detect marker"
}

test_spawn_autodetect_nesting_resolves_tmux_silently() {
  local proj wt data id state config out fb
  proj="$TMP_ROOT/nest-project"; wt="$TMP_ROOT/nest-wt"; data="$TMP_ROOT/nest-data"
  id="nestbackendz5"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  fb=$(make_spawn_fakebin "$TMP_ROOT/nest-fake" "$wt")
  mkdir -p "$data/$id"; write_spawn_brief "$data/$id/brief.md" "$id"
  state="$TMP_ROOT/nest-state"; config="$TMP_ROOT/nest-config"
  mkdir -p "$state" "$config"

  # No --backend, no FM_BACKEND, no config/backend: nothing is explicitly
  # configured, so auto-detect runs. $TMUX and HERDR_ENV=1 are both present
  # (tmux nested inside a herdr pane) - the full fm-spawn.sh pipeline, not just
  # fm_backend_name, must resolve this to tmux and stay completely silent about
  # it (today's default path, byte-identical).
  out=$(PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$ROOT" HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    FM_PROJECTS_OVERRIDE="$TMP_ROOT/unused-projects" FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" HERDR_ENV=1 \
    FM_TMUX_LOG="$TMP_ROOT/nest.log" \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --mode no-mistakes --yolo off 2>&1)
  expect_code 0 $? "fm-spawn.sh should auto-detect tmux and spawn successfully for nested tmux-in-herdr"$'\n'"$out"
  assert_no_grep 'backend=' "$state/$id.meta" \
    "auto-detected nested tmux-in-herdr must resolve to tmux (missing backend= means tmux)"
  case "$out" in
    *NOTICE*) fail "auto-detecting tmux (even nested inside herdr) must stay silent, no NOTICE expected"$'\n'"$out" ;;
  esac
  rm -rf "/tmp/fm-$id"
  pass "fm-spawn.sh: auto-detect resolves nested tmux-in-herdr to tmux and stays silent end to end"
}

# CI's stock macOS Bash lane sets FM_TEST_STOCK_BASH=1 to run just the adapter
# adapter and helper prechecks. Adding another stock-bash case adds it here,
# not to ci.yml.
if [ -n "${FM_TEST_STOCK_BASH:-}" ]; then
  fm_test_run \
    test_backend_source_requires_missing_adapter_file \
    test_backend_source_requires_unreadable_adapter_file \
    test_backend_source_requires_missing_hermes_helper \
    test_backend_source_requires_unreadable_hermes_helper
  exit 0
fi
# Snapshot identity before any in-process reassignment of HERDR_PANE_ID.
test_herdr_target_is_self_is_the_pane_the_process_started_in() {
  local dir out
  dir="$TMP_ROOT/herdr-self-target"
  mkdir -p "$dir/fakebin"
  cat > "$dir/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_HERDR_LOG:?}"
exit 1
SH
  chmod +x "$dir/fakebin/herdr"
  : > "$dir/herdr.log"
  # shellcheck disable=SC2016  # Expanded by the child bash.
  out=$(env -u HERDR_SOCKET_PATH -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
    HERDR_ENV=1 HERDR_SESSION=lab HERDR_PANE_ID=w1:p2 \
    PATH="$dir/fakebin:$PATH" FM_FAKE_HERDR_LOG="$dir/herdr.log" bash -c '
      . "$1/bin/fm-backend.sh"
      v() { if fm_backend_target_is_self "$@"; then printf "self "; else printf "other "; fi; }
      v herdr lab:w1:p2; v herdr lab:w1:p3; v herdr other:w1:p2; v tmux lab:w1:p2
      HERDR_PANE_ID=w1:p3
      . "$1/bin/fm-backend.sh"
      v herdr lab:w1:p3; v herdr lab:w1:p2
      printf "state=%s alive=%s" "$(fm_backend_agent_state herdr lab:w1:p2)" "$(fm_backend_agent_alive herdr lab:w1:p2)"
    ' _ "$ROOT")
  assert_equals "self other other other other self state=missing alive=dead" "$out" \
    "only the exact pane the process started in should read as self, and as a gone endpoint"
  [ ! -s "$dir/herdr.log" ] || fail "the caller's own pane must be classified without any Herdr call: $(cat "$dir/herdr.log")"

  # shellcheck disable=SC2016  # Expanded by the child bash.
  out=$(env -u HERDR_SESSION -u HERDR_SOCKET_PATH HERDR_ENV=1 HERDR_PANE_ID=w1:p2 bash -c '
      . "$1/bin/fm-backend.sh"
      if fm_backend_target_is_self herdr default:w1:p2; then printf self; else printf other; fi
    ' _ "$ROOT")
  assert_equals self "$out" "an unnamed Herdr session is the default session"
  # shellcheck disable=SC2016  # Expanded by the child bash.
  out=$(env -u HERDR_ENV -u HERDR_SOCKET_PATH HERDR_SESSION=lab HERDR_PANE_ID=w1:p2 bash -c '
      . "$1/bin/fm-backend.sh"
      if fm_backend_target_is_self herdr lab:w1:p2; then printf self; else printf other; fi
    ' _ "$ROOT")
  assert_equals other "$out" "a pane id without the Herdr marker is not a pane this process runs in"
  pass "fm_backend_target_is_self: the exact Herdr pane the process started in reads as a gone endpoint, unmoved by later HERDR_PANE_ID reuse"
}

# Refused self-pane steering must not enqueue a message or touch the runtime.
test_peek_and_send_refuse_a_record_naming_the_callers_own_pane() {
  local dir out rc
  dir="$TMP_ROOT/herdr-self-entry"
  mkdir -p "$dir/fakebin" "$dir/home/state" "$dir/home/data" "$dir/home/config" "$dir/wt"
  cat > "$dir/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_HERDR_LOG:?}"
exit 0
SH
  chmod +x "$dir/fakebin/herdr"
  : > "$dir/herdr.log"
  fm_write_meta "$dir/home/state/t1.meta" \
    "window=lab:w1:p2" "endpoint_task_id=t1" "worktree=$dir/wt" "harness=claude" "kind=ship" \
    "backend=herdr" "herdr_session=lab" "herdr_workspace_id=w1" "herdr_tab_id=w1:t2" "herdr_pane_id=w1:p2"
  out=$(env -u HERDR_SOCKET_PATH HERDR_ENV=1 HERDR_SESSION=lab HERDR_PANE_ID=w1:p2 \
    PATH="$dir/fakebin:$PATH" FM_FAKE_HERDR_LOG="$dir/herdr.log" FM_HOME="$dir/home" \
    "$ROOT/bin/fm-peek.sh" t1 2>&1); rc=$?
  expect_code 1 "$rc" "peek of a record naming the caller's own pane should refuse"$'\n'"$out"
  assert_contains "$out" "this firstmate session's own pane" "the peek refusal should name the reason"
  assert_contains "$out" "bin/fm-control.sh t1 relaunch" "a ship task's refusal should name its relaunch"
  out=$(env -u HERDR_SOCKET_PATH HERDR_ENV=1 HERDR_SESSION=lab HERDR_PANE_ID=w1:p2 \
    PATH="$dir/fakebin:$PATH" FM_FAKE_HERDR_LOG="$dir/herdr.log" FM_HOME="$dir/home" \
    "$ROOT/bin/fm-send.sh" t1 "status please" 2>&1); rc=$?
  expect_code 1 "$rc" "a steer to a record naming the caller's own pane should refuse"$'\n'"$out"
  assert_contains "$out" "nothing was sent" "the send refusal should say nothing was sent"
  # fm-spawn.sh refuses to relaunch a secondmate whose endpoint is gone.
  fm_write_meta "$dir/home/state/t1.meta" \
    "window=lab:w1:p2" "endpoint_task_id=t1" "worktree=$dir/wt" "harness=claude" "kind=secondmate" \
    "backend=herdr" "herdr_session=lab" "herdr_workspace_id=w1" "herdr_tab_id=w1:t2" "herdr_pane_id=w1:p2"
  out=$(env -u HERDR_SOCKET_PATH HERDR_ENV=1 HERDR_SESSION=lab HERDR_PANE_ID=w1:p2 \
    PATH="$dir/fakebin:$PATH" FM_FAKE_HERDR_LOG="$dir/herdr.log" FM_HOME="$dir/home" \
    "$ROOT/bin/fm-peek.sh" t1 2>&1); rc=$?
  expect_code 1 "$rc" "peek of a secondmate record naming the caller's own pane should refuse"$'\n'"$out"
  assert_contains "$out" "bin/fm-spawn.sh t1 --secondmate" "a secondmate's refusal should name its respawn"
  assert_not_contains "$out" "relaunch" "a secondmate's refusal must not point at the relaunch it refuses"
  out=$(env -u HERDR_SOCKET_PATH HERDR_ENV=1 HERDR_SESSION=lab HERDR_PANE_ID=w1:p2 \
    PATH="$dir/fakebin:$PATH" FM_FAKE_HERDR_LOG="$dir/herdr.log" FM_HOME="$dir/home" \
    "$ROOT/bin/fm-send.sh" t1 "status please" 2>&1); rc=$?
  expect_code 1 "$rc" "a steer to a secondmate record naming the caller's own pane should refuse"$'\n'"$out"
  assert_contains "$out" "bin/fm-spawn.sh t1 --secondmate" "a secondmate's send refusal should name its respawn"
  assert_no_regex 'pane read|send-text|send-keys|pane run' "$dir/herdr.log" \
    "the caller's own pane must not be read or typed into"
  [ -z "$(find "$dir/home/state" -path '*t1.inbox*' -name '*.msg' 2>/dev/null)" ] \
    || fail "a refused steer must not leave a durable inbox record"
  pass "fm-peek and fm-send: a record naming the caller's own Herdr pane is refused without reading or typing into it"
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit 0
fi

backend_base_ref >/dev/null

test_backend_name_precedence
test_backend_detect_t3_explicit_only
test_backend_detect_precedence
test_backend_detect_cmux_fallback_bundle_id
test_backend_detect_cmux_fallback_requires_darwin
test_backend_detect_cmux_fallback_tmux_nested_false_positive
test_backend_detect_cmux_fallback_ancestry_pid_match
test_backend_detect_cmux_fallback_ancestry_comm_match
test_backend_detect_cmux_fallback_ancestry_stops_at_launchd
test_backend_name_cmux_fallback_notice
test_backend_name_autodetect_notice
test_backend_paseo_is_never_autodetected
test_backend_rex_autodetect
test_backend_detect_herdr_app
test_backend_name_herdr_app
test_backend_tern_is_never_autodetected
test_backend_dispatch_tables_include_tern
test_backend_name_explicit_beats_detection
test_backend_validate_refuses_unknown
test_backend_capability_table_matches_prior_name_lists
test_backend_capability_refuses_unknown_names
test_backend_source_shell_portable
test_backend_source_requires_missing_adapter_file
test_backend_source_requires_unreadable_adapter_file
test_backend_source_requires_missing_hermes_helper
test_backend_source_requires_unreadable_hermes_helper
test_backend_validate_spawn_accepts_orca
test_meta_get_and_backend_of_meta
test_resolve_selector_three_forms
test_backend_of_selector_matches_explicit_target_meta
test_send_tmux_contract
test_peek_conformance_old_vs_new
test_spawn_symlinked_project_prefix_avoids_false_refusal
test_teardown_conformance_old_vs_new
test_spawn_refuses_unknown_backend_flag
test_spawn_refuses_codex_app_backend_flag
test_spawn_refuses_unknown_fm_backend_env
test_spawn_default_backend_writes_no_meta_field
test_spawn_explicit_backend_flag_beats_autodetect_herdr_env
test_spawn_autodetect_nesting_resolves_tmux_silently
test_herdr_target_is_self_is_the_pane_the_process_started_in
test_peek_and_send_refuse_a_record_naming_the_callers_own_pane
