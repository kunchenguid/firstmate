#!/usr/bin/env bash
# tests/fm-fork-free-helpers.test.sh - the pure-bash stand-ins that the
# watcher, drain, and lock paths use instead of forking small external
# commands every cycle. Each case compares the helper with the command it
# replaces on the same input, under every available Bash (stock macOS
# /bin/bash 3.2 included) and under both the C and a UTF-8 locale, so an edge
# case where the two disagree fails here instead of drifting silently.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-fork-free-helpers)

# Every distinct Bash this host offers: the running one, stock /bin/bash, and
# whatever `bash` resolves to on PATH.
test_interpreters() {
  local seen='' candidate version
  for candidate in "${BASH:-bash}" /bin/bash "$(command -v bash 2>/dev/null || true)"; do
    [ -n "$candidate" ] && [ -x "$candidate" ] || continue
    # shellcheck disable=SC2016 # Expanded by the candidate interpreter.
    version=$("$candidate" -c 'printf "%s" "$BASH_VERSION"' 2>/dev/null) || continue
    case " $seen " in *" $version "*) continue ;; esac
    seen="$seen $version"
    printf '%s\n' "$candidate"
  done
}

test_locales() {
  printf '%s\n' C
  if locale -a 2>/dev/null | grep -qx 'C.UTF-8'; then
    printf '%s\n' C.UTF-8
  elif locale -a 2>/dev/null | grep -qx 'en_US.UTF-8'; then
    printf '%s\n' en_US.UTF-8
  fi
}

# Run <script> under every interpreter and locale; any output is a mismatch
# report and fails the case.
run_everywhere() {  # <label> <script> [args...]
  local label=$1 script=$2 interpreter loc out
  shift 2
  while IFS= read -r interpreter; do
    while IFS= read -r loc; do
      out=$(LC_ALL=$loc FM_STATE_OVERRIDE="$TMP_ROOT/state" "$interpreter" "$script" "$ROOT" "$@" 2>&1) \
        || fail "$label failed under $interpreter ($loc): $out"
      [ -z "$out" ] || fail "$label differs under $interpreter ($loc):"$'\n'"$out"
    done < <(test_locales)
  done < <(test_interpreters)
}

test_path_helpers_match_dirname_and_basename() {
  local script="$TMP_ROOT/paths.sh" cases="$TMP_ROOT/path-cases"
  # NUL-separated so paths may carry newlines.
  printf '%s\0' '' / // /// a a/ a// /a /a/ //a a/b a/b/ a//b //a//b/ . .. ./ ../x \
    'a b/c d' 'a/-x' $'a\n/b' $'a/b\n' $'x\n' $'a/b\n\n' $'a\n' $'\n' $'/\n' $'a/\n/' \
    'state/crew.status' '/abs/state/.seen-x' 'x.y.z/.status' '*/?' 'a/[b]' \
    $'caf\xc3\xa9/\xc3\xbc.status' $'\xff\xfe/\xc3.x' $'a/\xff/' > "$cases"
  cat > "$script" <<'SH'
. "$1/bin/fm-wake-lib.sh"
while IFS= read -r -d '' p; do
  fm_dirname_to got "$p"
  want=$(dirname -- "$p")
  [ "$got" = "$want" ] || printf 'dirname %q: helper %q, command %q\n' "$p" "$got" "$want"
  fm_basename_to got "$p"
  want=$(basename -- "$p")
  [ "$got" = "$want" ] || printf 'basename %q: helper %q, command %q\n' "$p" "$got" "$want"
done < "$2"
SH
  run_everywhere "path helpers" "$script" "$cases"
  pass "fm_dirname_to and fm_basename_to match dirname and basename on every edge case"
}

test_epoch_helper_matches_date_and_never_forks_more() {
  local script="$TMP_ROOT/epoch.sh" shim="$TMP_ROOT/epoch-shim" log="$TMP_ROOT/epoch-date.log"
  mkdir -p "$shim"
  cat > "$shim/date" <<SH
#!/bin/sh
printf 'date\n' >> "$log"
exec $(command -v date) "\$@"
SH
  chmod +x "$shim/date"
  # shellcheck disable=SC2016 # Expanded by the child shell.
  printf '%s\n' '. "$1/bin/fm-wake-lib.sh"' \
    'PATH="$2:$PATH"' \
    ': > "$3"' \
    'before=$(/bin/date +%s)' \
    'fm_epoch_seconds_to now' \
    'after=$(/bin/date +%s)' \
    'case "$now" in ""|*[!0-9]*) printf "not epoch seconds: %q\n" "$now" ;; esac' \
    '[ "$now" -ge "$before" ] && [ "$now" -le "$after" ] || printf "%s outside [%s, %s]\n" "$now" "$before" "$after"' \
    'forks=$(grep -c . "$3" || true)' \
    'if [ "${BASH_VERSINFO[0]}" -ge 5 ]; then' \
    '  [ "$forks" -eq 0 ] || printf "bash %s ran date %s times\n" "$BASH_VERSION" "$forks"' \
    'else' \
    '  [ "$forks" -eq 1 ] || printf "bash %s ran date %s times, not exactly once\n" "$BASH_VERSION" "$forks"' \
    'fi' > "$script"
  run_everywhere "epoch helper" "$script" "$shim" "$log"
  pass "fm_epoch_seconds_to reads the clock like date +%s and forks date at most as often"
}

# Bash before 5.3 serves printf's %(%s)T -1 from time(3), which lags the realtime
# clock (and so a file stamped a moment earlier) for up to a tick after each
# second boundary; the watcher then aged a just-written marker as 999999.
# Read just after three boundaries, where that lag shows; Bash without
# EPOCHREALTIME forks date, which reads the realtime clock itself.
test_epoch_helper_never_reads_behind_the_realtime_clock() {
  local script="$TMP_ROOT/epoch-boundary.sh"
  # shellcheck disable=SC2016 # Expanded by the child shell.
  printf '%s\n' '. "$1/bin/fm-wake-lib.sh"' \
    '[ -n "${EPOCHREALTIME:-}" ] || exit 0' \
    'for _ in 1 2 3; do' \
    '  start=${EPOCHREALTIME%%[!0-9]*}' \
    '  while :; do fine=$EPOCHREALTIME; [ "${fine%%[!0-9]*}" = "$start" ] || break; done' \
    '  fm_epoch_seconds_to now' \
    '  [ "$now" -ge "${fine%%[!0-9]*}" ] || printf "read %s just after the realtime clock reached %s\n" "$now" "$fine"' \
    'done' > "$script"
  run_everywhere "epoch boundary" "$script"
  pass "fm_epoch_seconds_to never reads a second earlier than the realtime clock"
}

# EPOCHREALTIME's decimal separator follows the locale: ".", ",", or the
# multibyte Arabic U+066B. A helper that strips only "." and "," left the
# separator and fraction in place, so every arithmetic use of it failed and
# supervision read as down. Check both a simulated separator (Bash ignores
# assignments to EPOCHREALTIME until it is unset) and a real locale that
# renders one, wherever the host has it installed.
test_epoch_helper_handles_locale_decimal_separators() {
  local script="$TMP_ROOT/epoch-locale.sh" loc out interpreter
  # shellcheck disable=SC2016 # Expanded by the child shell.
  printf '%s\n' '. "$1/bin/fm-wake-lib.sh"' \
    '[ "${BASH_VERSINFO[0]}" -ge 5 ] || exit 0' \
    'if [ "$2" = simulated ]; then' \
    '  unset EPOCHREALTIME' \
    '  for sep in . , "$(printf "\\331\\253")"; do' \
    '    EPOCHREALTIME="1796210564${sep}099754"' \
    '    fm_epoch_seconds_to now' \
    '    [ "$now" = 1796210564 ] || printf "separator %q gave %q\n" "$sep" "$now"' \
    '  done' \
    'else' \
    '  before=$(/bin/date +%s)' \
    '  fm_epoch_seconds_to now' \
    '  after=$(/bin/date +%s)' \
    '  case "$now" in ""|*[!0-9]*) printf "real clock %q gave non-integer %q\n" "$EPOCHREALTIME" "$now"; exit 0 ;; esac' \
    '  { [ "$now" -ge "$before" ] && [ "$now" -le "$after" ]; } || printf "real clock %q gave %q outside %s..%s\n" "$EPOCHREALTIME" "$now" "$before" "$after"' \
    'fi' > "$script"
  while IFS= read -r interpreter; do
    out=$(LC_ALL=C "$interpreter" "$script" "$ROOT" simulated 2>&1) \
      || fail "simulated locale separators failed under $interpreter: $out"
    [ -z "$out" ] || fail "simulated locale separators differ under $interpreter:"$'\n'"$out"
    for loc in ar_EG.UTF-8 ar_SA.UTF-8 de_DE.UTF-8 fr_FR.UTF-8; do
      # locale -a spells the codeset ".UTF-8" or ".utf8" depending on the host.
      locale -a 2>/dev/null | grep -qxiE "${loc%.UTF-8}\.utf-?8" || continue
      out=$(LC_ALL=$loc "$interpreter" "$script" "$ROOT" real 2>&1) \
        || fail "real $loc clock failed under $interpreter: $out"
      [ -z "$out" ] || fail "real $loc clock differs under $interpreter:"$'\n'"$out"
    done
  done < <(test_interpreters)
  pass "fm_epoch_seconds_to yields integer seconds for dot, comma, and Arabic decimal separators"
}

test_signal_seen_path_and_lock_abs_path_are_unchanged() {
  local script="$TMP_ROOT/seen.sh" dir="$TMP_ROOT/lockdir"
  mkdir -p "$dir/sub" "$TMP_ROOT/state"
  cat > "$script" <<'SH'
. "$1/bin/fm-wake-lib.sh"
state=$2
for f in "$state/crew.status" "$state/a.b.c.status" "state/x.status" ".status" \
  "$state/crew.turn-ended" "$state/dir/" "x" "a.b/" "/" "$state/q.status.bak"; do
  got=$(fm_wake_signal_seen_path "$state" "$f")
  case "$f" in
    *.status)
      task=$(basename "$f"); task=${task%.status}
      want=$(printf '%s/.seen-%s' "$state" "$(printf '%s.status' "$task" | tr '.' '_')")
      ;;
    *) want=$(printf '%s/.seen-%s' "$state" "$(basename "$f" | tr '.' '_')") ;;
  esac
  [ "$got" = "$want" ] || printf 'seen path %q: helper %q, commands %q\n' "$f" "$got" "$want"
done
cd "$3" || exit 1
for p in "$3/x.lock" "$3/sub/x.lock" "$3//sub//x.lock" "sub/x.lock" "x.lock" "sub/x.lock/" "./sub/../x.lock"; do
  got=$(fm_lock_abs_path "$p")
  want="$(cd "$(dirname "$p")" && pwd -P)/$(basename "$p")"
  [ "$got" = "$want" ] || printf 'lock path %q: helper %q, commands %q\n' "$p" "$got" "$want"
done
SH
  run_everywhere "seen and lock paths" "$script" "$TMP_ROOT/state" "$dir"
  pass "signal seen paths and absolute lock paths are byte-identical to the dirname/basename/tr forms"
}

test_recovery_marker_read_accepts_exactly_one_newline() {
  local script="$TMP_ROOT/marker.sh" cases="$TMP_ROOT/marker-cases"
  mkdir -p "$cases"
  printf 'pending:handling:g1\n' > "$cases/one"
  printf 'pending:handling:g1' > "$cases/unterminated"
  printf 'pending:handling:g1\npending:handling:g2\n' > "$cases/two"
  printf 'pending:handling:g1\ntrailing-partial' > "$cases/partial-second"
  : > "$cases/empty"
  printf '\n' > "$cases/blank"
  printf 'announced:downtime:g\0x\n' > "$cases/nul"
  printf 'acked:handling:g1\r\n' > "$cases/crlf"
  printf 'pending:handling:g1\n\n' > "$cases/blank-second"
  cat > "$script" <<'SH'
. "$1/bin/fm-wake-lib.sh"
for marker in "$2"/*; do
  # The replaced reference: one newline byte by wc -l, then the same token read.
  want=reject
  if [ "$(wc -l < "$marker" | tr -d '[:space:]')" = 1 ] && IFS= read -r line < "$marker"; then
    case "$line" in
      pending:handling:*|pending:downtime:*|announced:handling:*|announced:downtime:*|acked:handling:*|acked:downtime:*)
        case "${line##*:}" in ''|*[!A-Za-z0-9._-]*) ;; *) want="accept:$line" ;; esac ;;
    esac
  fi
  if fm_recovery_marker_read "$marker"; then got="accept:$FM_RECOVERY_MARKER_TOKEN"; else got=reject; fi
  [ "$got" = "$want" ] || printf 'marker %s: helper %q, reference %q\n' "${marker##*/}" "$got" "$want"
done
SH
  run_everywhere "recovery marker read" "$script" "$cases"
  pass "recovery marker reads accept exactly the one-line records wc -l accepted"
}

test_window_to_task_matches_the_meta_pipeline() {
  local script="$TMP_ROOT/window.sh" state="$TMP_ROOT/window-state"
  mkdir -p "$state"
  printf 'window=sess:w1\nbackend=tmux\n' > "$state/alpha.meta"
  printf 'window=old\nwindow=sess:w2\n' > "$state/beta.meta"
  printf 'terminal=term-3\nwindow=\n' > "$state/gamma.meta"
  printf 'window=a=b=c' > "$state/delta.meta"
  printf 'window=sess:w5\r\n' > "$state/eps.meta"
  printf ' window=sess:w6\nwindow= sess:w6 \n' > "$state/zeta.meta"
  printf 'terminal=t7\nterminal=\n' > "$state/eta.meta"
  mkdir -p "$state/dir.meta"
  printf 'window=sess:w9\n' > "$state/theta.meta"
  chmod 000 "$state/theta.meta"
  cat > "$script" <<'SH'
. "$1/bin/fm-classify-lib.sh"
state=$2
reference() {  # the replaced grep | tail -1 | cut -d= -f2- lookup
  local w=$1 meta mw mt t
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    mw=$(grep '^window=' "$meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
    mt=$(grep '^terminal=' "$meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
    [ "$mw" = "$w" ] || [ "$mt" = "$w" ] || continue
    t=$(basename "$meta"); printf '%s' "${t%.meta}"; return 0
  done
  t="${w##*:}"; t="${t#fm-}"; printf '%s' "$t"
}
for w in sess:w1 old sess:w2 term-3 '' a=b=c a sess:w5 $'sess:w5\r' ' sess:w6 ' sess:w6 t7 sess:w9 sess:fm-fallback-x unknown; do
  got=$(window_to_task "$w" "$state")
  want=$(reference "$w")
  [ "$got" = "$want" ] || printf 'window %q: helper %q, pipeline %q\n' "$w" "$got" "$want"
done
SH
  run_everywhere "window_to_task" "$script" "$state"
  chmod 600 "$state/theta.meta"
  pass "window_to_task resolves every recorded window exactly as the grep/tail/cut pipeline did"
}

test_pending_reply_get_matches_the_grep_pipeline() {
  local script="$TMP_ROOT/pending-get.sh" dir="$TMP_ROOT/pending-records"
  mkdir -p "$dir/dir.rec"
  printf 'phase=sent\nphase=delivered\nphase=resolved\n' > "$dir/last-wins"
  printf 'task_id=alpha\ntask_id=\n' > "$dir/empty-last"
  printf 'request_summary=a=b = c\n' > "$dir/equals"
  printf 'request_summary=  two  spaces \t\n' > "$dir/spaces"
  printf 'phase=sent\r\n' > "$dir/crlf"
  printf 'task_id=x\nphase=unterminated' > "$dir/unterminated"
  printf 'task_id_old=x\n task_id=y\nxtask_id=z\ntask_id:w\n' > "$dir/near-keys"
  # shellcheck disable=SC2016 # The value must stay unexpanded.
  printf 'request_summary=back\\slash *glob* $HOME `x`\n' > "$dir/literal"
  printf 'request_summary=caf\303\251 caf\351\n' > "$dir/non-utf8"
  printf 'phase=sent\n\n\nphase=\n' > "$dir/blank-lines"
  : > "$dir/empty"
  printf 'phase=sent\n' > "$dir/unreadable"
  chmod 000 "$dir/unreadable"
  cat > "$script" <<'SH'
set -eu
. "$1/bin/fm-pending-reply-lib.sh"
# The replaced pipeline, always under the C locale: under a UTF-8 locale GNU
# grep suppresses a matching line holding invalid UTF-8, so that read came back
# empty while the C locale and the in-shell read return the bytes.
reference() {
  [ -f "$1" ] || return 0
  LC_ALL=C grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2- || true
}
for rec in "$2"/* "$2/missing"; do
  for key in phase task_id request_summary; do
    got=$(fm_pending_reply_get "$rec" "$key"; printf x)
    want=$(reference "$rec" "$key"; printf x)
    [ "$got" = "$want" ] || printf '%s %s: helper %q, pipeline %q\n' "${rec##*/}" "$key" "$got" "$want"
  done
done
expect() {
  got=$(fm_pending_reply_get "$2/$3" "$4")
  [ "$got" = "$1" ] || printf '%s %s: got %q, want %q\n' "$3" "$4" "$got" "$1"
}
rec=$2
expect resolved "$rec" last-wins phase
expect '' "$rec" empty-last task_id
expect 'a=b = c' "$rec" equals request_summary
expect $'  two  spaces \t' "$rec" spaces request_summary
expect $'sent\r' "$rec" crlf phase
expect unterminated "$rec" unterminated phase
expect '' "$rec" near-keys task_id
expect $'caf\303\251 caf\351' "$rec" non-utf8 request_summary
SH
  run_everywhere "fm_pending_reply_get" "$script" "$dir"
  chmod 600 "$dir/unreadable"
  pass "fm_pending_reply_get returns the same bytes as the grep | tail -1 | cut pipeline for every record shape"
}

test_classify_stat_helpers_read_the_kernel_name_once() {
  local script="$TMP_ROOT/uname.sh" shim="$TMP_ROOT/uname-shim" log="$TMP_ROOT/uname.log" file="$TMP_ROOT/sized"
  mkdir -p "$shim"
  cat > "$shim/uname" <<SH
#!/bin/sh
printf 'uname\n' >> "$log"
exec $(command -v uname) "\$@"
SH
  chmod +x "$shim/uname"
  printf 'caf\303\251 bytes\n' > "$file"
  cat > "$script" <<'SH'
PATH="$2:$PATH"
: > "$3"
. "$1/bin/fm-classify-lib.sh"
for _ in 1 2 3 4 5; do
  size=$(_fm_status_file_size "$4")
  [ "$size" = "$(LC_ALL=C wc -c < "$4" | tr -d ' ')" ] || printf 'size %q\n' "$size"
  mtime=$(_fm_status_file_mtime "$4")
  case "$mtime" in ''|*[!0-9]*) printf 'mtime %q\n' "$mtime" ;; esac
  _fm_open_decisions_file_ident "$4" >/dev/null || printf 'identity unreadable\n'
done
calls=$(grep -c . "$3" || true)
[ "$calls" -eq 1 ] || printf 'uname ran %s times for 15 stat reads\n' "$calls"
SH
  run_everywhere "classify stat helpers" "$script" "$shim" "$log" "$file"
  pass "classify stat helpers resolve the kernel name once per process"
}

test_status_identity_and_size_read_with_one_stat() {
  local script="$TMP_ROOT/ident-size.sh" shim="$TMP_ROOT/stat-shim" log="$TMP_ROOT/stat.log" file="$TMP_ROOT/ident-sized"
  local weak_shim="$TMP_ROOT/stat-weak-shim"
  mkdir -p "$shim" "$weak_shim"
  cat > "$shim/stat" <<SH
#!/bin/sh
printf 'stat\n' >> "$log"
exec $(command -v stat) "\$@"
SH
  chmod +x "$shim/stat"

  # Reports birth epoch 0 in the third tab field, as a filesystem without birth times does.
  cat > "$weak_shim/stat" <<SH
#!/bin/sh
$(command -v stat) "\$@" | awk -F '\t' -v OFS='\t' 'NF >= 3 { \$3 = 0 } 1'
SH
  chmod +x "$weak_shim/stat"
  printf 'caf\303\251 bytes\n' > "$file"
  cat > "$script" <<'SH'
PATH="$2:$PATH"
. "$1/bin/fm-classify-lib.sh"
ident=$(_fm_open_decisions_file_ident "$4") || printf 'identity unreadable\n'
size=$(_fm_status_file_size "$4")
case "$ident" in strong:*:*:*|weak:*:*) ;; *) printf 'identity %q\n' "$ident" ;; esac
: > "$3"
_fm_status_read_ident_size "$4" || printf 'paired read failed\n'
[ "$_FM_STAT_IDENTITY" = "$ident" ] || printf 'paired identity %q, single %q\n' "$_FM_STAT_IDENTITY" "$ident"
[ "$_FM_STAT_SIZE" = "$size" ] || printf 'paired size %q, single %q\n' "$_FM_STAT_SIZE" "$size"
if [ "$(uname -s)" != Darwin ]; then
  calls=$(grep -c . "$3" || true)
  [ "$calls" -eq 1 ] || printf 'paired read ran stat %s times\n' "$calls"
fi
_fm_status_read_ident_size "$4.missing" && printf 'missing file read succeeded\n'
FM_STATUS_IDENTITY_READER=echo FM_STATUS_SIZE_READER=echo _fm_status_read_ident_size "$4" \
  || printf 'injected read failed\n'
[ "$_FM_STAT_IDENTITY:$_FM_STAT_SIZE" = "$4:$4" ] || printf 'injected readers ignored\n'
if [ "$(uname -s)" != Darwin ]; then
  want="weak:$(stat -c '%d:%i' "$4")"
  PATH="$5:$PATH"
  ident=$(_fm_open_decisions_file_ident "$4") || printf 'weak identity unreadable\n'
  [ "$ident" = "$want" ] || printf 'weak identity %q, want %q\n' "$ident" "$want"
  _fm_status_read_ident_size "$4" || printf 'weak paired read failed\n'
  [ "$_FM_STAT_IDENTITY" = "$want" ] || printf 'weak paired identity %q, want %q\n' "$_FM_STAT_IDENTITY" "$want"
  [ "$_FM_STAT_SIZE" = "$size" ] || printf 'weak paired size %q, want %q\n' "$_FM_STAT_SIZE" "$size"
fi
SH
  run_everywhere "status identity and size read" "$script" "$shim" "$log" "$file" "$weak_shim"
  pass "status identity and size come from one stat read and match the single helpers"
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
else
  fm_test_run \
    test_path_helpers_match_dirname_and_basename \
    test_epoch_helper_matches_date_and_never_forks_more \
    test_epoch_helper_never_reads_behind_the_realtime_clock \
    test_epoch_helper_handles_locale_decimal_separators \
    test_signal_seen_path_and_lock_abs_path_are_unchanged \
    test_recovery_marker_read_accepts_exactly_one_newline \
    test_window_to_task_matches_the_meta_pipeline \
    test_pending_reply_get_matches_the_grep_pipeline \
    test_classify_stat_helpers_read_the_kernel_name_once \
    test_status_identity_and_size_read_with_one_stat
fi
