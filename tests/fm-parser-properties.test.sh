#!/usr/bin/env bash
# tests/fm-parser-properties.test.sh - deterministic seeded parser property and
# differential tests plus ambient-session environment scrub regressions.
#
# Covers:
#   1. tests/lib.sh ambient-session environment scrubbing (strips leaked
#      harness/terminal/session vars while preserving intentional test controls
#      and honoring FM_TEST_KEEP_AMBIENT_ENV=1).
#   2. bin/fm-classify-lib.sh single-line parser invariants across 180 seeded
#      cases (verb, decision key, note, [at=<epoch>], tag-order commutation,
#      before-colon vs colon-first key equivalence, malformed-tag resilience,
#      and strict correlation-token rejection).
#   3. bin/fm-classify-lib.sh whole-file vs incremental cursor-backed fold vs
#      independent reference oracle across 12 seeded multi-step histories
#      (24 append snapshots, plus fmd sidecar parity when built).
#   4. bin/fm-brief-heading-lib.sh fenced-code invariance, nested subheading
#      preservation, round-trip extraction, and stdin/file parity across 16
#      seeded generated briefs.
#
# Deterministic seed: override with FM_PROP_SEED=<int> (default 20261208).
# Pure Bash 3.2 compatible, zero sleeps, <5s target runtime.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$ROOT/bin/fm-classify-lib.sh"
# shellcheck source=bin/fm-brief-heading-lib.sh
. "$ROOT/bin/fm-brief-heading-lib.sh"
# shellcheck source=bin/fm-fmd-seam.sh
. "$ROOT/bin/fm-fmd-seam.sh"

TMP_ROOT=$(fm_test_tmproot fm-parser-props)

# --- deterministic Bash 3.2 PRNG (31-bit LCG, zero subshells) ---------------

_PROP_SEED=${FM_PROP_SEED:-20261208}
case "$_PROP_SEED" in
  '' | *[!0-9]*) fail "FM_PROP_SEED must be a non-negative integer, got '$_PROP_SEED'" ;;
esac
_PROP_SEED=$((10#$_PROP_SEED))
_PROP_STATE=$(( _PROP_SEED & 2147483647 ))
_PROP_RAND=0

prop_reset_seed() {  # <offset>
  _PROP_STATE=$(( (_PROP_SEED + $1) & 2147483647 ))
}

prop_next() {  # <modulus> -> sets _PROP_RAND in [0, modulus-1]
  _PROP_STATE=$(( (_PROP_STATE * 1103515245 + 12345) & 2147483647 ))
  _PROP_RAND=$(( (_PROP_STATE >> 16) % $1 ))
}

prop_hex16() {  # <out-var> -> 16 deterministic lowercase hex chars
  local __ph_digits='0123456789abcdef' __ph_acc='' __ph_i=0
  while [ "$__ph_i" -lt 16 ]; do
    prop_next 16
    __ph_acc="${__ph_acc}${__ph_digits:$_PROP_RAND:1}"
    __ph_i=$((__ph_i + 1))
  done
  printf -v "$1" '%s' "$__ph_acc"
}

# --- 1. Ambient-session environment scrub regression ------------------------

test_ambient_env_scrub_strips_session_leaks_and_preserves_controls() {
  local out rc=0

  # shellcheck disable=SC2016
  out=$(
    env \
      CLAUDECODE=1 \
      CLAUDE_CODE_SESSION_ID=sess-leak \
      CLAUDE_CODE_ENTRYPOINT=cli \
      CLAUDE_PID=99999 \
      CLAUDE_CONFIG_DIR=/tmp/leak-claude \
      CODEX_THREAD_ID=thread-leak \
      CODEX_SESSION_ID=codex-sess-leak \
      CODEX_HOME=/tmp/leak-codex \
      PI_CODING_AGENT=true \
      PI_CODING_AGENT_DIR=/tmp/leak-pi \
      HERDR_ENV=1 \
      HERDR_SESSION=live-session \
      HERDR_PANE_ID=w1:p9 \
      HERDR_SOCKET_PATH=/tmp/leak.sock \
      TMUX=/tmp/tmux-0/default,123,0 \
      TMUX_PANE=%42 \
      CMUX_WORKSPACE_ID=ws-leak \
      CMUX_SURFACE_ID=sf-leak \
      ZELLIJ=0 \
      ZELLIJ_SESSION_NAME=z-leak \
      PASEO_WORKSPACE_ID=pw-leak \
      PASEO_AGENT_ID=pa-leak \
      T3CODE_SESSION_ID=t3-leak \
      ORCA_TERMINAL_HANDLE=term_leak \
      ORCA_TERMINAL_ID=tid-leak \
      ORCA_WORKSPACE_ID=ows-leak \
      ORCA_SERVER_URL=http://127.0.0.1:9999 \
      ORCA_SESSION_ID=os-leak \
      REX_SESSION=session:leak \
      REX_BLOCK=block:leak \
      REX_SERVER=http://127.0.0.1:8888 \
      TERM_PROGRAM=Orca \
      CURSOR_AGENT=1 \
      CURSOR_INVOKED_AS=cursor-agent \
      GEMINI_CLI=1 \
      GROK_AGENT=1 \
      ATLASSIAN_AGENT_TYPE=rovo \
      ROVODEV_CLI=1 \
      FM_HOME=/tmp/leak-home \
      FM_TASK_ID=t-leak \
      FM_TASK_INBOX=/tmp/leak-inbox \
      FM_PUBLIC_FOLLOWUP_PRIMARY_HOME=/tmp/leak-primary \
      FM_SESSION_ENDPOINT_META=/tmp/leak-endpoint \
      FM_SESSION_ID=fm-sess-leak \
      FM_LEASE_HOLDER_SESSION=lease-leak \
      FM_SUPERVISOR_TARGET=sup-leak \
      FM_SUPERVISOR_BACKEND=orca \
      FM_PI_HARNESS=1 \
      AK_LIFECYCLE_POLICY=auto \
      AK_LIFECYCLE_SUPERVISOR=main \
      AK_LIFECYCLE_SUPERVISOR_DECLARATION=/tmp/leak-decl \
      TMUX_TMPDIR=/var/tmp/keep-tmux \
      REX_BIN_DIR=/opt/keep-rex \
      HERDR_LAB_HELPER=/opt/keep-herdr-lab \
      HERDR_TEST_STOP_AFTER_EXIT=1 \
      PI_CODEX_NATIVE_PACKAGE=/opt/keep-pi-pkg \
      FM_TEST_SKIP_ORPHAN_REAP=1 \
      FM_LIVE=0 \
      FM_ORCA_LOG=/var/tmp/keep-orca.log \
      FM_BASH_COMPAT_KEEP=1 \
      FM_CONFIG_OVERRIDE=/var/tmp/keep-cfg \
      FM_TEST_LIB_SOURCED= \
      bash -c '
        set -eu
        . "$1"
        leaked=""
        for v in \
          CLAUDECODE CLAUDE_CODE_SESSION_ID CLAUDE_CODE_ENTRYPOINT CLAUDE_PID CLAUDE_CONFIG_DIR \
          CODEX_THREAD_ID CODEX_SESSION_ID CODEX_HOME \
          PI_CODING_AGENT PI_CODING_AGENT_DIR \
          HERDR_ENV HERDR_SESSION HERDR_PANE_ID HERDR_SOCKET_PATH \
          TMUX TMUX_PANE \
          CMUX_WORKSPACE_ID CMUX_SURFACE_ID \
          ZELLIJ ZELLIJ_SESSION_NAME \
          PASEO_WORKSPACE_ID PASEO_AGENT_ID \
          T3CODE_SESSION_ID \
          ORCA_TERMINAL_HANDLE ORCA_TERMINAL_ID ORCA_WORKSPACE_ID ORCA_SERVER_URL ORCA_SESSION_ID \
          REX_SESSION REX_BLOCK REX_SERVER \
          TERM_PROGRAM CURSOR_AGENT CURSOR_INVOKED_AS GEMINI_CLI GROK_AGENT ATLASSIAN_AGENT_TYPE ROVODEV_CLI \
          FM_HOME FM_TASK_ID FM_TASK_INBOX FM_PUBLIC_FOLLOWUP_PRIMARY_HOME \
          FM_SESSION_ENDPOINT_META FM_SESSION_ID FM_LEASE_HOLDER_SESSION \
          FM_SUPERVISOR_TARGET FM_SUPERVISOR_BACKEND FM_PI_HARNESS \
          AK_LIFECYCLE_POLICY AK_LIFECYCLE_SUPERVISOR AK_LIFECYCLE_SUPERVISOR_DECLARATION; do
          if [ -n "${!v+x}" ]; then
            leaked="$leaked $v=${!v}"
          fi
        done
        [ -z "$leaked" ] || { printf "leaked:%s\n" "$leaked"; exit 1; }

        [ "${TMUX_TMPDIR:-}" = "/var/tmp/keep-tmux" ] || { printf "lost TMUX_TMPDIR\n"; exit 1; }
        [ "${REX_BIN_DIR:-}" = "/opt/keep-rex" ] || { printf "lost REX_BIN_DIR\n"; exit 1; }
        [ "${HERDR_LAB_HELPER:-}" = "/opt/keep-herdr-lab" ] || { printf "lost HERDR_LAB_HELPER\n"; exit 1; }
        [ "${HERDR_TEST_STOP_AFTER_EXIT:-}" = "1" ] || { printf "lost HERDR_TEST_STOP_AFTER_EXIT\n"; exit 1; }
        [ "${PI_CODEX_NATIVE_PACKAGE:-}" = "/opt/keep-pi-pkg" ] || { printf "lost PI_CODEX_NATIVE_PACKAGE\n"; exit 1; }
        [ "${FM_TEST_SKIP_ORPHAN_REAP:-}" = "1" ] || { printf "lost FM_TEST_SKIP_ORPHAN_REAP\n"; exit 1; }
        [ "${FM_LIVE:-}" = "0" ] || { printf "lost FM_LIVE\n"; exit 1; }
        [ "${FM_ORCA_LOG:-}" = "/var/tmp/keep-orca.log" ] || { printf "lost FM_ORCA_LOG\n"; exit 1; }
        [ "${FM_BASH_COMPAT_KEEP:-}" = "1" ] || { printf "lost FM_BASH_COMPAT_KEEP\n"; exit 1; }
        [ "${FM_CONFIG_OVERRIDE:-}" = "/var/tmp/keep-cfg" ] || { printf "lost FM_CONFIG_OVERRIDE\n"; exit 1; }
        printf "clean\n"
      ' _ "$ROOT/tests/lib.sh" 2>&1
  ) || rc=$?
  [ "$rc" -eq 0 ] && [ "$out" = "clean" ] \
    || fail "ambient env scrub failed (rc=$rc): $out"

  # Opt-out: FM_TEST_KEEP_AMBIENT_ENV=1 skips the broad scrub while retaining
  # the existing unconditional FM_TASK_ID / FM_HOME / ORCA_TERMINAL_HANDLE /
  # REX_SESSION / REX_BLOCK guards.
  # shellcheck disable=SC2016
  out=$(
    env \
      FM_TEST_KEEP_AMBIENT_ENV=1 \
      FM_TEST_SKIP_ORPHAN_REAP=1 \
      FM_TEST_LIB_SOURCED= \
      CLAUDECODE=1 \
      TMUX_PANE=%7 \
      ORCA_WORKSPACE_ID=ws-kept \
      ORCA_TERMINAL_HANDLE=term_dropped \
      FM_HOME=/tmp/dropped-home \
      bash -c '
        set -eu
        . "$1"
        [ "${CLAUDECODE:-}" = "1" ] || { printf "opt-out dropped CLAUDECODE\n"; exit 1; }
        [ "${TMUX_PANE:-}" = "%7" ] || { printf "opt-out dropped TMUX_PANE\n"; exit 1; }
        [ "${ORCA_WORKSPACE_ID:-}" = "ws-kept" ] || { printf "opt-out dropped ORCA_WORKSPACE_ID\n"; exit 1; }
        [ -z "${ORCA_TERMINAL_HANDLE+x}" ] || { printf "opt-out kept ORCA_TERMINAL_HANDLE\n"; exit 1; }
        [ -z "${FM_HOME+x}" ] || { printf "opt-out kept FM_HOME\n"; exit 1; }
        printf "optout-ok\n"
      ' _ "$ROOT/tests/lib.sh" 2>&1
  ) || rc=$?
  [ "$rc" -eq 0 ] && [ "$out" = "optout-ok" ] \
    || fail "ambient env scrub opt-out failed (rc=$rc): $out"

  pass "tests/lib.sh scrubs ambient harness/session vars, preserves test controls, and honors FM_TEST_KEEP_AMBIENT_ENV=1"
}

# --- 2. Seeded single-line parser properties (bin/fm-classify-lib.sh) -------

test_classify_line_parser_seeded_properties() {
  local -a verbs=(needs-decision blocked resolved working paused 'done' failed note)
  local -a slugs=(api-shape auth.v2 db_pool route-1 deploy.key-9 q0)
  local -a notes=(
    'pick REST or RPC'
    'waiting on deploy: token'
    'see [key=prose-only] in logs'
    'path C:\notes and [at=1700000000] literal'
    'rebased onto merged #76'
    'PR ready after checks green'
  )
  local -a bad_ats=(
    '[at=]'
    '[at=bad]'
    '[at=10:30]'
    '[at=2026-12-08T01:02:03Z]'
    '[at=01700000000]'
    '[at=9999999999999]'
    '[at=1] [at=2]'
  )
  local -a bad_corrs=(
    'corr='
    'corr=deadbeef'
    'corr=0123456789abcdef0'
    'corr=ZZZZ0123456789ab'
    'xcorr=0123456789abcdef'
    'extra=value'
  )

  prop_reset_seed 101
  local i=0 verb slug note corr epoch
  local line_a line_b line_c
  local got_v_a got_v_b got_v_c got_k_a got_k_b got_k_c
  local got_n_a got_n_b got_n_c got_e_a got_e_b got_e_c
  local bad_at bad_corr bad_line bad_v bad_k bad_n stamped_again

  while [ "$i" -lt 180 ]; do
    prop_next "${#verbs[@]}"; verb=${verbs[$_PROP_RAND]}
    prop_next "${#slugs[@]}"; slug=${slugs[$_PROP_RAND]}
    prop_next "${#notes[@]}"; note=${notes[$_PROP_RAND]}
    prop_hex16 corr
    prop_next 32768; epoch=$((1700000000 + _PROP_RAND))

    # Three equivalent encodings of the same status event:
    #   A: before-colon key, unbracketed corr, trailing [at=...]
    #   B: [at=...] ahead of [corr=...] and before-colon [key=...]
    #   C: colon-first [key=...] after [at=...] and unbracketed corr
    line_a="$verb corr=$corr [key=$slug] [at=$epoch]: $note"
    line_b="$verb [at=$epoch] [corr=$corr] [key=$slug]: $note"
    line_c="$verb corr=$corr [at=$epoch]: [key=$slug] $note"

    status_line_verb "$line_a" got_v_a
    status_line_verb "$line_b" got_v_b
    status_line_verb "$line_c" got_v_c
    [ "$got_v_a" = "$verb" ] && [ "$got_v_b" = "$verb" ] && [ "$got_v_c" = "$verb" ] \
      || fail "case $i: verb commutation mismatch ($got_v_a / $got_v_b / $got_v_c vs $verb)"

    _fm_decision_key_into got_k_a "$line_a" || fail "case $i: key parse failed on A"
    _fm_decision_key_into got_k_b "$line_b" || fail "case $i: key parse failed on B"
    _fm_decision_key_into got_k_c "$line_c" || fail "case $i: key parse failed on C"
    [ "$got_k_a" = "$slug" ] && [ "$got_k_b" = "$slug" ] && [ "$got_k_c" = "$slug" ] \
      || fail "case $i: key commutation mismatch ($got_k_a / $got_k_b / $got_k_c vs $slug)"

    status_line_note "$line_a" got_n_a
    status_line_note "$line_b" got_n_b
    status_line_note "$line_c" got_n_c
    [ "$got_n_a" = "$note" ] && [ "$got_n_b" = "$note" ] && [ "$got_n_c" = "$note" ] \
      || fail "case $i: note commutation mismatch ([$got_n_a] / [$got_n_b] / [$got_n_c] vs [$note])"

    status_line_at_epoch "$line_a" got_e_a || fail "case $i: epoch missing on A"
    status_line_at_epoch "$line_b" got_e_b || fail "case $i: epoch missing on B"
    status_line_at_epoch "$line_c" got_e_c || fail "case $i: epoch missing on C"
    [ "$got_e_a" = "$epoch" ] && [ "$got_e_b" = "$epoch" ] && [ "$got_e_c" = "$epoch" ] \
      || fail "case $i: epoch mismatch ($got_e_a / $got_e_b / $got_e_c vs $epoch)"

    # Predicates must agree across encodings and match verb semantics.
    case "$verb" in
      'done')
        if ! status_is_done_verb "$line_a" || ! status_is_done_verb "$line_c"; then
          fail "case $i: done verb rejected"
        fi
        if ! status_is_terminal_verb "$line_a" || ! status_is_terminal_verb "$line_b"; then
          fail "case $i: done not terminal"
        fi
        if status_is_paused "$line_a"; then
          fail "case $i: done read as paused"
        fi
        ;;
      failed | needs-decision | blocked)
        if status_is_done_verb "$line_a"; then
          fail "case $i: $verb read as done"
        fi
        if ! status_is_terminal_verb "$line_a" || ! status_is_terminal_verb "$line_c"; then
          fail "case $i: $verb not terminal"
        fi
        if status_is_paused "$line_a"; then
          fail "case $i: $verb read as paused"
        fi
        ;;
      paused)
        if ! status_is_paused "$line_a" || ! status_is_paused "$line_b" || ! status_is_paused "$line_c"; then
          fail "case $i: paused rejected"
        fi
        if status_is_terminal_verb "$line_a"; then
          fail "case $i: paused read as terminal"
        fi
        if status_is_done_verb "$line_a"; then
          fail "case $i: paused read as done"
        fi
        ;;
      working | resolved | note)
        if status_is_paused "$line_a"; then
          fail "case $i: $verb read as paused"
        fi
        if status_is_terminal_verb "$line_a"; then
          fail "case $i: $verb read as terminal"
        fi
        if status_is_done_verb "$line_a"; then
          fail "case $i: $verb read as done"
        fi
        ;;
    esac

    # Malformed [at=...] must never invent an epoch, yet must still preserve
    # verb, key, and note (including colon-bearing [at=10:30]).
    prop_next "${#bad_ats[@]}"; bad_at=${bad_ats[$_PROP_RAND]}
    bad_line="$verb [key=$slug] $bad_at: $note"
    if status_line_at_epoch "$bad_line" got_e_a; then
      fail "case $i: malformed time tag invented epoch '$got_e_a' from '$bad_line'"
    fi
    status_line_verb "$bad_line" bad_v
    _fm_decision_key_into bad_k "$bad_line" || fail "case $i: malformed time hid key on '$bad_line'"
    status_line_note "$bad_line" bad_n
    [ "$bad_v" = "$verb" ] && [ "$bad_k" = "$slug" ] && [ "$bad_n" = "$note" ] \
      || fail "case $i: malformed time corrupted parse (v=$bad_v k=$bad_k n=$bad_n) on '$bad_line'"

    # Malformed correlation token or token-first prefix must never reduce to a bare verb.
    prop_next "${#bad_corrs[@]}"; bad_corr=${bad_corrs[$_PROP_RAND]}
    status_line_verb "$verb $bad_corr [key=$slug]: $note" bad_v
    [ "$bad_v" != "$verb" ] \
      || fail "case $i: malformed token '$bad_corr' reduced to bare verb '$verb'"
    status_line_verb "corr=$corr $verb [key=$slug]: $note" bad_v
    [ "$bad_v" != "$verb" ] \
      || fail "case $i: token-first line reduced to bare verb '$verb'"

    # Spot-check status_stamp_line idempotence (avoid forking date 160x).
    if [ $((i % 16)) -eq 0 ]; then
      stamped_again=$(status_stamp_line "$line_a")
      [ "$stamped_again" = "$line_a" ] \
        || fail "case $i: status_stamp_line mutated already-stamped line"
    fi

    i=$((i + 1))
  done

  pass "bin/fm-classify-lib.sh single-line parser satisfies commutation, equivalence, and strictness across 180 seeded cases (seed=$_PROP_SEED)"
}

# --- 3. Seeded differential fold properties (whole vs incremental vs oracle vs fmd)

# Independent pure-Bash reference implementation of the open-decisions fold
# contract for differential checking against bin/fm-classify-lib.sh.
prop_ref_drop_key() {  # <out-var> <set> <key>
  local __out=$1 __rest=$2 __key=$3 __line __acc=''
  while [ -n "$__rest" ]; do
    case "$__rest" in
      *$'\n'*)
        __line=${__rest%%$'\n'*}
        __rest=${__rest#*$'\n'}
        ;;
      *)
        __line=$__rest
        __rest=''
        ;;
    esac
    [ -n "$__line" ] || continue
    case "$__line" in
      "${__key}"$'\t'*) ;;
      *) __acc="${__acc}${__line}"$'\n' ;;
    esac
  done
  printf -v "$__out" '%s' "$__acc"
}

prop_ref_reserved_ok() {  # <key> <note>
  local k=$1 n=$2 p rest
  for p in pending-reply- claim-refuted-; do
    case "$k" in
      "$p"*)
        case "$n" in
          "$p"*)
            rest=${n#"$p"}
            case "$rest" in *:*) return 0 ;; *) return 1 ;; esac
            ;;
          *) return 1 ;;
        esac
        ;;
    esac
  done
  return 0
}

prop_ref_fold_file() {  # <out-var> <file> <kind>
  local __out=$1 __file=$2 __kind=$3
  local __open='' __line __u __v __k __n __has_colon __has_key
  while IFS= read -r __line || [ -n "$__line" ]; do
    # Unstamp [at=...] before first colon
    __u=$__line
    local __keep='' __before
    while :; do
      case "$__u" in *\[at=*\]*) ;; *) break ;; esac
      __before=${__u%%\[at=*}
      case "$__before" in *:*) break ;; esac
      __keep="${__keep}${__before% }"
      __u=${__u#*\[at=}
      __u=${__u#*\]}
    done
    __u="${__keep}${__u}"

    # Extract bare verb
    local __head=${__line%%:*} __word __vw=''
    __head=${__head%%\[*}
    __head=${__head#"${__head%%[![:space:]]*}"}
    __head=${__head%"${__head##*[![:space:]]}"}
    case "$__head" in
      *corr=*)
        __word=${__head%%[[:space:]]*}
        __vw=$__word
        __head=${__head#"$__word"}
        __head=${__head#"${__head%%[![:space:]]*}"}
        while [ -n "$__head" ]; do
          __word=${__head%%[[:space:]]*}
          __head=${__head#"$__word"}
          __head=${__head#"${__head%%[![:space:]]*}"}
          case "$__word" in
            corr=[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]) continue ;;
          esac
          __vw="$__vw $__word"
        done
        __v=$__vw
        ;;
      *) __v=$__head ;;
    esac

    case "$__v" in
      needs-decision | blocked | resolved | done | failed) ;;
      *) continue ;;
    esac

    __has_colon=0
    case "$__u" in *:*) __has_colon=1 ;; esac
    __has_key=0
    case "$__u" in *\[key=*\]*) __has_key=1 ;; esac
    if [ "$__has_colon" -eq 0 ] && [ "$__has_key" -eq 0 ]; then
      continue
    fi

    if [ "$__has_colon" -eq 1 ]; then
      case "$__v:$__kind" in
        done:ship | done:scout | failed:ship | failed:scout)
          __open=''
          continue
          ;;
      esac
    fi

    case "$__v" in
      needs-decision | blocked | resolved) ;;
      *) continue ;;
    esac

    # Key + note extraction
    local __uhead=${__u%%:*} __rest
    if [ "$__has_colon" -eq 0 ]; then
      __uhead=$__u
    fi
    if case "$__uhead" in *\[key=*\]*) true ;; *) false ;; esac; then
      __k=${__uhead#*\[key=}
      __k=${__k%%\]*}
      case "$__k" in '' | *[!A-Za-z0-9._-]*) continue ;; esac
      if [ "$__has_colon" -eq 1 ]; then
        __n=${__u#*:}
        __n=${__n#"${__n%%[![:space:]]*}"}
      else
        __n=$__u
      fi
    elif [ "$__has_colon" -eq 1 ]; then
      __rest=${__u#*:}
      __rest=${__rest#"${__rest%%[![:space:]]*}"}
      case "$__rest" in
        \[key=*\]*)
          __k=${__rest#\[key=}
          __k=${__k%%\]*}
          case "$__k" in '' | *[!A-Za-z0-9._-]*) continue ;; esac
          __n=${__rest#"[key=$__k]"}
          __n=${__n#"${__n%%[![:space:]]*}"}
          ;;
        *)
          __k=default
          __n=$__rest
          ;;
      esac
    else
      __k=default
      __n=$__u
    fi

    prop_ref_reserved_ok "$__k" "$__n" || continue

    prop_ref_drop_key __open "$__open" "$__k"
    case "$__v" in
      needs-decision | blocked)
        __open="${__open}${__k}"$'\t'"${__v}"$'\t'"${__n}"$'\n'
        ;;
    esac
  done < "$__file"
  # Strip trailing newline to match command substitution output
  while :; do
    case "$__open" in
      *$'\n') __open=${__open%$'\n'} ;;
      *) break ;;
    esac
  done
  printf -v "$__out" '%s' "$__open"
}

prop_gen_status_line() {  # <out-var> <step-index>
  local __pg_out=$1 __pg_idx=$2
  local -a __pg_keys=(alpha beta gamma default pending-reply-pr1 claim-refuted-cr1)
  local -a __pg_bad_keys=('bad key' '' 'a/b')
  local __pg_action __pg_key __pg_corr __pg_epoch __pg_form __pg_line __pg_note

  prop_next 14; __pg_action=$_PROP_RAND
  prop_next "${#__pg_keys[@]}"; __pg_key=${__pg_keys[$_PROP_RAND]}
  prop_hex16 __pg_corr
  prop_next 32768; __pg_epoch=$((1700000000 + _PROP_RAND))
  prop_next 4; __pg_form=$_PROP_RAND

  # Generate valid or invalid reserved note text deterministically
  __pg_note="step $__pg_idx detail"
  case "$__pg_key" in
    pending-reply-*)
      prop_next 3
      if [ "$_PROP_RAND" -ne 0 ]; then
        __pg_note="pending-reply-missed: id=pr1 step=$__pg_idx"
      fi
      ;;
    claim-refuted-*)
      prop_next 3
      if [ "$_PROP_RAND" -ne 0 ]; then
        __pg_note="claim-refuted-reopen: id=cr1 step=$__pg_idx"
      fi
      ;;
  esac

  case "$__pg_action" in
    0 | 1 | 2)  # needs-decision
      case "$__pg_form" in
        0) __pg_line="needs-decision [key=$__pg_key]: $__pg_note" ;;
        1) __pg_line="needs-decision: [key=$__pg_key] $__pg_note" ;;
        2) __pg_line="needs-decision corr=$__pg_corr [key=$__pg_key] [at=$__pg_epoch]: $__pg_note" ;;
        3)
          if [ "$__pg_key" = default ]; then
            __pg_line="needs-decision: $__pg_note"
          else
            __pg_line="needs-decision [at=$__pg_epoch] [corr=$__pg_corr] [key=$__pg_key]: $__pg_note"
          fi
          ;;
      esac
      ;;
    3 | 4 | 5)  # blocked
      case "$__pg_form" in
        0) __pg_line="blocked [key=$__pg_key]: $__pg_note" ;;
        1) __pg_line="blocked: [key=$__pg_key] $__pg_note" ;;
        2) __pg_line="blocked corr=$__pg_corr [key=$__pg_key] [at=$__pg_epoch]: $__pg_note" ;;
        3)
          if [ "$__pg_key" = default ]; then
            __pg_line="blocked [at=$__pg_epoch]: $__pg_note"
          else
            __pg_line="blocked [at=10:30] [key=$__pg_key]: $__pg_note"
          fi
          ;;
      esac
      ;;
    6 | 7 | 8)  # resolved
      case "$__pg_form" in
        0) __pg_line="resolved [key=$__pg_key]: $__pg_note" ;;
        1) __pg_line="resolved: [key=$__pg_key] $__pg_note" ;;
        2) __pg_line="resolved corr=$__pg_corr [key=$__pg_key] [at=$__pg_epoch]: $__pg_note" ;;
        3)
          if [ "$__pg_key" = default ]; then
            __pg_line="resolved: $__pg_note"
          else
            __pg_line="resolved [corr=$__pg_corr] [key=$__pg_key]: $__pg_note"
          fi
          ;;
      esac
      ;;
    9)  # terminal done/failed
      if [ $((__pg_form % 2)) -eq 0 ]; then
        __pg_line="done [at=$__pg_epoch]: shipped batch $__pg_idx"
      else
        __pg_line="failed corr=$__pg_corr [at=$__pg_epoch]: test red $__pg_idx"
      fi
      ;;
    10)  # non-transition working/paused/note
      case $((__pg_form % 3)) in
        0) __pg_line="working: still checking [key=$__pg_key] step $__pg_idx" ;;
        1) __pg_line="paused [at=$__pg_epoch]: waiting on upstream $__pg_idx" ;;
        2) __pg_line="note: routine summary $__pg_idx" ;;
      esac
      ;;
    11)  # malformed stated key (must be a no-op)
      prop_next "${#__pg_bad_keys[@]}"
      if [ $((__pg_form % 2)) -eq 0 ]; then
        __pg_line="needs-decision [key=${__pg_bad_keys[$_PROP_RAND]}]: malformed before colon"
      else
        __pg_line="blocked: [key=${__pg_bad_keys[$_PROP_RAND]}] malformed colon first"
      fi
      ;;
    12)  # malformed corr / token-first impostor (must not open or close)
      if [ $((__pg_form % 2)) -eq 0 ]; then
        __pg_line="resolved corr=deadbeef [key=$__pg_key]: impostor close"
      else
        __pg_line="corr=$__pg_corr needs-decision [key=$__pg_key]: token-first impostor"
      fi
      ;;
    13)  # continuation prose without colon (must not open or close)
      case $((__pg_form % 3)) in
        0) __pg_line="  done" ;;
        1) __pg_line="  blocked" ;;
        2) __pg_line="continuation prose mentioning [key=$__pg_key] line $__pg_idx" ;;
      esac
      ;;
  esac
  printf -v "$__pg_out" '%s' "$__pg_line"
}

test_classify_fold_differential_seeded_properties() {
  local dir="$TMP_ROOT/fold-diff"
  mkdir -p "$dir"
  local -a kinds=(ship scout secondmate)
  local fmd_bin fmd_checked=0
  fmd_bin=$(fm_fmd_bin)

  prop_reset_seed 202
  local c=0 kind f meta n1 n2 step line
  local whole incr ref fmd_open fmd_last bash_last

  while [ "$c" -lt 12 ]; do
    kind=${kinds[$((c % 3))]}
    f="$dir/case-$c.status"
    meta="$dir/case-$c.meta"
    printf 'kind=%s\n' "$kind" > "$meta"
    : > "$f"

    prop_next 5; n1=$((3 + _PROP_RAND))
    prop_next 5; n2=$((3 + _PROP_RAND))

    # Chunk 1: populate initial history and prime incremental cursor.
    step=0
    while [ "$step" -lt "$n1" ]; do
      prop_gen_status_line line "$step"
      printf '%s\n' "$line" >> "$f"
      step=$((step + 1))
    done

    status_open_decisions_into whole "$f" "$kind"
    _fm_classify_chomp whole
    incr=$(status_open_decisions_incremental "$f")
    prop_ref_fold_file ref "$f" "$kind"
    [ "$whole" = "$ref" ] \
      || fail "case $c chunk1 ($kind): whole fold != oracle\nwhole=[$whole]\nref=[$ref]"
    [ "$incr" = "$whole" ] \
      || fail "case $c chunk1 ($kind): incremental != whole\nincr=[$incr]\nwhole=[$whole]"

    # Chunk 2: append more events and assert cursor-resumed incremental fold
    # stays identical to whole-file fold and oracle.
    while [ "$step" -lt $((n1 + n2)) ]; do
      prop_gen_status_line line "$step"
      printf '%s\n' "$line" >> "$f"
      step=$((step + 1))
    done

    status_open_decisions_into whole "$f" "$kind"
    _fm_classify_chomp whole
    incr=$(status_open_decisions_incremental "$f")
    prop_ref_fold_file ref "$f" "$kind"
    [ "$whole" = "$ref" ] \
      || fail "case $c chunk2 ($kind): whole fold != oracle\nwhole=[$whole]\nref=[$ref]"
    [ "$incr" = "$whole" ] \
      || fail "case $c chunk2 ($kind): incremental != whole\nincr=[$incr]\nwhole=[$whole]"

    if [ -n "$fmd_bin" ]; then
      fmd_open=$("$fmd_bin" open-decisions "$f" "$kind") \
        || fail "case $c: fmd open-decisions exited non-zero"
      [ "$fmd_open" = "$whole" ] \
        || fail "case $c ($kind): fmd open-decisions != bash\nfmd=[$fmd_open]\nbash=[$whole]"
      fmd_last=$("$fmd_bin" last-event "$f") \
        || fail "case $c: fmd last-event exited non-zero"
      bash_last=$(last_status_line "$f")
      [ "$fmd_last" = "$bash_last" ] \
        || fail "case $c ($kind): fmd last-event != bash last_status_line\nfmd=[$fmd_last]\nbash=[$bash_last]"
      fmd_checked=$((fmd_checked + 1))
    fi

    c=$((c + 1))
  done

  if [ -n "$fmd_bin" ]; then
    pass "bin/fm-classify-lib.sh whole, incremental, oracle, and fmd ($fmd_checked histories) agree across 12 seeded histories (24 snapshots; seed=$_PROP_SEED)"
  else
    pass "bin/fm-classify-lib.sh whole, incremental, and reference oracle agree across 12 seeded histories (24 snapshots; fmd binary absent; seed=$_PROP_SEED)"
  fi
}

# --- 4. Seeded brief-heading properties (bin/fm-brief-heading-lib.sh) -------

test_brief_heading_seeded_properties() {
  local dir="$TMP_ROOT/brief-props"
  mkdir -p "$dir"
  local -a fences=('```' '````' '~~~' '~~~~')
  local -a infos=('' 'markdown' 'bash' 'text')
  local -a indents=('' ' ' '  ' '   ')
  local -a targets=('## Goal' '## Scope' '## Done' '## Verification')

  prop_reset_seed 303
  local c=0 f fence info indent target other
  local pre_fence_text post_fence_text expected_body got_body stdin_body
  local decoy_only_heading inner_fence

  while [ "$c" -lt 16 ]; do
    f="$dir/brief-$c.md"
    prop_next "${#fences[@]}"; fence=${fences[$_PROP_RAND]}
    prop_next "${#infos[@]}"; info=${infos[$_PROP_RAND]}
    prop_next "${#indents[@]}"; indent=${indents[$_PROP_RAND]}
    prop_next "${#targets[@]}"; target=${targets[$_PROP_RAND]}
    other=${targets[$(( (_PROP_RAND + 1) % ${#targets[@]} ))]}
    decoy_only_heading="## DecoyOnly$c"

    # Build a shorter inner fence when outer fence has 4 chars to test nested
    # fence-length matching rules.
    inner_fence=''
    case "$fence" in
      '````') inner_fence='```' ;;
      '~~~~') inner_fence='~~~' ;;
    esac

    pre_fence_text="Lead line $c for $target."
    post_fence_text="Tail line $c after fence."

    expected_body="$pre_fence_text
${indent}${fence}${info}
# Task
${target}
${other}
${decoy_only_heading}"
    if [ -n "$inner_fence" ]; then
      expected_body="${expected_body}
${inner_fence}
# Fake Top Heading Inside Nested Fence"
    fi
    expected_body="${expected_body}
${indent}${fence}
### Nested Detail $c
${post_fence_text}"

    # Write brief with:
    #   - a leading fenced decoy containing fake # Task and target headings
    #   - the real # Task section with the real target heading + fenced decoys
    #     + nested ### subheading
    #   - a sibling ## section that must terminate target's body
    #   - a top-level # Appendix section that must terminate # Task
    {
      printf '# Preamble %s\n' "$c"
      printf '%s%s%s\n' "$indent" "$fence" "$info"
      printf '# Task\n%s\nFenced preamble decoy %s\n%s\n' "$target" "$c" "$decoy_only_heading"
      printf '%s%s\n' "$indent" "$fence"
      printf '# Task\n'
      printf '%s\n' "$target"
      printf '%s\n' "$expected_body"
      printf '%s\n' "$other"
      printf 'Sibling body %s\n' "$c"
      printf '# Appendix\n'
      printf '%s\n' "$decoy_only_heading"
      printf 'Outside task section %s\n' "$c"
    } > "$f"

    # Real headings present; fenced-only decoy inside # Task must NOT be present
    # in # Task (even though it appears outside # Task under # Appendix).
    fm_brief_heading_present "$f" "# Task" \
      || fail "brief $c: # Task not detected"
    if fm_brief_task_heading_present "$f" "$decoy_only_heading"; then
      fail "brief $c: fenced/out-of-task decoy '$decoy_only_heading' falsely detected under # Task"
    fi

    # Round-trip exact body under # Task and via direct heading lookup
    got_body=$(fm_brief_task_heading_body "$f" "$target")
    [ "$got_body" = "$expected_body" ] \
      || fail "brief $c: task heading body mismatch\ngot=[$got_body]\nwant=[$expected_body]"

    # Stdin (-) vs file parity and presence check on sampled cases
    if [ $((c % 4)) -eq 0 ]; then
      fm_brief_task_heading_present "$f" "$target" \
        || fail "brief $c: $target not detected under # Task"
      stdin_body=$(fm_brief_heading_parse - "$target" body < "$f")
      got_body=$(fm_brief_heading_body "$f" "$target")
      [ "$stdin_body" = "$got_body" ] \
        || fail "brief $c: stdin vs file mismatch for $target"
      [ "$got_body" = "$expected_body" ] \
        || fail "brief $c: direct heading body mismatch for $target"
    fi

    # Fenced-only brief (no unfenced # Task at all) must never report present.
    if [ $((c % 4)) -eq 0 ]; then
      {
        printf '%s%s%s\n' "$indent" "$fence" "$info"
        printf '# Task\n%s\nfenced only\n' "$target"
        printf '%s%s\n' "$indent" "$fence"
      } > "$dir/fenced-only-$c.md"
      if fm_brief_heading_present "$dir/fenced-only-$c.md" "# Task"; then
        fail "brief $c: fenced-only # Task falsely detected"
      fi
      if [ -n "$(fm_brief_heading_body "$dir/fenced-only-$c.md" "# Task")" ]; then
        fail "brief $c: fenced-only # Task returned non-empty body"
      fi
    fi

    c=$((c + 1))
  done

  pass "bin/fm-brief-heading-lib.sh satisfies fenced-code invariance, round-trip extraction, and stdin/file parity across 16 seeded briefs (seed=$_PROP_SEED)"
}

fm_test_run \
  test_ambient_env_scrub_strips_session_leaks_and_preserves_controls \
  test_classify_line_parser_seeded_properties \
  test_classify_fold_differential_seeded_properties \
  test_brief_heading_seeded_properties
