#!/usr/bin/env bash
# bin/backends/tmux.sh - the tmux session-provider adapter.
#
# Reference backend (AGENTS.md section 8; data/fm-backend-design-d7). P1 moves
# the tmux command sequences that fm-send.sh, fm-peek.sh, fm-watch.sh,
# fm-spawn.sh, and fm-teardown.sh already ran inline into named functions
# here, running the EXACT same commands in the EXACT same order, so the
# default (tmux, `backend=` absent) path stays byte-identical. Sourced only
# through bin/fm-backend.sh's fm_backend_source, never directly.
#
# Worktree acquisition (running `treehouse get` inside the pane, and polling
# its cwd) is unchanged by this extraction: P1 scopes only the session
# provider, not the worktree provider, so fm-spawn.sh still drives that part
# inline with these same send/current-path primitives.
#
# The verified composer/busy-detection and verify-and-retry-submit primitives
# already live in bin/fm-tmux-lib.sh, shared with the away-mode daemon
# (bin/fm-supervise-daemon.sh); this adapter sources that file and re-exports
# its submit core under the backend's naming convention rather than
# duplicating it, so the two consumers cannot drift apart.
# shellcheck source=bin/fm-tmux-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-tmux-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-agent-process-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-agent-process-lib.sh"
# shellcheck source=bin/fm-env-scrub.sh
. "$FM_BACKEND_LIB_DIR/fm-env-scrub.sh"
# shellcheck source=bin/fm-timeout-lib.sh
command -v fm_run_timed_cmd >/dev/null 2>&1 || . "$FM_BACKEND_LIB_DIR/fm-timeout-lib.sh"

# Run <cmd> under the remaining relaunch wait. A zero remaining bound is a
# refusal, never `timeout 0`, which would disable the deadline.
fm_backend_tmux_run() {  # <deadline> <cmd...>
  local left=$(($1 - SECONDS))
  shift
  [ "$left" -gt 0 ] || return 1
  fm_run_timed_cmd "$left" "$@"
}

# fm_backend_tmux_resolve_bare_selector: the live-window-listing fallback for a
# selector that is neither an explicit target nor a task selector routed
# through meta - an ad hoc window name with no recorded task. Mirrors the
# `tmux list-windows -a ... | grep` pipeline that used to live inline in
# fm-send.sh's and fm-peek.sh's own (until now duplicated) resolve().
fm_backend_tmux_resolve_bare_selector() {  # <name>
  local name=$1
  tmux list-windows -a -F '#{session_name}:#{window_name}' | grep -m1 ":$name\$" \
    || { echo "error: no window named $name" >&2; return 1; }
}

# fm_backend_tmux_capture: bounded plain-text pane capture. Mirrors
# fm-peek.sh's and fm-watch.sh's `tmux capture-pane -p -t "$T" -S -"$N"`.
fm_backend_tmux_capture() {  # <target> <lines>
  tmux capture-pane -p -t "$1" -S -"$2"
}

# fm_backend_tmux_visible_capture: the visible viewport only. `-S -0` starts at
# the first line of the pane rather than in its history, so nothing scrolled out
# of view can appear in the result - the guarantee a trust-dialog predicate
# needs, which the scrollback-bounded capture above cannot give.
fm_backend_tmux_visible_capture() {  # <target>
  tmux capture-pane -p -t "$1" -S -0
}

# fm_backend_tmux_send_key: one named key. Tmux can prefix-match a gone target
# to a live neighbor, so require exact membership before sending the key.
fm_backend_tmux_send_key() {  # <target> <key>
  fm_backend_tmux_target_exists "$1" || return 1
  tmux send-keys -t "$1" "$2"
}

# fm_backend_tmux_send_text_submit: type <text> into <target> once, then
# submit with Enter, retried (Enter only, never retyped) until the composer
# clears. Re-exports fm_tmux_submit_core (bin/fm-tmux-lib.sh) verbatim; see
# that file for the composer-verification contract and echoed verdicts.
fm_backend_tmux_send_text_submit() {  # <target> <text> <retries> <enter-sleep> <settle>
  fm_tmux_submit_core "$@"
}

# fm_backend_tmux_own_session: print the name of the tmux session this process
# was started in. An untargeted display-message picks the most recently used
# member of a session group, and so does a pane target, so an external client
# attached through a grouped session (`new-session -t <session>`) would be
# named instead. The third field of $TMUX is the id of the session the pane was
# created in, which stays unambiguous across the group; fall back to the
# untargeted lookup when it is absent, malformed, or stale (tmux answers a
# killed session's id with empty output and exit 0).
fm_backend_tmux_own_session() {
  local sid=${TMUX##*,} name=
  case "$sid" in
  ''|*[!0-9]*) ;;
  *) name=$(tmux display-message -p -t "\$$sid" '#S' 2>/dev/null) ;;
  esac
  if [ -n "$name" ]; then
    printf '%s\n' "$name"
  else
    tmux display-message -p '#S'
  fi
}

# fm_backend_tmux_container_ensure: reuse the current tmux session when
# firstmate itself runs inside tmux, else ensure a dedicated detached
# "firstmate" session exists. Mirrors fm-spawn.sh's container-ensure block;
# prints the resolved session name.
fm_backend_tmux_container_ensure() {
  if [ -n "${TMUX:-}" ]; then
    fm_backend_tmux_own_session
  else
    tmux has-session -t firstmate 2>/dev/null || (
      fm_env_scrub
      tmux new-session -d -s firstmate
    )
    printf 'firstmate'
  fi
}

# fm_backend_tmux_canonical_socket <path>: <path> with its directory resolved
# through `pwd -P` (its parent when the directory does not exist yet), so one
# server's socket compares equal however it was reached (/tmp vs /private/tmp).
fm_backend_tmux_canonical_socket() {  # <socket-path>
  local sock=$1 dir parent
  dir=${sock%/*}
  if parent=$(cd "$dir" 2>/dev/null && pwd -P); then
    printf '%s/%s\n' "$parent" "${sock##*/}"
  elif parent=$(cd "${dir%/*}" 2>/dev/null && pwd -P); then
    printf '%s/%s/%s\n' "$parent" "${dir##*/}" "${sock##*/}"
  else
    printf '%s\n' "$sock"
  fi
}

# fm_backend_tmux_addressed_socket: the socket a bare `tmux` in this process
# resolves to - the first field of $TMUX when set, else
# ${TMUX_TMPDIR:-/tmp}/tmux-<uid>/default (tmux's own order; -S and -L are
# never implicit) - canonicalized.
fm_backend_tmux_addressed_socket() {
  if [ -n "${TMUX:-}" ]; then
    fm_backend_tmux_canonical_socket "${TMUX%%,*}"
  else
    fm_backend_tmux_canonical_socket "${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)/default"
  fi
}

# fm_backend_tmux_server_identity: "<socket>\t<server-pid>\t<server-identity>"
# for the server this process addresses, as the server itself reports its
# socket; fails when no server answers or the answer is not a server's.
fm_backend_tmux_server_identity() {
  local out sock pid identity
  out=$(tmux display-message -p '#{socket_path}	#{pid}' 2>/dev/null) || return 1
  sock=${out%%	*}
  pid=${out#*	}
  case "$sock" in /*) ;; *) return 1 ;; esac
  case "$pid" in '' | *[!0-9]*) return 1 ;; esac
  identity=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  [ -n "$identity" ] || return 1
  printf '%s\t%s\t%s\n' "$(fm_backend_tmux_canonical_socket "$sock")" "$pid" "$(printf '%s' "$identity" | tr '\t\n' '  ')"
}

# fm_backend_tmux_create_task: create the task's window in <proj-abs>,
# refusing an existing <window-name> in <session>. Mirrors fm-spawn.sh's
# duplicate-check-then-new-window sequence, including the exact error text
# (session:window, matching how fm-spawn.sh composed its own $T). Prints the
# created window's stable window id on stdout for the caller to target.
#
# Robustness (fm-spawn tmux window handling under a non-default captain config):
#   - Capture a STABLE window id with -P -F '#{window_id}', and let tmux append
#     at the next free index by targeting the session with a trailing colon
#     ("$ses:"), so a non-default base-index (e.g. base-index 1) cannot collide.
#   - PIN the window name by disabling automatic-rename and allow-rename on the
#     new window: the captain's tmux may rename the window away from fm-<id> once
#     treehouse cd's into the worktree, which would break name-based targeting.
# The returned window id lets callers target the window even if its name is ever
# lost, so worktree discovery cannot fall back to the active client's window.
fm_backend_tmux_create_task() {  # <session> <window-name> <proj-abs> -> prints window id
  local ses=$1 wname=$2 proj_abs=$3 wid
  if tmux list-windows -t "$ses" -F '#{window_name}' | grep -qx "$wname"; then
    echo "error: window $ses:$wname already exists" >&2
    return 1
  fi
  wid=$(tmux new-window -dP -F '#{window_id}' -t "$ses:" -n "$wname" -c "$proj_abs") || return 1
  tmux set-window-option -t "$wid" automatic-rename off 2>/dev/null || true
  tmux set-window-option -t "$wid" allow-rename off 2>/dev/null || true
  printf '%s\n' "$wid"
}

# fm_backend_tmux_current_path: the live pane's current working directory, or
# empty on any tmux error. Mirrors fm-spawn.sh's worktree-discovery poll:
# `tmux display-message -p -t "$T" '#{pane_current_path}'`.
fm_backend_tmux_current_path() {  # <target>
  tmux display-message -p -t "$1" '#{pane_current_path}' 2>/dev/null
}

# fm_backend_tmux_send_text_line: send one line of TEXT then Enter, with no
# composer verification - used for the fixed spawn-time commands
# (`treehouse get`, the GOTMPDIR export) that already ran this exact sequence
# inline in fm-spawn.sh. Mirrors `tmux send-keys -t "$T" "<text>" Enter`.
fm_backend_tmux_send_text_line() {  # <target> <text>
  tmux send-keys -t "$1" "$2" Enter
}

# fm_backend_tmux_send_literal: send TEXT as literal bytes with no
# submission - the caller sends Enter separately (fm-spawn.sh's launch-command
# send pauses between the literal send and Enter for the harness to settle).
# Mirrors `tmux send-keys -t "$T" -l "<text>"`.
fm_backend_tmux_send_literal() {  # <target> <text>
  tmux send-keys -t "$1" -l "$2"
}

# The shell must own the pane tty's foreground process group. Both readings
# name live process identities, even when a child has the same executable.
fm_backend_tmux_shell_is_foreground() {  # <pane-pid> <shell-pid> [deadline]
  local deadline=${3:-$((SECONDS + 10))}
  local shell_pgid foreground_pgid ancestors ancestor members member member_stat permitted shell_live=0
  shell_pgid=$(fm_backend_tmux_run "$deadline" ps -p "$2" -o pgid=) || return 1
  foreground_pgid=$(fm_backend_tmux_run "$deadline" ps -p "$1" -o tpgid=) || return 1
  shell_pgid=${shell_pgid//[[:space:]]/}
  foreground_pgid=${foreground_pgid//[[:space:]]/}
  case "$shell_pgid:$foreground_pgid" in *[!0-9:]*|:*|*:|0:*|*:0) return 1 ;; esac
  [ "$shell_pgid" = "$foreground_pgid" ] || return 1
  # With job control disabled, another live process can share the shell's
  # foreground group. Only the shell and its ancestor wrappers may be there.
  ancestors=$2
  ancestor=$2
  while [ "$ancestor" != "$1" ]; do
    ancestor=$(fm_backend_tmux_run "$deadline" ps -p "$ancestor" -o ppid=) || return 1
    ancestor=${ancestor//[[:space:]]/}
    case "$ancestor" in ''|*[!0-9]*|0|1) return 1 ;; esac
    ancestors="$ancestors $ancestor"
  done
  members=$(fm_backend_tmux_run "$deadline" pgrep -g "$foreground_pgid") || return 1
  for member in $members; do
    member_stat=$(fm_backend_tmux_run "$deadline" ps -p "$member" -o stat=) || return 1
    member_stat=${member_stat//[[:space:]]/}
    if [ "$member" = "$2" ]; then
      case "$member_stat" in ''|Z*) return 1 ;; esac
      shell_live=1
      continue
    fi
    case "$member_stat" in Z*) continue ;; esac
    permitted=0
    for ancestor in $ancestors; do
      [ "$member" != "$ancestor" ] || { permitted=1; break; }
    done
    [ "$permitted" = 1 ] || return 1
  done
  [ "$shell_live" = 1 ] || return 1
  return 0
}

fm_backend_tmux_wait_for_foreground() {  # <pane-pid> <shell-pid> <deadline>
  while [ "$SECONDS" -lt "$3" ]; do
    if fm_backend_tmux_shell_is_foreground "$1" "$2" "$3"; then
      sleep 0.1
      fm_backend_tmux_shell_is_foreground "$1" "$2" "$3" &&
        [ "$SECONDS" -lt "$3" ] && return 0
      continue
    fi
    sleep 0.1
  done
  return 1
}

# Return 0 for an interactive shell, 1 for a known wrapper, 2 when a known
# shell's flattened argv is ambiguous, and 3 when the process is not a shell.
# Ambiguity must never license a child shell. A non-shell sibling must not
# stop the walk to a real shell child.
fm_backend_tmux_interactive_shell() {  # <pid> [deadline]
  local deadline=${2:-$((SECONDS + 10))} comm args arg i stdin_mode=0
  local -a argv
  comm=$(fm_backend_tmux_run "$deadline" ps -p "$1" -o comm= 2>/dev/null) || return 2
  comm=${comm##*/}
  comm=${comm#-}
  case "$comm" in
    sh|bash|zsh|fish|ksh|dash|csh|tcsh) ;;
    reattach-to-user-namespace|reattach-to-use) return 1 ;;
    *) return 3 ;;
  esac
  args=$(fm_backend_tmux_run "$deadline" ps -ww -p "$1" -o args= 2>/dev/null) || return 2
  read -r -a argv <<< "$args"
  [ "${#argv[@]}" -gt 0 ] || return 2
  arg=${argv[0]##*/}
  arg=${arg#-}
  [ "$arg" = "$comm" ] || return 2
  for ((i = 1; i < ${#argv[@]}; i++)); do
    arg=${argv[i]}
    case "$arg" in
      --rcfile|-o|-O) return 2 ;;
      --norc|--no-rcs|--noprofile|--login|--posix) ;;
      --command|--command=*) return 1 ;;
      --*) return 2 ;;
      -) return 2 ;;
      -*)
        case "${arg#-}" in
          *c*) return 1 ;;
          *[!ilefxs]*) return 2 ;;
          *s*) case "${arg#-}" in *i*) stdin_mode=1 ;; *) return 2 ;; esac ;;
        esac ;;
      +*) return 2 ;;
      *) [ "$stdin_mode" = 0 ] || return 2; return 1 ;;
    esac
  done
  return 0
}

# Return 0 when <text> contains any byte outside printable ASCII (0x20-0x7E).
# Runs in a subshell so Bash 3.2 process locale state can never leak.
fm_backend_tmux_has_non_ascii() {  # <text>
  (
    # shellcheck disable=SC2030 # Intentional subshell isolation for LC_ALL=C.
    LC_ALL=C
    case "$1" in
      *[!\ -~]*) exit 0 ;;
      *) exit 1 ;;
    esac
  )
}

# Return 0 when <token> resolves as a shell builtin or executable command.
fm_backend_tmux_is_command_token() {  # <token>
  local tok=$1
  case "$tok" in
    ''|*[/@~:\[\(]*) return 1 ;;
  esac
  PATH="$PATH:/sbin:/usr/sbin" command -v "$tok" >/dev/null 2>&1
}

# Return 0 when <token> has no parentheses or only safe prompt shapes:
#   - (git|hg|svn):(branch) with branch [A-Za-z0-9._/-]+ (no zsh 'e.'/'e/' glob qual)
#   - (tag) when allow_bare_tag=1 (e.g. leading '(venv)') with tag [A-Za-z0-9._-]+
# Rejects zsh glob qualifiers ('.(e:reboot:)', 'git:(e.reboot.)', '~(+reboot)') and subshells.
fm_backend_tmux_safe_paren_token() {  # <token> <allow_bare_tag:0|1>
  local tok=$1 allow_tag=${2:-0} head inner
  case "$tok" in
    *'('*|*')'*) ;;
    *) return 0 ;;
  esac
  case "$tok" in
    *':('*')')
      head=${tok%%':('*}
      inner=${tok#*':('}
      inner=${inner%')'}
      case "$head" in git|hg|svn) ;; *) return 1 ;; esac
      case "$inner" in ''|*[!A-Za-z0-9._/-]*|e[./_-]*) return 1 ;; esac
      return 0
      ;;
    '('*')')
      [ "$allow_tag" -eq 1 ] || return 1
      inner=${tok#'('}
      inner=${inner%')'}
      case "$inner" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
      return 0
      ;;
    *) return 1 ;;
  esac
}

# Pure-Bash fallback to split a single terminal row at display column <cx>.
# When the caller runs under a non-UTF-8 locale, performs the slice inside a
# subshell with a UTF-8 LC_CTYPE so Bash 3.2 libc locale state can never leak
# into the parent shell.
fm_backend_tmux_split_row_bash() {  # <row_line> <cursor_x>
  local line=$1 cx=$2 trimmed lead rbody sub_out sub_rest
  # shellcheck disable=SC2031 # Caller's LC_ALL is intentionally isolated from subshells.
  case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
    *[Uu][Tt][Ff]*8*)
      trimmed=${line%"${line##*[![:space:]]}"}
      _FM_ROW_TRIMMED_W=${#trimmed}
      if [ -z "$cx" ] || [ "$cx" -ge "${#line}" ]; then
        _FM_ROW_LEFT=$line
        _FM_ROW_RIGHT=''
        _FM_ROW_GAP_W=0
        _FM_ROW_RPROMPT_W=0
      else
        _FM_ROW_LEFT=${line:0:cx}
        _FM_ROW_RIGHT=${line:cx}
        lead=${_FM_ROW_RIGHT%%[![:space:]]*}
        rbody=${_FM_ROW_RIGHT#"$lead"}
        rbody=${rbody%"${rbody##*[![:space:]]}"}
        _FM_ROW_GAP_W=${#lead}
        _FM_ROW_RPROMPT_W=${#rbody}
      fi
      ;;
    *)
      sub_out=$(
        # shellcheck disable=SC2030 # Subshell-isolated locale switch for UTF-8 char length.
        LC_ALL=''
        if [ "$(uname -s 2>/dev/null || true)" = Darwin ]; then
          LC_CTYPE=UTF-8
        else
          LC_CTYPE=C.UTF-8
        fi
        export LC_ALL LC_CTYPE
        trimmed=${line%"${line##*[![:space:]]}"}
        tw=${#trimmed}
        if [ -z "$cx" ] || [ "$cx" -ge "${#line}" ]; then
          left=$line
          right=''
          gw=0
          rw=0
        else
          left=${line:0:cx}
          right=${line:cx}
          lead=${right%%[![:space:]]*}
          rbody=${right#"$lead"}
          rbody=${rbody%"${rbody##*[![:space:]]}"}
          gw=${#lead}
          rw=${#rbody}
        fi
        printf '%d\n%d\n%d\n%s\n%s\n.' "$tw" "$gw" "$rw" "$left" "$right"
      ) 2>/dev/null
      sub_out=${sub_out%.}
      _FM_ROW_TRIMMED_W=${sub_out%%$'\n'*}
      sub_rest=${sub_out#*$'\n'}
      _FM_ROW_GAP_W=${sub_rest%%$'\n'*}
      sub_rest=${sub_rest#*$'\n'}
      _FM_ROW_RPROMPT_W=${sub_rest%%$'\n'*}
      sub_rest=${sub_rest#*$'\n'}
      _FM_ROW_LEFT=${sub_rest%%$'\n'*}
      _FM_ROW_RIGHT=${sub_rest#*$'\n'}
      _FM_ROW_RIGHT=${_FM_ROW_RIGHT%$'\n'}
      ;;
  esac
}

# Inspect the active prompt row without typing into the pane.
# Return 0 when the cursor sits at a clean recognized prompt (allowing an
# optional right-aligned zsh RPROMPT after a wide whitespace gap at the right
# margin), 1 on a tmux/deadline error, 2 on leftover/unsafe typed input, and
# 3 when the pane has not yet settled to a prompt (blank/rc loading/mid-update).
fm_backend_tmux_wait_only_prompt_clean() {  # <target> <deadline> [py_bin] [allow_rprompt] [user_name] [host_short]
  local target=$1 deadline=$2 py_bin=${3:-} allow_rprompt=${4:-0} user_name=${5:-} host_short=${6:-}
  local cursor_y cursor_y_after cursor_x pane_width pane_height row_line joined joined_line next_joined next_first below
  local row_left row_right row_trimmed_width gap_w rprompt_w prefix_rows left_of_cursor
  local py_out py_rest rprompt_body rprompt_first delim prefix best_delim best_prefix leftover
  local trimmed_prefix first_tok tok_idx tok prev_tok last_idx exp_path pane_cwd pane_cwd_base allow_tag

  cursor_y=$(fm_backend_tmux_run "$deadline" tmux display-message -p -t "$target" '#{cursor_y}') || return 1
  case "$cursor_y" in ''|*[!0-9]*) return 1 ;; esac

  row_line=$({ fm_backend_tmux_run "$deadline" tmux capture-pane -p -J -t "$target" -S "$cursor_y" -E "$cursor_y" || exit 1; printf '.'; }) || return 1
  row_line=${row_line%.}
  row_line=${row_line%$'\n'}
  row_line=${row_line//$'\n'/}

  if [ "$cursor_y" -gt 0 ]; then
    joined=$({ fm_backend_tmux_run "$deadline" tmux capture-pane -p -J -t "$target" -S 0 -E "$cursor_y" || exit 1; printf '.'; }) || return 1
    joined=${joined%.}
    joined=${joined%$'\n'}
    joined_line=${joined##*$'\n'}
  else
    joined_line=$row_line
  fi

  # Refuse if the cursor row soft-wraps onto cursor_y + 1 (e.g. a multi-line
  # buffered command after C-a that fills row cursor_y to the right margin).
  next_joined=$({ fm_backend_tmux_run "$deadline" tmux capture-pane -p -J -t "$target" -S "$cursor_y" -E "$((cursor_y + 1))" || exit 1; printf '.'; }) || return 1
  next_joined=${next_joined%.}
  next_joined=${next_joined%$'\n'}
  next_first=${next_joined%%$'\n'*}
  [ "$next_first" = "$row_line" ] || return 2

  # Refuse if any row below the cursor is non-blank (e.g. a multi-line editor
  # buffer containing hard newlines below the cursor row).
  pane_height=$(fm_backend_tmux_run "$deadline" tmux display-message -p -t "$target" '#{pane_height}') || pane_height=''
  [ "$SECONDS" -lt "$deadline" ] || return 1
  case "$pane_height" in
    ''|*[!0-9]*) ;;
    *)
      if [ "$((cursor_y + 1))" -lt "$pane_height" ]; then
        below=$(fm_backend_tmux_run "$deadline" tmux capture-pane -p -t "$target" -S "$((cursor_y + 1))" -E "$((pane_height - 1))") || return 1
        case "$below" in
          *[![:space:]]*) return 2 ;;
        esac
      fi
      ;;
  esac

  case "$joined_line" in
    *[![:space:]]*) ;;
    *) return 3 ;;
  esac

  cursor_x=$(fm_backend_tmux_run "$deadline" tmux display-message -p -t "$target" '#{cursor_x}') || cursor_x=
  [ "$SECONDS" -lt "$deadline" ] || return 1
  case "$cursor_x" in ''|*[!0-9]*) cursor_x= ;; esac

  # Re-read cursor_y after the captures to reject torn reads while the pane is scrolling.
  cursor_y_after=$(fm_backend_tmux_run "$deadline" tmux display-message -p -t "$target" '#{cursor_y}') || return 1
  [ "$cursor_y_after" = "$cursor_y" ] || return 3

  if [ -n "$py_bin" ] && fm_backend_tmux_has_non_ascii "$row_line"; then
    if py_out=$({ (cd / && fm_backend_tmux_run "$deadline" "$py_bin" -I -c '
import sys, unicodedata
def char_widths(s):
    widths = []
    zwj = False
    for ch in s:
        cp = ord(ch)
        if ch == "\u200d":
            widths.append(0)
            zwj = True
            continue
        if ch == "\ufe0f":
            if widths and widths[-1] == 1:
                widths[-1] = 2
            widths.append(0)
            continue
        cat = unicodedata.category(ch)
        if cat in ("Mn", "Me", "Cf", "Cc"):
            widths.append(0)
            continue
        if ch == "\t":
            w = 1
        elif 0x1F300 <= cp <= 0x1FAFF or unicodedata.east_asian_width(ch) in ("W", "F"):
            w = 2
        else:
            w = 1
        if zwj:
            widths.append(0)
            zwj = False
            continue
        widths.append(w)
    return widths
line, cx_arg = sys.argv[1], sys.argv[2]
ws = char_widths(line)
trimmed = line.rstrip(" \t")
trimmed_w = sum(ws[:len(trimmed)])
if not cx_arg:
    left, right, gap_w, rprompt_w = line, "", 0, 0
else:
    cx = int(cx_arg)
    col = 0
    idx = len(line)
    for i, w in enumerate(ws):
        if col >= cx and w > 0:
            idx = i
            break
        col += w
        if col > cx:
            idx = i
            break
    left, right = line[:idx], line[idx:]
    r_strip_l = right.lstrip(" \t")
    lead_n = len(right) - len(r_strip_l)
    r_body = r_strip_l.rstrip(" \t")
    gap_w = sum(ws[idx:idx + lead_n])
    rprompt_w = sum(ws[idx + lead_n:idx + lead_n + len(r_body)])
sys.stdout.write("%d\n%d\n%d\n%s\n%s\n" % (trimmed_w, gap_w, rprompt_w, left, right))
' "$row_line" "$cursor_x") || exit 1; printf '.'; }); then
      py_out=${py_out%.}
      row_trimmed_width=${py_out%%$'\n'*}
      py_rest=${py_out#*$'\n'}
      gap_w=${py_rest%%$'\n'*}
      py_rest=${py_rest#*$'\n'}
      rprompt_w=${py_rest%%$'\n'*}
      py_rest=${py_rest#*$'\n'}
      row_left=${py_rest%%$'\n'*}
      row_right=${py_rest#*$'\n'}
      row_right=${row_right%$'\n'}
    else
      [ "$SECONDS" -lt "$deadline" ] || return 1
      fm_backend_tmux_split_row_bash "$row_line" "$cursor_x"
      row_trimmed_width=$_FM_ROW_TRIMMED_W
      gap_w=$_FM_ROW_GAP_W
      rprompt_w=$_FM_ROW_RPROMPT_W
      row_left=$_FM_ROW_LEFT
      row_right=$_FM_ROW_RIGHT
    fi
  else
    fm_backend_tmux_split_row_bash "$row_line" "$cursor_x"
    row_trimmed_width=$_FM_ROW_TRIMMED_W
    gap_w=$_FM_ROW_GAP_W
    rprompt_w=$_FM_ROW_RPROMPT_W
    row_left=$_FM_ROW_LEFT
    row_right=$_FM_ROW_RIGHT
  fi

  if [ "$joined_line" = "$row_line" ]; then
    left_of_cursor=$row_left
  else
    prefix_rows=${joined_line%"$row_line"}
    if [ "${prefix_rows}${row_line}" = "$joined_line" ]; then
      left_of_cursor="${prefix_rows}${row_left}"
    else
      left_of_cursor=$joined_line
      row_right=
    fi
  fi

  # Non-whitespace to the right of the cursor is only permitted on zsh panes,
  # and only when it is a compact right-aligned RPROMPT badge separated by >= 4
  # columns of whitespace at the right margin, carrying prompt metadata and
  # free of command syntax, flags, or assignments.
  case "$row_right" in
    *[![:space:]]*)
      [ "$allow_rprompt" -eq 1 ] || return 2
      case "$row_right" in
        [[:space:]]*) ;;
        *) return 2 ;;
      esac
      rprompt_body=${row_right#"${row_right%%[![:space:]]*}"}
      rprompt_body=${rprompt_body%"${rprompt_body##*[![:space:]]}"}
      # Reject shell metacharacters, flags, and 2-space internal gaps in candidate RPROMPT.
      # shellcheck disable=SC2016 # Literal shell metacharacters rejected in candidate RPROMPT.
      case "$rprompt_body" in
        *'  '*|*$'\t'*|*[\&\|\;\<\>\$\`\!\*\?\{\}=\\\"\']*|*' -'*|-*)
          return 2
          ;;
      esac
      rprompt_first=${rprompt_body%%[[:space:]]*}
      case "$rprompt_first" in
        /*|./*|../*|\~*|.|\..|\"*|\'*|\\*)
          return 2
          ;;
      esac
      local -a rprompt_toks
      read -r -a rprompt_toks <<< "$rprompt_body"
      # Require every RPROMPT token to be free of path/unsafe-paren shapes and
      # to carry RPROMPT metadata (@ : [ ( %) or non-ASCII, rejecting bare ASCII
      # words or version-like tokens (e.g. 'v2 prod', '[1] prod').
      for tok in "${rprompt_toks[@]}"; do
        case "$tok" in
          /*|./*|../*|\~*|.|\..|\"*|\'*|\\*) return 2 ;;
        esac
        fm_backend_tmux_safe_paren_token "$tok" 0 || return 2
        if fm_backend_tmux_is_command_token "$tok"; then
          return 2
        fi
        case "$tok" in
          *[:\[\(@%]*) ;;
          *)
            fm_backend_tmux_has_non_ascii "$tok" || return 2
            ;;
        esac
      done
      pane_width=$(fm_backend_tmux_run "$deadline" tmux display-message -p -t "$target" '#{pane_width}') || return 1
      case "$pane_width" in ''|*[!0-9]*) return 2 ;; esac
      [ "$pane_width" -ge 10 ] || return 2
      case "$row_trimmed_width" in ''|*[!0-9]*) return 2 ;; esac
      case "$gap_w" in ''|*[!0-9]*) return 2 ;; esac
      case "$rprompt_w" in ''|*[!0-9]*) return 2 ;; esac
      [ "$gap_w" -ge 4 ] || return 2
      [ "$rprompt_w" -gt 0 ] && [ "$rprompt_w" -le "$((pane_width / 2))" ] || return 2
      [ "$row_trimmed_width" -ge "$((pane_width - 2))" ] || return 2
      ;;
  esac

  # Match the leftmost recognized space-terminated prompt delimiter in
  # left_of_cursor. '> ' is intentionally excluded so shell redirections
  # ('cmd > ') and PS2 continuation prompts can never satisfy the guard.
  best_delim=
  best_prefix=
  for delim in '%# ' '% ' '$ ' '# ' '❯ ' 'λ ' '→ '; do
    case "$left_of_cursor" in
      *"$delim"*)
        prefix=${left_of_cursor%%"$delim"*}
        if [ -z "$best_delim" ] || [ "${#prefix}" -lt "${#best_prefix}" ]; then
          best_prefix=$prefix
          best_delim=$delim
        fi
        ;;
    esac
  done
  [ -n "$best_delim" ] || return 3
  leftover=${left_of_cursor#*"$best_delim"}
  case "$leftover" in
    *[![:space:]]*) return 2 ;;
  esac

  # Refuse prefixes that contain shell metacharacters (regardless of spacing)
  # or option flags so stale text ending in a sigil after an unrecognized or
  # continuation prompt can never pass.
  # shellcheck disable=SC2016 # Literal shell metacharacters rejected anywhere in prefix.
  case "$best_prefix" in
    *[\;\&\|\<\>\$\`\*\?\{\}\!=\\\"\']*|*' -'[a-zA-Z0-9]*|'-'[a-zA-Z0-9]*)
      return 2
      ;;
  esac
  # For prefixes, allowlist prompt structure so bare aliases, commands, or
  # unrecognized words ending in a sigil can never pass:
  # - Single-token prefix: refuse executable paths, relative/escaped/quoted
  #   commands, and resolvable commands (exempting local username).
  # - ASCII sigils (%#, %, $, #): <= 3 tokens, first token carries ASCII prompt
  #   metadata (@, /, ~, :, [, (); non-first tokens must carry prompt metadata,
  #   be non-ASCII, equal $(id -un) (stock macOS bash 'host:dir user$ '), or be
  #   a single dir basename in 'user@host dir % '.
  # - Unicode sigils (❯, λ, →): <= 4 tokens, if >= 2 tokens the first carries
  #   prompt metadata or non-ASCII, and non-first tokens must carry prompt
  #   metadata, be non-ASCII, or equal $(id -un).
  trimmed_prefix=${best_prefix%"${best_prefix##*[![:space:]]}"}
  trimmed_prefix=${trimmed_prefix#"${trimmed_prefix%%[![:space:]]*}"}
  if [ -n "$trimmed_prefix" ]; then
    local -a prefix_toks
    read -r -a prefix_toks <<< "$trimmed_prefix"
    first_tok=${prefix_toks[0]}
    last_idx=$((${#prefix_toks[@]} - 1))
    pane_cwd=''
    pane_cwd_base=''
    # Refuse any prefix token with unsafe parens (allow bare '(venv)' only at
    # tok_idx 0), and refuse relative/escaped/quoted commands or executable
    # paths at EVERY position (including tok_idx 0 when PS1 is empty). Only
    # command-name lookup skips tok_idx 0 in multi-token prefixes.
    for ((tok_idx = 0; tok_idx < ${#prefix_toks[@]}; tok_idx++)); do
      tok=${prefix_toks[tok_idx]}
      allow_tag=0
      [ "$tok_idx" -eq 0 ] && allow_tag=1
      fm_backend_tmux_safe_paren_token "$tok" "$allow_tag" || return 2
      case "$tok" in
        ./*|../*|\\*|\"*|\'*) return 2 ;;
        /*)
          if [ -f "$tok" ] && [ -x "$tok" ]; then
            return 2
          fi
          ;;
        \~/*)
          exp_path="${HOME-}/${tok#\~/}"
          if [ -f "$exp_path" ] && [ -x "$exp_path" ]; then
            return 2
          fi
          ;;
        \~*/*) return 2 ;;
        */*)
          case "$tok" in
            git:'('*')'|hg:'('*')'|svn:'('*')') ;;
            *)
              [ -n "$pane_cwd" ] || pane_cwd=$(fm_backend_tmux_run "$deadline" tmux display-message -p -t "$target" '#{pane_current_path}' 2>/dev/null || true)
              if [ -n "$pane_cwd" ] && [ -f "$pane_cwd/$tok" ] && [ -x "$pane_cwd/$tok" ]; then
                return 2
              fi
              ;;
          esac
          ;;
      esac
      if [ "$tok_idx" -eq 0 ] && [ "${#prefix_toks[@]}" -gt 1 ]; then
        case "$tok" in
          /*|\~/*|*:*|*@*) ;;
          */*) return 2 ;;
        esac
        continue
      fi
      if [ "$tok_idx" -eq "$last_idx" ] && [ -n "$user_name" ] && [ "$tok" = "$user_name" ]; then
        continue
      fi
      if fm_backend_tmux_is_command_token "$tok"; then
        if [ "${#prefix_toks[@]}" -eq 2 ] && [ "$tok_idx" -eq 1 ]; then
          case "$best_delim:$first_tok" in
            '% ':*@*|'%# ':*@*)
              case "$first_tok" in
                *[/~:]*) return 2 ;;
              esac
              [ -n "$pane_cwd" ] || pane_cwd=$(fm_backend_tmux_run "$deadline" tmux display-message -p -t "$target" '#{pane_current_path}' 2>/dev/null || true)
              pane_cwd_base=${pane_cwd##*/}
              [ -n "$pane_cwd_base" ] && [ "$pane_cwd_base" = "$tok" ] && continue
              ;;
          esac
        fi
        return 2
      fi
    done
    # For a single bare ASCII token (no @/~:[]() metadata and ASCII), accept
    # only known single-token prompt identities: cwd basename, local username,
    # short hostname (zsh default '%m%# '), or '<shell>-<ver>' (bash '\s-\v\$ ').
    if [ "${#prefix_toks[@]}" -eq 1 ]; then
      case "$first_tok" in
        *[@/~:\[\]\(\)]*) ;;
        *)
          if ! fm_backend_tmux_has_non_ascii "$first_tok"; then
            case "$first_tok" in
              bash-*|sh-*|zsh-*|ksh-*|dash-*|csh-*|tcsh-*) ;;
              *)
                if [ -n "$user_name" ] && [ "$first_tok" = "$user_name" ]; then
                  :
                elif [ -n "$host_short" ] && [ "$first_tok" = "$host_short" ]; then
                  :
                else
                  [ -n "$pane_cwd" ] || pane_cwd=$(fm_backend_tmux_run "$deadline" tmux display-message -p -t "$target" '#{pane_current_path}' 2>/dev/null || true)
                  pane_cwd_base=${pane_cwd##*/}
                  [ -n "$pane_cwd_base" ] && [ "$first_tok" = "$pane_cwd_base" ] || return 2
                fi
                ;;
            esac
          fi
          ;;
      esac
    fi
    case "$best_delim" in
      '%# '|'% '|'$ '|'# ')
        [ "${#prefix_toks[@]}" -le 3 ] || return 2
        if [ "${#prefix_toks[@]}" -ge 2 ]; then
          case "$first_tok" in
            *[@/~:\[\(]*) ;;
            *) return 2 ;;
          esac
          for ((tok_idx = 1; tok_idx < ${#prefix_toks[@]}; tok_idx++)); do
            tok=${prefix_toks[tok_idx]}
            if [ "$tok_idx" -eq "$last_idx" ] && [ -n "$user_name" ] && [ "$tok" = "$user_name" ]; then
              continue
            fi
            case "$tok" in
              *[@/~:\[\]\(\)]*) ;;
              *)
                if ! fm_backend_tmux_has_non_ascii "$tok"; then
                  # Allow default macOS zsh 'user@host <cwd_base> % ' only when
                  # the bare directory token matches basename #{pane_current_path}.
                  if [ "${#prefix_toks[@]}" -eq 2 ] && [ "$tok_idx" -eq 1 ]; then
                    case "$best_delim:$first_tok" in
                      '% ':*@*|'%# ':*@*) ;;
                      *) return 2 ;;
                    esac
                    case "$first_tok" in
                      *[/~:]*) return 2 ;;
                    esac
                    [ -n "$pane_cwd" ] || pane_cwd=$(fm_backend_tmux_run "$deadline" tmux display-message -p -t "$target" '#{pane_current_path}' 2>/dev/null || true)
                    pane_cwd_base=${pane_cwd##*/}
                    [ -n "$pane_cwd_base" ] && [ "$pane_cwd_base" = "$tok" ] || return 2
                  else
                    return 2
                  fi
                fi
                ;;
            esac
          done
          # If an earlier token already carries a path (~ or /) or host:path (:),
          # only the local username (stock macOS bash 'Mac:~ me$ ') may follow.
          for ((tok_idx = 0; tok_idx < last_idx; tok_idx++)); do
            prev_tok=${prefix_toks[tok_idx]}
            case "$prev_tok" in
              *[/~]*|*@*:*|*:/*|*:\~*)
                tok=${prefix_toks[last_idx]}
                if [ -n "$user_name" ] && [ "$tok" = "$user_name" ] && [ "${#prefix_toks[@]}" -eq 2 ]; then
                  :
                else
                  return 2
                fi
                ;;
            esac
          done
        fi
        ;;
      *)
        [ "${#prefix_toks[@]}" -le 4 ] || return 2
        if [ "${#prefix_toks[@]}" -ge 2 ]; then
          case "$first_tok" in
            *[@/~:\[\(]*) ;;
            *)
              fm_backend_tmux_has_non_ascii "$first_tok" || return 2
              ;;
          esac
          for ((tok_idx = 1; tok_idx < ${#prefix_toks[@]}; tok_idx++)); do
            tok=${prefix_toks[tok_idx]}
            if [ "$tok_idx" -eq "$last_idx" ] && [ -n "$user_name" ] && [ "$tok" = "$user_name" ]; then
              continue
            fi
            case "$tok" in
              *[@/~:\[\]\(\)]*) ;;
              *)
                fm_backend_tmux_has_non_ascii "$tok" || return 2
                ;;
            esac
          done
          # Once an earlier token carries a path (~ or /), refuse ANY later
          # token containing / or ~ (at any position, not only last_idx),
          # exempting validated VCS badges such as 'git:(feat/x)'.
          local seen_path=0
          for ((tok_idx = 0; tok_idx < ${#prefix_toks[@]}; tok_idx++)); do
            tok=${prefix_toks[tok_idx]}
            case "$tok" in
              git:'('*')'|hg:'('*')'|svn:'('*')') continue ;;
            esac
            case "$tok" in
              *[/~]*)
                if [ "$seen_path" -eq 1 ]; then
                  return 2
                fi
                seen_path=1
                ;;
            esac
          done
        fi
        ;;
    esac
  fi

  _FM_WAIT_ONLY_SNAP="${cursor_y}:${cursor_x}:${row_line}"
  return 0
}

# Wait for the pane's shell process group to regain the foreground before a
# relaunch types into it. The pane pid can be a shell wrapper, so find its
# shell descendant and compare process groups rather than executable names.
fm_backend_tmux_prepare_relaunch() {  # <target> [wait-only|no-wait]
  local target=$1 mode=${2:-prepare} pane_pid shell_pid candidates next child depth deadline probe probe_id visible cursor_y current_line input_start clean_x clean_y current_x shell_state after_y before_y before_snap after_snap prompt_rc wait_only_err='' py_bin='' py_path snap1 pre_exec_tries=0 shell_comm pane_comm allow_rprompt=0 user_name='' host_short=''
  local _FM_ROW_TRIMMED_W=0 _FM_ROW_GAP_W=0 _FM_ROW_RPROMPT_W=0 _FM_ROW_LEFT='' _FM_ROW_RIGHT='' _FM_WAIT_ONLY_SNAP=''
  case "$mode" in prepare|wait-only|no-wait) ;; *) return 1 ;; esac
  deadline=$((SECONDS + 10))
  pane_pid=$(fm_backend_tmux_run "$deadline" tmux display-message -p -t "$target" '#{pane_pid}') || return 1
  case "$pane_pid" in ''|*[!0-9]*) return 1 ;; esac
  # Prefer the pane pid when it is an interactive shell. A wrapper can keep
  # the actual prompt as a descendant; choose the nearest interactive shell.
  # Immediately after `tmux new-window -d`, the forked pane child can briefly
  # still report `tmux` before execve replaces it with the shell; in wait-only
  # mode, allow up to ~0.5s for that transient pre-execve state to settle.
  shell_pid=
  while :; do
    shell_state=0
    fm_backend_tmux_interactive_shell "$pane_pid" "$deadline" || shell_state=$?
    case "$shell_state" in
      0) shell_pid=$pane_pid; break ;;
      1) break ;;
    esac
    if [ "$mode" = wait-only ] && [ "$shell_state" -eq 3 ] && [ "$pre_exec_tries" -lt 10 ] && [ "$SECONDS" -lt "$deadline" ]; then
      pane_comm=$(fm_backend_tmux_run "$deadline" ps -p "$pane_pid" -o comm= 2>/dev/null || true)
      pane_comm=${pane_comm##*/}
      pane_comm=${pane_comm#-}
      case "$pane_comm" in
        tmux*)
          pre_exec_tries=$((pre_exec_tries + 1))
          sleep 0.05
          continue
          ;;
      esac
    fi
    return 1
  done
  if [ -z "$shell_pid" ]; then
    [ "$SECONDS" -lt "$deadline" ] || return 1
    candidates=$(fm_backend_tmux_run "$deadline" pgrep -P "$pane_pid" || true)
    while [ -z "$candidates" ] && [ "$mode" != no-wait ] && [ "$SECONDS" -lt "$deadline" ]; do
      sleep 0.1
      candidates=$(fm_backend_tmux_run "$deadline" pgrep -P "$pane_pid" || true)
    done
    for ((depth = 0; depth < 4; depth++)); do
      [ "$SECONDS" -lt "$deadline" ] || return 1
      [ -z "$shell_pid" ] || break
      [ -n "$candidates" ] || break
      next=
      for child in $candidates; do
        [ "$SECONDS" -lt "$deadline" ] || return 1
        if fm_backend_tmux_interactive_shell "$child" "$deadline"; then
          shell_pid=$child
          break
        else
          shell_state=$?
          [ "$shell_state" -eq 1 ] || [ "$shell_state" -eq 3 ] || return 1
          # Do not descend into children of non-shell siblings.
          [ "$shell_state" -eq 1 ] || continue
        fi
        next="$next $(fm_backend_tmux_run "$deadline" pgrep -P "$child" || true)"
      done
      [ -z "$shell_pid" ] || break
      candidates=$next
    done
  fi
  [ -n "$shell_pid" ] || return 1
  if [ "$mode" = wait-only ]; then
    shell_comm=$(fm_backend_tmux_run "$deadline" ps -p "$shell_pid" -o comm= 2>/dev/null || true)
    shell_comm=${shell_comm##*/}
    shell_comm=${shell_comm#-}
    case "$shell_comm" in
      zsh) allow_rprompt=1 ;;
    esac
    user_name=$(id -un 2>/dev/null || true)
    host_short=$(hostname -s 2>/dev/null || hostname 2>/dev/null || true)
    host_short=${host_short%%.*}
    if py_path=$(command -v python3 2>/dev/null) && [ "${py_path#/}" != "$py_path" ]; then
      # On stock macOS without Command Line Tools, /usr/bin/python3 is an xcrun
      # shim that fails and can trigger a GUI dialog; probe only real binaries.
      if [ "$py_path" != /usr/bin/python3 ] || [ "$(uname -s 2>/dev/null || true)" != Darwin ] || xcode-select -p >/dev/null 2>&1; then
        if (cd / && fm_backend_tmux_run "$deadline" "$py_path" -I -c 'import unicodedata' >/dev/null 2>&1); then
          py_bin=$py_path
        fi
      fi
    fi
  fi
  while [ "$SECONDS" -lt "$deadline" ]; do
    if fm_backend_tmux_shell_is_foreground "$pane_pid" "$shell_pid" "$deadline"; then
      sleep 0.1
      if fm_backend_tmux_shell_is_foreground "$pane_pid" "$shell_pid" "$deadline"; then
        [ "$SECONDS" -lt "$deadline" ] || break
        if [ "$mode" = wait-only ]; then
          # wait-only must not type. A shell still loading its rc files may
          # not have rendered a clean prompt yet, so poll until the deadline
          # and require two identical stable reads before accepting.
          prompt_rc=0
          fm_backend_tmux_wait_only_prompt_clean "$target" "$deadline" "$py_bin" "$allow_rprompt" "$user_name" "$host_short" || prompt_rc=$?
          if [ "$prompt_rc" -eq 1 ]; then
            echo "${wait_only_err:-error: tmux pane $target did not reach a clean shell prompt before relaunch}" >&2
            return 1
          elif [ "$prompt_rc" -eq 2 ]; then
            wait_only_err="error: tmux pane $target still has typed input"
            sleep 0.1
            continue
          elif [ "$prompt_rc" -ne 0 ]; then
            wait_only_err="error: tmux pane $target did not reach a clean shell prompt before relaunch"
            sleep 0.1
            continue
          fi
          snap1=$_FM_WAIT_ONLY_SNAP
          sleep 0.2
          [ "$SECONDS" -lt "$deadline" ] || { wait_only_err="error: tmux pane $target did not reach a clean shell prompt before relaunch"; break; }
          prompt_rc=0
          fm_backend_tmux_wait_only_prompt_clean "$target" "$deadline" "$py_bin" "$allow_rprompt" "$user_name" "$host_short" || prompt_rc=$?
          if [ "$prompt_rc" -eq 1 ]; then
            echo "${wait_only_err:-error: tmux pane $target did not reach a clean shell prompt before relaunch}" >&2
            return 1
          elif [ "$prompt_rc" -eq 2 ]; then
            wait_only_err="error: tmux pane $target still has typed input"
            sleep 0.1
            continue
          elif [ "$prompt_rc" -ne 0 ] || [ "$_FM_WAIT_ONLY_SNAP" != "$snap1" ]; then
            wait_only_err="error: tmux pane $target did not reach a clean shell prompt before relaunch"
            sleep 0.1
            continue
          fi
          visible=$(fm_backend_tmux_run "$deadline" tmux capture-pane -p -J -t "$target") || return 1
          visible=${visible//$'\n'/}
          case "$visible" in *'zsh: terminated'*|*'Terminated'*) echo "error: tmux pane $target still shows a termination notice" >&2; return 1 ;; esac
          fm_backend_tmux_shell_is_foreground "$pane_pid" "$shell_pid" "$deadline" || { wait_only_err=; continue; }
          [ "$SECONDS" -lt "$deadline" ] || return 1
          return 0
        fi
        # Signal the shell directly before any line-editor key is sent. A
        # custom ^U binding must never be able to submit stale input.
        kill -INT "$shell_pid" || return 1
        fm_backend_tmux_wait_for_foreground "$pane_pid" "$shell_pid" "$deadline" || return 1
        probe_id="${RANDOM}${RANDOM}"
        probe=": #__fm_relaunch_clear_$$_${probe_id}__"
        fm_backend_tmux_run "$deadline" tmux send-keys -t "$target" -l "$probe" || return 1
        sleep 0.1
        visible=$(fm_backend_tmux_run "$deadline" tmux capture-pane -p -J -t "$target") || return 1
        visible=${visible//$'\n'/}
        case "$visible" in *"$probe"*) ;; *) echo "error: tmux pane $target did not echo relaunch signal probe" >&2; return 1 ;; esac
        cursor_y=$(fm_backend_tmux_run "$deadline" tmux display-message -p -t "$target" '#{cursor_y}') || return 1
        case "$cursor_y" in ''|*[!0-9]*) return 1 ;; esac
        input_start=$((cursor_y - 2))
        [ "$input_start" -ge 0 ] || input_start=0
        current_line=$(fm_backend_tmux_run "$deadline" tmux capture-pane -p -J -t "$target" -S "$input_start" -E "$cursor_y") || return 1
        current_line=${current_line//$'\n'/}
        case "$current_line" in *"$probe_id"*) ;; *) echo "error: tmux pane $target did not show relaunch signal probe on its input line" >&2; return 1 ;; esac
        before_y=$cursor_y
        before_snap=$current_line
        kill -INT "$shell_pid" || return 1
        fm_backend_tmux_wait_for_foreground "$pane_pid" "$shell_pid" "$deadline" || return 1
        after_y=$(fm_backend_tmux_run "$deadline" tmux display-message -p -t "$target" '#{cursor_y}') || return 1
        case "$after_y" in ''|*[!0-9]*) return 1 ;; esac
        if [ "$after_y" -gt "$before_y" ]; then
          current_line=$(fm_backend_tmux_run "$deadline" tmux capture-pane -p -J -t "$target" -S "$((before_y + 1))" -E "$after_y") || return 1
          current_line=${current_line//$'\n'/}
          case "$current_line" in *"$probe_id"*) echo "error: tmux pane $target did not discard relaunch input after SIGINT" >&2; return 1 ;; esac
        else
          current_line=$(fm_backend_tmux_run "$deadline" tmux capture-pane -p -J -t "$target" -S "$after_y" -E "$after_y") || return 1
          current_line=${current_line//$'\n'/}
          case "$current_line" in *"$probe_id"*) echo "error: tmux pane $target did not discard relaunch input after SIGINT" >&2; return 1 ;; esac
          input_start=$((after_y - 2))
          [ "$input_start" -ge 0 ] || input_start=0
          after_snap=$(fm_backend_tmux_run "$deadline" tmux capture-pane -p -J -t "$target" -S "$input_start" -E "$after_y") || return 1
          after_snap=${after_snap//$'\n'/}
          if [ "$after_snap" = "$before_snap" ]; then
            echo "error: tmux pane $target did not discard relaunch input after SIGINT" >&2
            return 1
          fi
        fi
        fm_backend_tmux_wait_for_foreground "$pane_pid" "$shell_pid" "$deadline" || return 1
        fm_backend_tmux_run "$deadline" tmux send-keys -t "$target" C-e C-u C-l || return 1
        sleep 0.1
        clean_x=$(fm_backend_tmux_run "$deadline" tmux display-message -p -t "$target" '#{cursor_x}') || return 1
        case "$clean_x" in ''|*[!0-9]*) return 1 ;; esac
        clean_y=$(fm_backend_tmux_run "$deadline" tmux display-message -p -t "$target" '#{cursor_y}') || return 1
        case "$clean_y" in ''|*[!0-9]*) return 1 ;; esac
        # A custom ^U binding can leave input intact. Prove that this pane's
        # binding clears typed input before sending the replacement launch.
        probe_id="${RANDOM}${RANDOM}"
        probe=": #__fm_relaunch_clear_$$_${probe_id}__"
        fm_backend_tmux_run "$deadline" tmux send-keys -t "$target" -l "$probe" || return 1
        sleep 0.1
        visible=$(fm_backend_tmux_run "$deadline" tmux capture-pane -p -J -t "$target") || return 1
        visible=${visible//$'\n'/}
        case "$visible" in *"$probe"*) ;; *) echo "error: tmux pane $target did not echo relaunch clear probe" >&2; return 1 ;; esac
        fm_backend_tmux_run "$deadline" tmux send-keys -t "$target" C-u || return 1
        sleep 0.1
        after_y=$(fm_backend_tmux_run "$deadline" tmux display-message -p -t "$target" '#{cursor_y}') || return 1
        [ "$after_y" = "$clean_y" ] || { echo "error: tmux pane $target submitted relaunch input instead of clearing it" >&2; return 1; }
        fm_backend_tmux_run "$deadline" tmux send-keys -t "$target" C-l || return 1
        sleep 0.1
        visible=$(fm_backend_tmux_run "$deadline" tmux capture-pane -p -J -t "$target") || return 1
        visible=${visible//$'\n'/}
        case "$visible" in *"$probe"*) echo "error: tmux pane $target did not clear relaunch input" >&2; return 1 ;; esac
        current_x=$(fm_backend_tmux_run "$deadline" tmux display-message -p -t "$target" '#{cursor_x}') || return 1
        [ "$current_x" = "$clean_x" ] || { echo "error: tmux pane $target still has relaunch input after cleanup" >&2; return 1; }
        fm_backend_tmux_wait_for_foreground "$pane_pid" "$shell_pid" "$deadline" || return 1
        visible=$(fm_backend_tmux_run "$deadline" tmux capture-pane -p -J -t "$target") || return 1
        visible=${visible//$'\n'/}
        case "$visible" in *'zsh: terminated'*|*'Terminated'*) echo "error: tmux pane $target still shows a termination notice" >&2; return 1 ;; esac
        fm_backend_tmux_shell_is_foreground "$pane_pid" "$shell_pid" "$deadline" || return 1
        [ "$SECONDS" -lt "$deadline" ] || return 1
        return 0
      fi
      [ "$mode" != no-wait ] || return 1
      continue
    fi
    [ "$mode" != no-wait ] || return 1
    sleep 0.1
  done
  if [ -n "$wait_only_err" ]; then
    echo "$wait_only_err" >&2
  else
    echo "error: tmux pane $target did not return to its shell before relaunch" >&2
  fi
  return 1
}

# fm_backend_tmux_window_inventory: <session-target>'s window names, one per
# line on stdout, together with a verdict on the READ ITSELF, which is what
# every caller that must not guess depends on:
#   0 - the inventory was read; its lines are that session's windows.
#   2 - tmux answered definitively that the session, or its whole server, is
#       absent, so no window of that session exists.
#   1 - the read could not be made at all, and proves nothing either way. A
#       transient tmux problem, or a tmux that is not even on PATH, must never
#       be read as an absent endpoint: that mistake launches a duplicate agent
#       for fm_backend_tmux_agent_state and reports a live window as closed for
#       fm_backend_tmux_kill.
# The target is passed through exactly as the caller means it, so a caller that
# requires the exact recorded session asks for `=session` and still gets the
# same classification.
fm_backend_tmux_window_inventory() {  # <session-target>
  local windows
  if windows=$(LC_ALL=C tmux list-windows -t "$1" -F '#{window_name}' 2>&1); then
    printf '%s\n' "$windows"
    return 0
  fi
  case "$windows" in
    *"can't find session:"*|*"no server running on "*|*"error connecting to "*" (No such file or directory)"|*"error connecting to "*" (Connection refused)")
      return 2
      ;;
  esac
  return 1
}

# Resolve one exact window selector in one exact session to its stable id.
# The shared dispatcher header owns the accepted target grammar.
fm_backend_tmux_window_id() {  # <session-name> <window-name|index|@id>
  local session=$1 selector=$2 rows window_id window_index window_name
  rows=$(LC_ALL=C tmux list-windows -t "=$session" \
    -F '#{window_id}|#{window_index}|#{window_name}' 2>/dev/null) || return 1
  while IFS='|' read -r window_id window_index window_name; do
    case "$selector" in
      @*) [ "$window_id" = "$selector" ] || continue ;;
      *[!0-9]*) [ "$window_name" = "$selector" ] || continue ;;
      *) [ "$window_index" = "$selector" ] || continue ;;
    esac
    printf '%s\n' "$window_id"
    return 0
  done <<EOF
$rows
EOF
  return 1
}

# Adapter-owned tmux endpoint membership. Every comparison is literal and
# session-scoped where the target names a session, so tmux never gets a chance
# to satisfy the predicate through its prefix, pattern, or active-window
# fallbacks.
fm_backend_tmux_target_exists() {  # <target>
  local target=${1:-} session selector windows base pane_index window_id
  [ -n "$target" ] || return 1
  case "$target" in
    %*)
      tmux list-panes -a -F '#{pane_id}' 2>/dev/null | grep -Fqx -- "$target"
      ;;
    @*)
      tmux list-windows -a -F '#{window_id}' 2>/dev/null | grep -Fqx -- "$target"
      ;;
    *:*:*)
      return 1
      ;;
    *:*)
      session=${target%%:*}
      selector=${target#*:}
      case "$session" in =*) session=${session#=} ;; esac
      case "$selector" in =*) selector=${selector#=} ;; esac
      [ -n "$session" ] && [ -n "$selector" ] || return 1

      case "$selector" in
        @*) fm_backend_tmux_window_id "$session" "$selector" >/dev/null ; return ;;
        *[!0-9]*) ;;
        *) fm_backend_tmux_window_id "$session" "$selector" >/dev/null ; return ;;
      esac

      windows=$(fm_backend_tmux_window_inventory "=$session") || return 1
      if printf '%s\n' "$windows" | grep -Fqx -- "$selector"; then
        return 0
      fi

      case "$selector" in
        *.*)
          base=${selector%.*}
          pane_index=${selector##*.}
          [ -n "$base" ] && [ -n "$pane_index" ] || return 1
          case "$base" in *[!0-9]*) return 1 ;; esac
          case "$pane_index" in *[!0-9]*) return 1 ;; esac
          window_id=$(fm_backend_tmux_window_id "$session" "$base") || return 1
          tmux list-panes -t "$window_id" -F '#{pane_index}' 2>/dev/null \
            | grep -Fqx -- "$pane_index"
          ;;
        *) return 1 ;;
      esac
      ;;
    *)
      session=$target
      case "$session" in =*) session=${session#=} ;; esac
      [ -n "$session" ] || return 1
      tmux has-session -t "=$session" 2>/dev/null
      ;;
  esac
}

# fm_backend_tmux_kill: remove one explicitly named task window.
# Empty, omitted, and malformed targets return nonzero before invoking tmux so
# tmux can never interpret an empty target as the caller's current window.
#
# A close that did not succeed is resolved, never assumed: `kill-window` fails
# for the ordinary already-exited window exactly as it does for a window that
# is still there, so its status alone cannot tell a benign cleanup from a
# stranded endpoint. The re-read below settles which one happened, under the
# window's EXACT recorded identity (`=session` plus a whole-line name match -
# never a prefix, which would read a neighbor as this window's survivor).
# Only a read that actually happened can settle it, so the same classification
# fm_backend_tmux_agent_state uses applies here: a window still present is the
# kill failing to do its job, a definitively absent session or server is the
# silent success, and an inventory that could not be read refuses rather than
# calling a window it never saw closed. An already-gone window, and a whole
# server that is already gone, stay silent successes. Verified against real
# tmux 3.7c: killing a live window, re-killing the same gone window, and
# killing into a dead session all return 0 here
# (docs/verification/runtime-backends.md "Endpoint close").
fm_backend_tmux_kill() {  # <target>
  local target=${1:-} session window windows inventory_status
  case "$target" in
    *:*)
      session=${target%%:*}
      window=${target#*:}
      ;;
    *) return 1 ;;
  esac
  case "$session:$window" in
    :*|*:|*:*:*) return 1 ;;
  esac
  tmux kill-window -t "=$session:=$window" 2>/dev/null && return 0
  windows=$(fm_backend_tmux_window_inventory "=$session")
  inventory_status=$?
  if [ "$inventory_status" -eq 2 ]; then
    return 0
  fi
  if [ "$inventory_status" -ne 0 ]; then
    echo "error: tmux window $session:$window could not be read after its close, so whether it survived is unknown" >&2
    return 1
  fi
  printf '%s\n' "$windows" | grep -qxF -- "$window" || return 0
  echo "error: tmux window $session:$window is still present after its close" >&2
  return 1
}

# fm_backend_tmux_current_command: <target>'s live foreground process name -
# tmux's own `#{pane_current_command}`, already resolved from the pty's
# foreground process group (verified empirically with real tmux 3.6a: a
# harness invoked interactively stays the reported command even while it
# shells out to subcommands that do not take over the pty - e.g. `bash -c
# "sleep 30"` alone reports "sleep" because bash execs directly into it, but
# a persisting parent script running `sleep` as a child reports the PARENT's
# own name throughout; the value reverts to the shell's own name only once
# the foreground command actually exits). Empty on any tmux error.
fm_backend_tmux_current_command() {  # <target>
  tmux display-message -p -t "$1" '#{pane_current_command}' 2>/dev/null
}

# The process-name classifier every liveness signal below feeds
# (fm_agent_process_classify_name) is owned by bin/fm-agent-process-lib.sh,
# shared with the Herdr adapter so both backends mean the same thing by
# `agent`, `shell`, and `other`.

# fm_backend_tmux_foreground_comms: the kernel-side names of every process in
# <target>'s pane tty foreground process group, one full value per line.
# Empty on any failure.
#
# This is the foreground-process-group half of the liveness probe, and it exists
# because `#{pane_current_command}` and `ps -o comm=` expose different name
# fields whose roles vary by platform. On macOS the tmux field can carry a
# harness-rewritten title (Claude Code 2.1.220 reports `2.1.220`) while `comm`
# retains executable identity; the portable Linux regression observes the
# reverse for its version-named executable. Reading both `comm` and argv[0]
# preserves an identifying install path without making either platform's field
# assignment load-bearing.
#
# Scoping to the foreground process group rather than to the pane's descendants
# is what keeps the probe honest in the other direction: a harness-named process
# left running in the background of an otherwise idle pane is deliberately NOT
# reported, so a genuinely agent-free pane still classifies `dead`. It also
# reports every member of a multi-process launcher (the Pi Launcher path runs a
# `pi-signed` wrapper and a `pi` engine in one group), so no launcher needs its
# own special case here.
#
# Like fm_backend_tmux_current_command this is a RAW pane read: tmux answers an
# absent target from the client's active window rather than failing, so callers
# must confirm exact window membership first, exactly as the classifier below
# does, or they will describe some other pane entirely.
fm_backend_tmux_foreground_comms() {  # <target>
  local target=$1 tty pid pgid tpgid comm
  tty=$(tmux display-message -p -t "$target" '#{pane_tty}' 2>/dev/null) || return 0
  [ -n "$tty" ] || return 0
  LC_ALL=C ps -t "${tty#/dev/}" -o pid=,pgid=,tpgid=,comm= 2>/dev/null \
    | while read -r pid pgid tpgid comm; do
        [ -n "$comm" ] || continue
        [ "$pgid" = "$tpgid" ] || continue
        printf '%s\n' "$comm"
      done
}

# The foreground group's full command lines. Needed because a node-bundle
# harness carries its identity in argv[1] rather than in its command name or
# argv[0]; bin/fm-gemini-lib.sh owns what counts as evidence inside one.
fm_backend_tmux_foreground_args() {  # <target>
  local target=$1 tty pid pgid tpgid comm args
  tty=$(tmux display-message -p -t "$target" '#{pane_tty}' 2>/dev/null) || return 0
  [ -n "$tty" ] || return 0
  LC_ALL=C ps -t "${tty#/dev/}" -o pid=,pgid=,tpgid=,comm= 2>/dev/null \
    | while read -r pid pgid tpgid comm; do
        [ -n "$comm" ] || continue
        [ "$pgid" = "$tpgid" ] || continue
        args=$(LC_ALL=C ps -p "$pid" -o args= 2>/dev/null) || continue
        [ -n "$args" ] && printf '%s\n' "$args"
      done
}

fm_backend_tmux_foreground_pids() {  # <target>
  local target=$1 tty pid pgid tpgid comm
  tty=$(tmux display-message -p -t "$target" '#{pane_tty}' 2>/dev/null) || return 0
  [ -n "$tty" ] || return 0
  LC_ALL=C ps -t "${tty#/dev/}" -o pid=,pgid=,tpgid=,comm= 2>/dev/null \
    | while read -r pid pgid tpgid comm; do
        [ -n "$comm" ] || continue
        [ "$pgid" = "$tpgid" ] || continue
        printf '%s\n' "$pid"
      done
}

fm_backend_tmux_foreground_argv0s() {  # <target>
  local target=$1 tty pid pgid tpgid comm args argv0
  tty=$(tmux display-message -p -t "$target" '#{pane_tty}' 2>/dev/null) || return 0
  [ -n "$tty" ] || return 0
  LC_ALL=C ps -t "${tty#/dev/}" -o pid=,pgid=,tpgid=,comm= 2>/dev/null \
    | while read -r pid pgid tpgid comm; do
        [ -n "$comm" ] || continue
        [ "$pgid" = "$tpgid" ] || continue
        args=$(LC_ALL=C ps -p "$pid" -o args= 2>/dev/null) || continue
        args=${args#"${args%%[![:space:]]*}"}
        argv0=${args%%[[:space:]]*}
        [ -n "$argv0" ] && printf '%s\n' "$argv0"
      done
}

# fm_backend_tmux_agent_state: recovery-grade harness-agent state for one
# recorded target. See bin/fm-backend.sh's fm_backend_agent_state for the
# shared state vocabulary and docs/tmux-backend.md "Agent liveness probe" for
# the empirical basis. Tmux silently falls back to the active window when a
# named target is absent, so the exact recorded window must appear in a
# successful session inventory before its foreground command can be trusted.
# An omitted window or a definitive missing-session/server response is
# `missing`; any other inventory or pane read failure is `unreadable`, so a
# transient tmux problem never licenses a duplicate.
# fm_backend_tmux_window_inventory above owns that read classification, shared
# with fm_backend_tmux_kill so both mean the same thing by an absent session.
#
# The verdict combines two independent name sources rather than trusting either
# alone. Either source naming a verified harness is enough for `alive`, because
# a false `dead` is the one outcome that can launch a duplicate agent onto a
# live worktree, while the foreground process group - when it is readable - is
# authoritative for the negative verdicts, since it is the only source that can
# distinguish a truly idle pane from a rewritten process title.
fm_backend_tmux_agent_state() {  # <target>
  local target=$1 comm session window windows inventory_status
  local foreground argv0s name pid fg_seen=0 fg_shell=0 fg_other=0
  case "$target" in
    *:*:*|'':*|*:'') printf 'unreadable'; return 0 ;;
    *:*) ;;
    *) printf 'unreadable'; return 0 ;;
  esac
  session=${target%%:*}
  window=${target#*:}
  windows=$(fm_backend_tmux_window_inventory "$session")
  inventory_status=$?
  if [ "$inventory_status" -ne 0 ]; then
    if [ "$inventory_status" -eq 2 ]; then
      printf 'missing'
    else
      printf 'unreadable'
    fi
    return 0
  fi
  if ! printf '%s\n' "$windows" | grep -Fqx "$window"; then
    printf 'missing'
    return 0
  fi

  foreground=$(fm_backend_tmux_foreground_comms "$target")
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    fg_seen=1
    case "$(fm_agent_process_classify_name "$name")" in
      agent) printf 'alive'; return 0 ;;
      shell) fg_shell=1 ;;
      *) fg_other=1 ;;
    esac
  done <<EOF
$foreground
EOF

  argv0s=$(fm_backend_tmux_foreground_argv0s "$target")
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if [ "$(fm_agent_process_classify_name '' "$name")" = agent ]; then
      printf 'alive'
      return 0
    fi
  done <<EOF
$argv0s
EOF

  # Preserve argv boundaries where the platform exposes them. This is needed
  # when a Gemini or Hermes script path contains whitespace, which flattened
  # ps output cannot represent unambiguously.
  while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    if fm_gemini_pid_is_gemini "$pid" || fm_hermes_process_matches '' "$pid"; then
      printf 'alive'
      return 0
    fi
  done <<EOF
$(fm_backend_tmux_foreground_pids "$target")
EOF

  # Fall back to flattened arguments on platforms without /proc. Positive
  # evidence only - a bare interpreter still reaches the negative verdicts.
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if fm_gemini_args_are_gemini "$name" || fm_hermes_process_matches "$name"; then
      printf 'alive'
      return 0
    fi
  done <<EOF
$(fm_backend_tmux_foreground_args "$target")
EOF

  comm=$(fm_backend_tmux_current_command "$target") || {
    printf 'unreadable'
    return 0
  }
  if [ "$(fm_agent_process_classify_name "$comm")" = agent ]; then
    printf 'alive'
    return 0
  fi

  # A readable foreground process group settles the negative verdicts: only a
  # group that is nothing but shells is confidently agent-free.
  if [ "$fg_seen" -eq 1 ]; then
    if [ "$fg_other" -eq 0 ] && [ "$fg_shell" -eq 1 ]; then
      printf 'dead'
    else
      printf 'ambiguous'
    fi
    return 0
  fi

  case "$comm" in
    '') printf 'unreadable'; return 0 ;;
  esac
  case "$(fm_agent_process_classify_name "$comm")" in
    shell) printf 'dead' ;;
    *) printf 'ambiguous' ;;
  esac
}

# Backward-compatible three-state view for callers that only need a yes/no
# agent verdict. The detailed state contract is owned by fm_backend_agent_state.
fm_backend_tmux_agent_alive() {  # <target>
  case "$(fm_backend_tmux_agent_state "$1")" in
    alive) printf 'alive' ;;
    dead|missing) printf 'dead' ;;
    *) printf 'unknown' ;;
  esac
}
