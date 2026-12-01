#!/usr/bin/env bash
# tests/fm-session-start.test.sh - behavior tests for bin/fm-session-start.sh,
# the single command that collapses AGENTS.md sections 3 (bootstrap) and 5
# (recovery) into one ordered digest.
#
# Coverage:
#   - absent-file markers vs empty-but-present files
#   - the lock-refusal read-only path: banner leads, every mutating step is
#     skipped (verified by their ABSENCE), the digest still completes
#   - output section ordering: the safety preamble leads unchanged, then the
#     supervision block, fleet rows, network checks, context, and next step
#   - the core, preferences, and learnings parts: each part's two header
#     lines, the byte budget per harness, the inline WITHHELD lines and the
#     read-only commands they print, and the never-cut sections
#   - context-aware next-step guidance for read-only, AFK, X mode, and normal
#     watcher ownership
#   - one capped fleet row per task with its last status state, and orphan
#     status logs whose task meta has already disappeared
#   - the startup backlog summary: counts and ids, no hold reasons or done rows
#   - per-task endpoint verdicts for live, dead, failed, and hung reads, tmux
#     and herdr both
#   - composition: the script invokes the real fm-lock.sh/fm-bootstrap.sh/
#     fm-wake-drain.sh (their real, distinctive output appears verbatim), it
#     does not reimplement their logic
#   - the deferred startup stage: slow network and inactive current-state reads
#     do not delay the digest, the work still runs and lands durable findings, a
#     network result surfaces exactly once (inline or as a wake, never both), a
#     read-only session declares the checks it skipped, and the tasks-axi
#     compatibility verdict is paid for once per session start
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

SESSION_START="$ROOT/bin/fm-session-start.sh"
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-session-start-tests)
SESSION_START_TEST_HARNESS_PID=$$
SESSION_START_SECOND_MATE_ID="fmtest-sm-${TMP_ROOT##*.}"
SESSION_START_SECOND_MATE_TMP="/tmp/fm-$SESSION_START_SECOND_MATE_ID"
SESSION_START_HERDR_SECOND_MATE_ID="fmtest-herdr-${TMP_ROOT##*.}"
SESSION_START_HERDR_SECOND_MATE_TMP="/tmp/fm-$SESSION_START_HERDR_SECOND_MATE_ID"
FM_TEST_CLEANUP_DIRS+=("$TMP_ROOT" "$SESSION_START_SECOND_MATE_TMP" "$SESSION_START_HERDR_SECOND_MATE_TMP")
trap fm_test_cleanup EXIT
fm_git_identity fmtest fmtest@example.invalid

# --- world builders ----------------------------------------------------------

# new_world <name>: a real, throwaway git repo on `main` (so the worktree-tangle
# and default-branch checks behave exactly as they do against the real
# firstmate repo) to use as FM_ROOT_OVERRIDE, plus an empty FM_HOME with
# state/, data/, config/, and a fakebin. Echoes "<root-dir>|<home-dir>|<fakebin>".
new_world() {
  local name=$1 w root home fakebin
  w="$TMP_ROOT/$name"
  root="$w/root"
  home="$w/home"
  fakebin="$w/fakebin"
  mkdir -p "$home/state" "$home/data" "$home/config" "$fakebin"
  git init -q -b main "$root"
  git -C "$root" commit -q --allow-empty -m init
  printf '%s|%s|%s\n' "$root" "$home" "$fakebin"
}

# make_fake_toolchain <fakebin>: every tool fm-bootstrap.sh detects, present
# and compatible, so its own detect-only section stays quiet except where a
# test deliberately breaks one. Mirrors fm-bootstrap.test.sh's fixture.
make_fake_toolchain() {
  local fakebin=$1
  fm_fake_exit0 "$fakebin" tmux node chrome-devtools-axi
  fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION 0.1.80
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' '0.1.29'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/gh-axi"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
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
  printf '%s\n' 'Usage: treehouse get [--lease] [--root <dir>]'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/treehouse"
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' 'no-mistakes version v1.46.0 (fake) 2026-06-27T00:02:18Z'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/no-mistakes"
  printf '%s\n' manual > "${fakebin%/*}/home-placeholder" 2>/dev/null || true
}

# make_fake_tasks_axi_compact <fakebin>: a tasks-axi boundary that answers the
# four group filters the startup listing composes (in-flight, held, blocked
# queued, and the dispatchable ready set) and REFUSES anything the recovery
# listing must never ask for: a body field, an unfiltered whole-backlog listing,
# or done rows. FM_FAKE_TASKS_AXI_READY sizes the ready set so the queued bound
# can be driven past its limit.
make_fake_tasks_axi_compact() {
  local fakebin=$1
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
set -u
log=${FM_FAKE_TASKS_AXI_LOG:-}
[ -n "$log" ] && printf '%s\n' "$*" >> "$log"
ready_count=${FM_FAKE_TASKS_AXI_READY:-2}
require_file() {
  case "$*" in *'--file '*) return 0 ;; esac
  printf '%s\n' 'missing explicit backlog file' >&2
  exit 9
}
task_header() {
  printf 'count: %s\n' "$1"
  printf 'tasks[%s]{id,state,kind,repo,title,blocked_by,hold_kind,hold_reason}:\n' "$1"
}
list_help() {
  printf 'help[1]:\n'
  printf '%s\n' '  - Run `tasks-axi show <id> --full` for full notes on a task'
}
case "${1:-}" in
  --version|-v|-V)
    printf '%s\n' '0.2.6'
    exit 0
    ;;
  update)
    if [ "${2:-}" = --help ]; then
      printf '%s\n' 'usage: tasks-axi update <id> [--archive-body]'
      exit 0
    fi
    ;;
  mv)
    if [ "${2:-}" = --help ]; then
      printf '%s\n' 'usage: tasks-axi mv <dest> [<id>...]'
      exit 0
    fi
    ;;
  ready)
    require_file "$@"
    printf 'count: %s\n' "$ready_count"
    printf 'ready[%s]{id,state,kind,repo,title}:\n' "$ready_count"
    i=1
    while [ "$i" -le "$ready_count" ]; do
      printf '  ready-%s,queued,ship,firstmate,Ready item %s\n' "$i" "$i"
      i=$((i + 1))
    done
    printf 'ready_public_followups: 0 delivery-ready obligations\n'
    printf 'help[1]:\n'
    printf '%s\n' '  - Run `tasks-axi start <id>` to dispatch one of these'
    exit 0
    ;;
  list)
    case "$*" in
      *'--fields '*'body'*|*'--fields='*'body'*)
        printf '%s\n' 'unexpected body field requested' >&2
        exit 9
        ;;
    esac
    require_file "$@"
    case "$*" in
      *'--state done'*)
        printf '%s\n' 'startup recovery must never list done rows' >&2
        exit 9
        ;;
      *'--state in_flight'*)
        task_header 1
        printf '%s\n' '  compact-startup,in_flight,ship,firstmate,Compact startup digest,none,captain,captain choice pending'
        ;;
      *'--state held'*)
        task_header 1
        printf '%s\n' '  held-queued,queued,ship,firstmate,Held queued work,none,captain,captain choice pending'
        ;;
      *'--state queued'*'--blocked'*)
        task_header 1
        printf '%s\n' '  blocked-followup,queued,scout,firstmate,Follow compact startup,compact-startup,"-","-"'
        ;;
      *)
        printf '%s\n' 'startup recovery must not request an unfiltered whole-backlog listing' >&2
        exit 9
        ;;
    esac
    list_help
    exit 0
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/tasks-axi"
}

# make_fake_ps_claude <fakebin>: harness_pid()/holder_alive() (fm-lock.sh) walk
# `ps` output looking for a harness command name; this fake reports EVERY
# queried pid as a live `claude` harness unless a stable harness pid is set.
make_fake_ps_claude() {
  local fakebin=$1
  make_fake_ps_harness "$fakebin" claude
}

make_fake_ps_harness() {
  local fakebin=$1 harness=$2
  cat > "$fakebin/ps" <<SH
#!/usr/bin/env bash
set -u
# The ancestry this stub reports defaults to the harness the fixture was built
# for, so a case that builds a pi (or codex) fixture gets pi (or codex) ancestry
# without having to repeat it per run; FM_FAKE_HARNESS still overrides it.
harness=\${FM_FAKE_HARNESS:-$harness}
SH
  cat >> "$fakebin/ps" <<'SH'
pid=
previous=
for argument in "$@"; do
  [ "$previous" = -p ] && pid=$argument
  previous=$argument
done
case "$*" in
  *"comm="*)
    if [ -z "${FM_FAKE_HARNESS_PID:-}" ] || [ "$pid" = "$FM_FAKE_HARNESS_PID" ] \
      || [ "$pid" = "${FM_FAKE_LIVE_HOLDER_PID:-}" ]; then
      printf '/usr/local/bin/%s\n' "$harness"
    else
      printf '/bin/bash\n'
    fi
    exit 0
    ;;
  *"args="*)
    if [ -z "${FM_FAKE_HARNESS_PID:-}" ] || [ "$pid" = "$FM_FAKE_HARNESS_PID" ] \
      || [ "$pid" = "${FM_FAKE_LIVE_HOLDER_PID:-}" ]; then
      printf '%s\n' "$harness"
    else
      printf 'bash\n'
    fi
    exit 0
    ;;
  *"ppid="*)
    [ -n "${FM_FAKE_HARNESS_PID:-}" ] || exit 1
    /bin/ps -o ppid= -p "$pid"
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/ps"
  printf '%s\n' "$harness" > "$fakebin/.harness-name"
}

make_fake_ps_pi_holder() {
  local fakebin=$1 holder_pid=$2 harness=${3:-pi}
  cat > "$fakebin/ps" <<SH
#!/usr/bin/env bash
set -u
pid=""
prev=""
for arg in "\$@"; do
  [ "\$prev" = "-p" ] && pid="\$arg"
  prev="\$arg"
done
case "\$*" in
  *"comm="*)
    if [ "\$pid" = "$holder_pid" ]; then
      printf '/usr/local/bin/$harness\n'
    else
      printf '/bin/zsh\n'
    fi
    exit 0
    ;;
  *"args="*)
    if [ "\$pid" = "$holder_pid" ]; then
      printf '$harness\n'
    else
      printf 'zsh\n'
    fi
    exit 0
    ;;
  *"ppid="*) printf '%s\n' "$holder_pid"; exit 0 ;;
esac
exit 1
SH
  chmod +x "$fakebin/ps"
}

# make_fake_tmux <fakebin> <live-target>: the window inventory contains only
# the given live target's window.
make_fake_tmux() {
  local fakebin=$1 live=$2 live_window=${2#*:}
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
set -u
case "\${1:-}" in
  display-message)
    target=""
    prev=""
    for a in "\$@"; do
      [ "\$prev" = "-t" ] && target="\$a"
      prev="\$a"
    done
    [ "\$target" = "$live" ] && { printf '%%1\n'; exit 0; }
    exit 1
    ;;
  list-windows)
    printf '%s\n' "$live_window"
    exit 0
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/tmux"
}

# make_fake_tmux_secondmate_recovery <fakebin>: a stateful tmux boundary
# fixture for the real session-start -> bootstrap -> spawn path.
# FM_FAKE_TMUX_MODE selects missing, ambiguous, unreadable, or shell; missing
# reproduces real tmux's active-window fallback while inventory omits the mate.
make_fake_tmux_secondmate_recovery() {
  local fakebin=$1
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
mode=${FM_FAKE_TMUX_MODE:?}
log=${FM_FAKE_TMUX_LOG:?}
spawned=${FM_FAKE_TMUX_SPAWNED:?}
killed=${spawned}.killed
mate_home=${FM_FAKE_SECOND_MATE_HOME:?}
mate_id=${FM_FAKE_SECOND_MATE_ID:?}
mate_window="fm-$mate_id"
case "${1:-}" in
  display-message)
    target=
    format=
    prev=
    for arg in "$@"; do
      [ "$prev" = -t ] && target=$arg
      prev=$arg
      case "$arg" in '#{'*) format=$arg ;; esac
    done
    if [ "${target#%}" != "$target" ]; then
      case "$format" in
        *pane_current_path*) printf '%s\n' "$mate_home" ;;
        *pane_current_command*) printf '%s\n' node ;;
        *) printf '%s\n' "$target" ;;
      esac
      exit 0
    fi
    if [ -e "$spawned" ]; then
      case "$format" in
        *pane_current_command*) printf '%s\n' node ;;
        *) printf '%%1\n' ;;
      esac
      exit 0
    fi
    case "$mode" in
      ambiguous)
        case "$format" in *pane_current_command*) printf '%s\n' node ;; *) printf '%%1\n' ;; esac
        exit 0
        ;;
      shell)
        case "$format" in *pane_current_command*) printf '%s\n' zsh ;; *) printf '%%1\n' ;; esac
        exit 0
        ;;
      missing)
        case "$format" in *pane_current_command*) printf '%s\n' node ;; *) printf '%%fallback\n' ;; esac
        exit 0
        ;;
      unreadable) exit 1 ;;
    esac
    ;;
  list-windows)
    if [ "$mode" = unreadable ] && [ ! -e "$spawned" ] && [ ! -e "$killed" ]; then
      exit 1
    fi
    if [ -e "$spawned" ]; then
      printf '%s\n' "$mate_window"
    elif [ ! -e "$killed" ] && { [ "$mode" = ambiguous ] || [ "$mode" = shell ]; }; then
      printf '%s\n' "$mate_window"
    else
      printf '%s\n' main
    fi
    exit 0
    ;;
  has-session) exit 0 ;;
  kill-window)
    printf '%s\n' "$*" >> "$log"
    : > "$killed"
    exit 0
    ;;
  new-window)
    printf '%s\n' "$*" >> "$log"
    : > "$spawned"
    printf '%%1\n'
    exit 0
    ;;
  set-window-option|send-keys) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
}

make_fake_herdr_secondmate_recovery() {
  local fakebin=$1
  # The recovery kill now requires the shared named-session lock and an exact
  # focus snapshot. Keep a focused sibling tab so this test's husk close is
  # provably non-workspace-emptying and never needs to signal a fake shell pid.
  cat > "$fakebin/herdr" <<'SH'
#!/usr/bin/env bash
set -u
log=${FM_FAKE_HERDR_LOG:?}
state=${FM_FAKE_HERDR_STATE:?}
mate_id=${FM_FAKE_SECOND_MATE_ID:?}
killed="${state}.killed"
spawned="${state}.spawned"
printf '%s\n' "$*" >> "$log"
case "${1:-} ${2:-}" in
  "status --json")
    printf '%s\n' '{"client":{"protocol":14,"version":"test"},"server":{"running":true}}'
    ;;
  "session list")
    printf '{"sessions":[{"name":"default","running":true,"socket_path":"%s.sock"}]}\n' "$state"
    ;;
  "workspace list")
    printf '{"result":{"workspaces":[{"workspace_id":"ws1","label":"2ndmate-%s","focused":true,"active_tab_id":"t-focus"}]}}\n' "$mate_id"
    ;;
  "tab list")
    if [ -e "$spawned" ]; then
      printf '{"result":{"tabs":[{"tab_id":"t-focus","workspace_id":"ws1","label":"captain","focused":true},{"tab_id":"t-new","workspace_id":"ws1","label":"fm-%s","focused":false}]}}\n' "$mate_id"
    elif [ -e "$killed" ]; then
      printf '%s\n' '{"result":{"tabs":[{"tab_id":"t-focus","workspace_id":"ws1","label":"captain","focused":true}]}}'
    else
      printf '{"result":{"tabs":[{"tab_id":"t-focus","workspace_id":"ws1","label":"captain","focused":true},{"tab_id":"t-old","workspace_id":"ws1","label":"fm-%s","focused":false}]}}\n' "$mate_id"
    fi
    ;;
  "tab create")
    : > "$spawned"
    printf '%s\n' '{"result":{"tab":{"tab_id":"t-new"},"root_pane":{"pane_id":"p-new"}}}'
    ;;
  "pane list")
    if [ -e "$spawned" ]; then
      printf '%s\n' '{"result":{"panes":[{"pane_id":"p-new","tab_id":"t-new"}]}}'
    elif [ ! -e "$killed" ]; then
      printf '%s\n' '{"result":{"panes":[{"pane_id":"p-old","tab_id":"t-old"}]}}'
    else
      printf '%s\n' '{"result":{"panes":[]}}'
    fi
    ;;
  "pane get")
    pane=${3:-}
    if [ "$pane" = p-new ] && [ -e "$spawned" ]; then
      printf '%s\n' '{"result":{"pane":{"pane_id":"p-new","tab_id":"t-new","workspace_id":"ws1"}}}'
    elif [ "$pane" = p-old ] && [ ! -e "$killed" ]; then
      printf '%s\n' '{"result":{"pane":{"pane_id":"p-old","tab_id":"t-old","workspace_id":"ws1"}}}'
    else
      printf '%s\n' '{"error":{"code":"pane_not_found"}}' >&2
      exit 1
    fi
    ;;
  "agent get")
    if [ "${3:-}" = p-new ] && [ -e "$spawned" ]; then
      printf '%s\n' '{"result":{"agent":{"agent_status":"idle"}}}'
    else
      printf '%s\n' '{"error":{"code":"agent_not_found"}}' >&2
      exit 1
    fi
    ;;
  "pane close")
    [ "${3:-}" = p-old ] && : > "$killed"
    ;;
  "pane run"|"pane send-text"|"pane send-keys"|"tab close")
    ;;
  *)
    exit 1
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/herdr"
}

# make_fake_herdr <fakebin> <live-pane> [odd-status-pane]: `herdr pane get
# <pane>` succeeds only for the given pane id - the exact primitive
# fm_backend_target_exists uses for a herdr endpoint liveness read. An
# optional second pane id answers with exit 4, the shape backend probes
# produce for a gone surface without normalising to 1 (jq -e on empty input,
# orca's ok:false, a missing tmux binary). No version/server-start calls: a
# liveness check must never auto-start a server (fm-backend.sh's contract).
make_fake_herdr() {
  local fakebin=$1 live=$2 odd=${3:-}
  cat > "$fakebin/herdr" <<SH
#!/usr/bin/env bash
set -u
if [ "\${1:-}" = pane ] && [ "\${2:-}" = get ]; then
  [ -n "$odd" ] && [ "\${3:-}" = "$odd" ] && exit 4
  [ "\${3:-}" = "$live" ] && exit 0
  exit 1
fi
exit 1
SH
  chmod +x "$fakebin/herdr"
}

# make_fake_herdr_deadly_read <fakebin> <live-pane> <kill-pane>: like
# make_fake_herdr, but `pane get <kill-pane>` KILLs the shell running the
# endpoint read. The read's shell is the fake's grandparent (fm_backend_herdr_cli's
# stderr-capture subshell sits in between), so the fake walks one /proc hop
# above $PPID. This is the digest-death shape: a per-task herdr liveness
# read whose process died mid-read, which used to take the whole
# session-start digest with it.
make_fake_herdr_deadly_read() {
  local fakebin=$1 live=$2 killpane=$3
  cat > "$fakebin/herdr" <<SH
#!/usr/bin/env bash
set -u
if [ "\${1:-}" = pane ] && [ "\${2:-}" = get ]; then
  if [ "\${3:-}" = "$killpane" ]; then
    read_shell=\$(sed 's/^[^)]*) //' /proc/\$PPID/stat 2>/dev/null | awk '{print \$2}')
    kill -KILL "\$read_shell" 2>/dev/null
    exit 0
  fi
  [ "\${3:-}" = "$live" ] && exit 0
  exit 1
fi
exit 1
SH
  chmod +x "$fakebin/herdr"
}

# make_fake_herdr_hanging_read <fakebin> <live-pane> <hang-pane>: like
# make_fake_herdr, but `pane get <hang-pane>` never returns - the backend-CLI
# hang shape the per-task read bound must turn into an error line.
make_fake_herdr_hanging_read() {
  local fakebin=$1 live=$2 hangpane=$3
  cat > "$fakebin/herdr" <<SH
#!/usr/bin/env bash
set -u
if [ "\${1:-}" = pane ] && [ "\${2:-}" = get ]; then
  [ "\${3:-}" = "$hangpane" ] && sleep 300
  [ "\${3:-}" = "$live" ] && exit 0
  exit 1
fi
exit 1
SH
  chmod +x "$fakebin/herdr"
}

# harness_marker returns before FM_PI_HARNESS. detect_own then keeps a comm ancestor of another family, so a Cursor shell reports plain pi for a pi-signed fixture.
run_session_start() {
  local home=$1 root=$2 path=$3 pi_harness=${4:-}
  if [ -n "$pi_harness" ]; then
    env -u CLAUDECODE -u GROK_AGENT \
      -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GEMINI_CLI \
      -u ATLASSIAN_AGENT_TYPE -u ROVODEV_CLI -u FM_OMP_HARNESS \
      PI_CODING_AGENT=true FM_PI_HARNESS="$pi_harness" \
      FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$path" \
      "$SESSION_START"
  else
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
      -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GEMINI_CLI \
      -u ATLASSIAN_AGENT_TYPE -u ROVODEV_CLI -u FM_OMP_HARNESS \
      FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$path" \
      "$SESSION_START"
  fi
}

run_pi_session_start() {  # <home> <root> <path> [fm-session-start args...]
  local home=$1 root=$2 path=$3
  shift 3
  env -u CLAUDECODE -u GROK_AGENT PI_CODING_AGENT=true FM_PI_HARNESS=pi \
    FM_FAKE_HARNESS_PID="$SESSION_START_TEST_HARNESS_PID" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$path" \
    "$SESSION_START" "$@"
}

run_named_harness_session_start() {  # <harness> <home> <root> <path> [fm-session-start args...]
  local harness=$1 home=$2 root=$3 path=$4
  shift 4
  env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_FAKE_HARNESS="$harness" FM_FAKE_HARNESS_PID="$SESSION_START_TEST_HARNESS_PID" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$path" \
    "$SESSION_START" "$@"
}

# prepare_session_start_secondmate <name>: a throwaway main home and Pi
# secondmate home wired to the real spawn implementation through the fixture
# root. Echoes root|home|fakebin|mate|log|spawned.
prepare_session_start_secondmate() {
  local name=$1 rec root home fakebin w mate log spawned id=$SESSION_START_SECOND_MATE_ID
  rec=$(new_world "$name")
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  w=${root%/root}
  mate="$w/secondmate-$id"
  log="$w/tmux.log"
  spawned="$w/tmux.spawned"
  mkdir -p "$mate/bin" "$mate/data" "$mate/state" "$mate/config" "$mate/projects"
  printf '%s\n' "$id" > "$mate/.fm-secondmate-home"
  printf '# Firstmate\n' > "$mate/AGENTS.md"
  printf 'Second mate charter.\n' > "$mate/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$mate/.gitignore"
  git -C "$mate" init -q -b main
  printf '%s\n' pi > "$home/config/secondmate-harness"
  printf '%s\n' manual > "$home/config/backlog-backend"
  touch "$home/state/.last-watcher-beat"
  {
    printf 'window=firstmate:fm-%s\n' "$id"
    printf 'kind=secondmate\n'
    printf 'harness=pi\n'
    printf 'home=%s\n' "$mate"
  } > "$home/state/$id.meta"
  ln -s "$ROOT/bin" "$root/bin"
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  fm_fake_exit0 "$fakebin" pi
  make_fake_tmux_secondmate_recovery "$fakebin"
  : > "$log"
  printf '%s|%s|%s|%s|%s|%s\n' "$root" "$home" "$fakebin" "$mate" "$log" "$spawned"
}

run_session_start_secondmate() {
  local root=$1 home=$2 fakebin=$3 mate=$4 log=$5 spawned=$6 mode=$7
  TMUX='' FM_BACKEND=tmux FM_FAKE_TMUX_MODE="$mode" FM_FAKE_TMUX_LOG="$log" \
    FM_FAKE_TMUX_SPAWNED="$spawned" FM_FAKE_SECOND_MATE_HOME="$mate" \
    FM_FAKE_SECOND_MATE_ID="$SESSION_START_SECOND_MATE_ID" \
    FM_FAKE_HARNESS_PID=$$ \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH"
}

prepare_session_start_herdr_secondmate() {
  local name=$1 rec root home fakebin w mate log state id=$SESSION_START_HERDR_SECOND_MATE_ID
  rec=$(new_world "$name")
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  w=${root%/root}
  mate="$w/secondmate-$id"
  log="$w/herdr.log"
  state="$w/herdr.state"
  mkdir -p "$mate/bin" "$mate/data" "$mate/state" "$mate/config" "$mate/projects"
  printf '%s\n' "$id" > "$mate/.fm-secondmate-home"
  printf '# Firstmate\n' > "$mate/AGENTS.md"
  printf 'Second mate charter.\n' > "$mate/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$mate/.gitignore"
  git -C "$mate" init -q -b main
  printf '%s\n' herdr > "$home/config/backend"
  printf '%s\n' pi > "$home/config/secondmate-harness"
  printf '%s\n' manual > "$home/config/backlog-backend"
  touch "$home/state/.last-watcher-beat"
  {
    printf 'window=default:p-old\n'
    printf 'kind=secondmate\n'
    printf 'harness=pi\n'
    printf 'home=%s\n' "$mate"
    printf 'backend=herdr\n'
    printf 'herdr_session=default\n'
    printf 'herdr_workspace_id=ws1\n'
    printf 'herdr_tab_id=t-old\n'
    printf 'herdr_pane_id=p-old\n'
  } > "$home/state/$id.meta"
  ln -s "$ROOT/bin" "$root/bin"
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  fm_fake_exit0 "$fakebin" pi
  make_fake_herdr_secondmate_recovery "$fakebin"
  : > "$log"
  printf '%s|%s|%s|%s|%s|%s\n' "$root" "$home" "$fakebin" "$mate" "$log" "$state"
}

run_session_start_herdr_secondmate() {
  local root=$1 home=$2 fakebin=$3 mate=$4 log=$5 state=$6
  FM_BACKEND=herdr FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_STATE="$state" \
    FM_FAKE_SECOND_MATE_ID="$SESSION_START_HERDR_SECOND_MATE_ID" \
    FM_FAKE_HARNESS_PID=$$ \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH"
}

# wait_for_network_stage <home> <root> [seconds]
# Block until the deferred network stage this home's session start launched has
# published. Only a TEST does this: the digest itself is required never to wait,
# which is exactly why the sweeps it used to run inline have to be re-asserted
# here instead of straight off the digest's own output.
wait_for_network_stage() {
  local home=$1 root=$2 limit=${3:-30}
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" \
    "$ROOT/bin/fm-startup-network.sh" wait "$limit"
}

wait_for_network_wake() {
  local home=$1 limit=${2:-30} waited=0
  while ! grep -Fq $'check\tstartup-network' "$home/state/.wake-queue" 2>/dev/null \
    && [ "$waited" -lt "$limit" ]; do
    sleep 1
    waited=$((waited + 1))
  done
  grep -Fq $'check\tstartup-network' "$home/state/.wake-queue" 2>/dev/null
}

network_stage_report() {
  local home=$1 root=$2
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" "$ROOT/bin/fm-startup-network.sh" report
}

hash_file_for_test() {
  local file=$1
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print "sha256:" $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print "sha256:" $1}'
  else
    cksum "$file" | awk '{print "cksum:" $1 ":" $2}'
  fi
}

install_pi_turnend_extension_fixture() {
  local root=$1
  mkdir -p "$root/.pi/extensions"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$root/.pi/extensions/fm-primary-turnend-guard.ts"
}

install_pi_watch_extension_fixture() {
  local root=$1
  mkdir -p "$root/.pi/extensions"
  cp "$ROOT/.pi/extensions/fm-primary-pi-watch.ts" "$root/.pi/extensions/fm-primary-pi-watch.ts"
}

write_pi_watch_loaded_marker() {
  local home=$1 root=$2 pid=$3 version
  version=$(hash_file_for_test "$root/.pi/extensions/fm-primary-pi-watch.ts")
  printf '%s\n%s\ngeneration=1 phase=active\n' "$version" "$pid" > "$home/state/.pi-watch-extension-loaded"
}

write_pi_turnend_loaded_marker() {
  local home=$1 root=$2 pid=$3 version
  version=$(hash_file_for_test "$root/.pi/extensions/fm-primary-turnend-guard.ts")
  printf '%s\n%s\n' "$version" "$pid" > "$home/state/.pi-turnend-extension-loaded"
}

write_pi_loaded_markers() {
  local home=$1 root=$2 pid=$3
  write_pi_watch_loaded_marker "$home" "$root" "$pid"
  write_pi_turnend_loaded_marker "$home" "$root" "$pid"
}

install_omp_extension_fixtures() {
  local root=$1
  mkdir -p "$root/.omp/extensions"
  cp "$ROOT/.omp/extensions/fm-primary-omp-watch.ts" "$root/.omp/extensions/fm-primary-omp-watch.ts"
  cp "$ROOT/.omp/extensions/fm-primary-turnend-guard.ts" "$root/.omp/extensions/fm-primary-turnend-guard.ts"
}

write_omp_loaded_markers() {
  local home=$1 root=$2 pid=$3 version
  version=$(hash_file_for_test "$root/.omp/extensions/fm-primary-omp-watch.ts")
  printf '%s\n%s\n' "$version" "$pid" > "$home/state/.omp-watch-extension-loaded"
  version=$(hash_file_for_test "$root/.omp/extensions/fm-primary-turnend-guard.ts")
  printf '%s\n%s\n' "$version" "$pid" > "$home/state/.omp-turnend-extension-loaded"
}

# --- context digest: absent vs empty vs present -----------------------------

test_pr_follow_guidance_is_opt_in() {
  local rec root home fakebin holder_pid disabled enabled restored guidance
  rec=$(new_world pr-follow-guidance)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  sleep 300 &
  holder_pid=$!
  printf '%s\n' "$holder_pid" > "$home/state/.lock"

  disabled=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  touch "$home/config/pr-follow"
  enabled=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  rm "$home/config/pr-follow"
  restored=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  guidance="PR following is enabled: for follow or unfollow requests, read $root/docs/configuration.md (Explicit PR follows)."
  assert_not_contains "$disabled" "$guidance" "an unconfigured home gained follow instructions"
  assert_contains "$enabled" "$guidance" "an opted-in home cannot discover follow instructions"
  [ "$(printf '%s\n' "$enabled" | grep -Fxc "$guidance")" = 1 ] || fail 'follow guidance was repeated'
  [ "$(printf '%s\n' "$enabled" | grep -Fxv "$guidance")" = "$disabled" ] || fail 'opting in changed unrelated digest bytes'
  [ "$restored" = "$disabled" ] || fail 'removing the opt-in did not restore the original digest bytes'
  pass 'follow instructions add exactly one digest line only while the home opts in'
}

test_context_digest_absent_empty_present() {
  local rec root home fakebin out
  rec=$(new_world context-digest)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  printf '%s\n' '- demo [no-mistakes] - a demo project (added 2026-07-01)' > "$home/data/projects.md"
  : > "$home/data/captain.md"
  # secondmates.md, captain-shared.md, and learnings.md deliberately absent

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  jq -e --arg home "$home" '
    .schema == "fm-secondmate-home-summary.v1"
    and .home == $home
    and (.generated_epoch | type) == "number"
  ' "$home/state/home-summary.json" >/dev/null \
    || fail "a locked session start did not publish the home summary ledger"
  assert_contains "$out" "data/projects.md" "digest did not label the projects.md section"
  assert_contains "$out" "projects: demo" "digest did not print the project name"
  assert_contains "$out" "WITHHELD projects lines :: sed -n p " "digest did not name how to read the project registry"
  assert_contains "$out" "fm-role: user (default)" "digest did not report the home's firstmate-repository role"

  assert_contains "$out" "data/captain.md" "digest did not label the captain.md section"
  assert_contains "$out" "data/captain-shared.md (shared, main-authoritative, read-only in secondmate homes)" \
    "digest did not label the shared captain section"

  assert_contains "$out" "data/secondmates.md" "digest did not label the secondmates.md section"
  assert_contains "$out" "data/learnings.md" "digest did not label the learnings.md section"

  # Exactly four context ABSENT markers (secondmates.md, captain-shared.md,
  # learnings.md; backlog.md is covered by its own test) - and the
  # present-but-empty captain.md must NOT print ABSENT.
  absent_count=$(printf '%s\n' "$out" | grep -c '^ABSENT$')
  [ "$absent_count" -eq 4 ] || fail "expected 4 ABSENT markers (secondmates.md, captain-shared.md, learnings.md, backlog.md), got $absent_count: $out"

  cap_section=$(printf '%s\n' "$out" | awk '/^data\/captain\.md$/{flag=1;next}/^data\//{flag=0}flag')
  assert_contains "$cap_section" "(present, empty)" "empty-but-present captain.md was not distinguished from ABSENT"

  pass "context digest distinguishes ABSENT, empty-but-present, and populated files"
}

# --- lock refusal: read-only path --------------------------------------------

test_lock_refusal_read_only_path() {
  local rec root home fakebin holder_pid out status
  rec=$(new_world lock-refusal)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  # A live secondmate meta with a window pointed at nothing real - if the
  # bootstrap sweep's secondmate_sync ran (a MUTATING step), it would try to
  # fast-forward this "home" and/or report a SECONDMATE_SYNC/NUDGE_SECONDMATES
  # line. Absence of any such line is this test's proof that
  # FM_BOOTSTRAP_DETECT_ONLY=1 actually suppressed the mutating sweep.
  mkdir -p "$home/other-secondmate/state"
  fm_write_secondmate_meta "$home/state/sm-x.meta" "$home/other-secondmate" "firstmate:fm-sm-x" alpha
  append_wake "$home/state" signal sm-x "done: surfaced before refusal" || fail "seed wake failed"
  git -C "$root" checkout -q -B fm/read-only-tangle

  sleep 300 &
  holder_pid=$!
  printf '%s\n' "$holder_pid" > "$home/state/.lock"

  status=0
  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  expect_code 0 "$status" "fm-session-start.sh must exit 0 even on a lock refusal"
  assert_contains "$out" "READ-ONLY SESSION" "read-only banner missing on lock refusal"
  assert_contains "$out" "another live firstmate session holds the lock" "read-only banner did not surface fm-lock.sh's own error text"
  assert_contains "$out" "Skipping every mutating step" "read-only banner did not explain what was skipped"
  assert_contains "$out" "skipped (read-only session)" "wake-queue section did not report itself skipped"
  assert_contains "$out" "WATCHER DOWN - SUPERVISION IS OFF" "read-only guard did not surface watcher-liveness alarm"
  assert_contains "$out" "queued wakes pending - left untouched because this session lacks verified fleet-lock ownership" "read-only guard did not leave queued wakes untouched without verified lock ownership"
  assert_contains "$out" "TANGLE: primary checkout on feature branch 'fm/read-only-tangle'" "read-only bootstrap did not surface the tangle diagnostic"
  assert_contains "$out" "read-only session must leave restore work" "read-only tangle diagnostic did not explain restore ownership"
  assert_contains "$out" "Stay read-only: do not arm" "read-only next step did not block direct watcher repair"
  assert_not_contains "$out" "drain them with bin/fm-wake-drain.sh" "read-only guard printed a mutating drain instruction"
  assert_not_contains "$out" "After draining queued wakes" "read-only guard printed a drain-then-rearm instruction"
  assert_not_contains "$out" "run bin/fm-watch-arm.sh" "read-only guard printed a mutating watcher-arm instruction"
  assert_not_contains "$out" "git -C $root checkout main" "read-only bootstrap printed a state-changing checkout remediation"

  # Detect-only bootstrap diagnostics still ran (the fakebin's PATH excludes
  # tasks-axi, so bootstrap's own read-only tool-detection line fires
  # deterministically regardless of what is installed on the test host).
  assert_contains "$out" "MISSING: tasks-axi (install:" "detect-only bootstrap diagnostics did not run on the read-only path"

  # The mutating secondmate sweep must NOT have run: no SECONDMATE_SYNC/
  # NUDGE_SECONDMATES line, and the sowed secondmate meta's target dir is
  # untouched (fm-ff-lib would have tried to fast-forward it otherwise).
  assert_not_contains "$out" "SECONDMATE_SYNC" "mutating secondmate sweep ran during a lock refusal"
  assert_not_contains "$out" "NUDGE_SECONDMATES" "mutating secondmate sweep ran during a lock refusal"

  # The rest of the digest (read-only-safe) still completed.
  assert_contains "$out" "FLEET STATE" "fleet-state digest section missing on the read-only path"
  assert_contains "$out" "NEXT STEP" "closing reminder missing on the read-only path"

  pass "a lock refusal prints a loud read-only banner, skips every mutating step, and still completes the digest"
}

test_lock_write_failure_read_only_path() {
  local rec root home fakebin out status
  rec=$(new_world lock-write-failure)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  append_wake "$home/state" signal task-a "done: must remain queued" || fail "seed wake failed"
  chmod 0500 "$home/state"

  status=0
  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?
  chmod 0700 "$home/state"

  expect_code 0 "$status" "fm-session-start.sh must exit 0 when lock publication fails"
  assert_contains "$out" "cannot write session lock" "lock publication failure was not surfaced"
  assert_contains "$out" "READ-ONLY SESSION" "lock publication failure did not force a read-only session"
  assert_contains "$out" "FLEET LOCK OWNERSHIP WAS NOT VERIFIED" "lock publication failure was misreported as a live holder"
  assert_contains "$out" "lacks verified fleet-lock ownership" "lock publication failure did not explain why queued wakes remain untouched"
  assert_not_contains "$out" "ANOTHER LIVE FIRSTMATE SESSION HOLDS THE FLEET LOCK" "lock publication failure falsely claimed a live lock holder"
  [ -s "$home/state/.wake-queue" ] || fail "lock publication failure allowed the wake queue to mutate"

  pass "session start stays read-only when lock ownership cannot be published"
}

test_trace_context_effective_state_is_frozen_after_lock() {
  local rec root home fakebin out frozen
  rec=$(new_world trace-context-session-state)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  : > "$home/config/trace-context"

  FM_TRACE_CONTEXT=off run_session_start "$home" "$root" "$fakebin:$BASE_PATH" >/dev/null
  [ "$(awk '{print $2}' "$home/state/.trace-context-effective")" = off ] \
    || fail "session start must freeze an env-off override over a present config flag"

  rm "$home/config/trace-context"
  FM_TRACE_CONTEXT=on run_session_start "$home" "$root" "$fakebin:$BASE_PATH" >/dev/null
  [ "$(awk '{print $2}' "$home/state/.trace-context-effective")" = on ] \
    || fail "a new session start must freeze an env-on override over an absent config flag"
  frozen=$(cat "$home/state/.trace-context-effective")

  sleep 300 &
  holder_pid=$!
  printf '%s\n' "$holder_pid" > "$home/state/.lock"
  out=$(FM_TRACE_CONTEXT=off run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true
  assert_contains "$out" "READ-ONLY SESSION" "trace-context refusal fixture did not enter read-only mode"
  [ "$(cat "$home/state/.trace-context-effective")" = "$frozen" ] \
    || fail "a lock-refused session must not mutate the frozen trace-context state"

  pass "locked session start freezes trace context and lock refusal leaves it unchanged"
}

# Wait until <dir> holds <count> entries. Forty workers poll this at once, so
# the count is a builtin glob rather than a find pipeline (no process per
# poll), and the wait ends early once the directory is gone, the suite has
# died, or FM_TEST_STUB_MAX_BLOCK_SECONDS has passed, so an interrupted run
# cannot leave forty pollers spinning under init.
lock_concurrency_barrier() {  # <dir> <count>
  local dir=$1 want=$2 start=$SECONDS entries
  while [ -d "$dir" ] && kill -0 "$FM_TEST_SUITE_PID" 2>/dev/null \
    && [ $((SECONDS - start)) -lt "$FM_TEST_STUB_MAX_BLOCK_SECONDS" ]; do
    entries=("$dir"/*)
    [ -e "${entries[0]}" ] || entries=()
    [ "${#entries[@]}" -lt "$want" ] || return 0
    sleep 0.05
  done
  return 1
}

test_session_lock_concurrent_single_winner() {
  local rec root home fakebin ready completed winners pids i pid count
  rec=$(new_world lock-concurrency)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  ready="$home/ready"
  completed="$home/done"
  winners="$home/winners"
  mkdir -p "$ready" "$completed"
  : > "$winners"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
pid=
previous=
for argument in "$@"; do
  [ "$previous" = -p ] && pid=$argument
  previous=$argument
done
case "$*" in
  *"comm="*)
    if [ -f "$FM_FAKE_LOCK_STATE/harness-$pid" ]; then
      printf '%s\n' /usr/local/bin/claude
    else
      printf '%s\n' /bin/bash
    fi
    ;;
  *"args="*)
    if [ -f "$FM_FAKE_LOCK_STATE/harness-$pid" ]; then
      printf '%s\n' claude
    else
      printf '%s\n' bash
    fi
    ;;
  *"ppid="*) printf '%s\n' "$FM_FAKE_HARNESS_PID" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/ps"

  pids=
  i=1
  while [ "$i" -le 40 ]; do
    (
      harness_pid=$(sh -c 'printf "%s\n" "$PPID"')
      : > "$home/state/harness-$harness_pid"
      : > "$ready/$i"
      lock_concurrency_barrier "$ready" 40
      if FM_HOME="$home" FM_FAKE_LOCK_STATE="$home/state" \
        FM_FAKE_HARNESS_PID="$harness_pid" PATH="$fakebin:$BASE_PATH" \
        "$ROOT/bin/fm-lock.sh" >/dev/null 2>&1; then
        printf '%s\n' "$harness_pid" >> "$winners"
      fi
      : > "$completed/$i"
      lock_concurrency_barrier "$completed" 40
    ) &
    pids="$pids $!"
    i=$((i + 1))
  done
  for pid in $pids; do
    wait "$pid" 2>/dev/null || true
  done
  count=$(awk 'NF { count++ } END { print count + 0 }' "$winners")
  [ "$count" -eq 1 ] || fail "concurrent session-lock acquisition produced $count winners"

  pass "concurrent session-lock acquisition admits exactly one live harness"
}

# --- output ordering ----------------------------------------------------------

test_output_ordering_diagnostics_lead() {
  local rec root home fakebin out lock_line boot_line wake_line
  local context_line fleet_line next_line inventory_line missing_line header_line
  rec=$(new_world ordering)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  # Force a MISSING diagnostic line so the bootstrap section is non-trivial.
  rm -f "$fakebin/node"

  printf 'window=fm-sess:w1\nkind=ship\n' > "$home/state/task-a.meta"
  printf 'Captain memory that may be truncated away safely.\n' > "$home/data/captain.md"

  out=$(run_session_start "$home" "$root" "$fakebin:$(fm_test_base_path_sans "$BASE_PATH" node)")

  header_line=$(printf '%s\n' "$out" | grep -n 'withheld sections are named inline' | head -1 | cut -d: -f1)
  lock_line=$(printf '%s\n' "$out" | grep -n '^LOCK$' | head -1 | cut -d: -f1)
  boot_line=$(printf '%s\n' "$out" | grep -n '^BOOTSTRAP$' | head -1 | cut -d: -f1)
  wake_line=$(printf '%s\n' "$out" | grep -n '^WAKE QUEUE$' | head -1 | cut -d: -f1)
  context_line=$(printf '%s\n' "$out" | grep -n '^CONTEXT$' | head -1 | cut -d: -f1)
  fleet_line=$(printf '%s\n' "$out" | grep -n '^FLEET STATE$' | head -1 | cut -d: -f1)
  next_line=$(printf '%s\n' "$out" | grep -n '^NEXT STEP$' | head -1 | cut -d: -f1)
  inventory_line=$(printf '%s\n' "$out" | grep -n '^task-a kind=' | head -1 | cut -d: -f1)

  if [ -z "$header_line" ] || [ -z "$lock_line" ] || [ -z "$boot_line" ] || [ -z "$wake_line" ] \
    || [ -z "$context_line" ] || [ -z "$fleet_line" ] \
    || [ -z "$next_line" ] || [ -z "$inventory_line" ]; then
    fail "one or more section headers missing from digest: $out"
  fi

  [ "$header_line" -lt "$lock_line" ] || fail "the part header did not precede LOCK"
  [ "$lock_line" -lt "$boot_line" ] || fail "LOCK did not precede BOOTSTRAP"
  [ "$boot_line" -lt "$wake_line" ] || fail "BOOTSTRAP did not precede WAKE QUEUE"
  [ "$wake_line" -lt "$fleet_line" ] || fail "WAKE QUEUE did not precede FLEET STATE"
  [ "$fleet_line" -lt "$context_line" ] || fail "FLEET STATE did not precede CONTEXT"
  [ "$context_line" -lt "$next_line" ] || fail "CONTEXT did not precede NEXT STEP"
  [ "$inventory_line" -lt "$context_line" ] \
    || fail "the live-task row was buried behind the context lines"
  assert_contains "$out" "Captain memory that may be truncated away safely." \
    "the ordering fixture did not print captain preferences"
  assert_contains "$out" "Full protocol: bin/fm-supervision-instructions.sh --harness claude " \
    "Claude startup did not keep the short supervision block and its pointer"
  assert_not_contains "$out" "4. On the one" \
    "Claude startup printed supervision steps past the brief cut"

  missing_line=$(printf '%s\n' "$out" | grep -n 'MISSING: node' | head -1 | cut -d: -f1)
  [ -n "$missing_line" ] || fail "MISSING diagnostic did not appear at all"
  [ "$missing_line" -lt "$fleet_line" ] || fail "actionable MISSING diagnostic was buried after the bulk fleet-state digest"

  pass "digest sections are ordered safety-preamble first, live fleet state before curated memory"
}

test_startup_names_preview_and_absent_parts() {
  local rec root home fakebin out
  rec=$(new_world preview-lines)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "If this message reached you as a truncated preview, read the full output file the harness named before any other action." \
    "startup did not name a truncated preview"
  assert_contains "$out" "If preferences are absent, read data/captain-shared.md and data/captain.md now." \
    "startup did not name the preferences files"
  assert_contains "$out" "If the learnings message is absent, read data/learnings.md now." \
    "startup did not name the learnings file"
  assert_not_contains "$out" "READ-ONCE CONTRACT" \
    "startup still prints the old read-once section"

  pass "startup names a truncated preview and the files a missing part would have carried"
}

test_herdr_backend_diagnostics_follow_real_session_start() {
  local mode rec root home fakebin mask out
  for mode in configured autodetected; do
    rec=$(new_world "herdr-$mode")
    IFS='|' read -r root home fakebin <<EOF
$rec
EOF
    make_fake_toolchain "$fakebin"
    make_fake_ps_claude "$fakebin"
    rm -f "$fakebin/tmux"
    fm_fake_exit0 "$fakebin" herdr jq
    printf '%s\n' manual > "$home/config/backlog-backend"
    mask="$home/mask-tmux.bash"
    cat > "$mask" <<'SH'
command() {
  if [ "${1:-}" = -v ] && [ "${2:-}" = tmux ]; then
    return 1
  fi
  builtin command "$@"
}
SH
    if [ "$mode" = configured ]; then
      printf '%s\n' herdr > "$home/config/backend"
      out=$(TMUX='' HERDR_ENV='' BASH_ENV="$mask" run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
      assert_not_contains "$out" "NOTICE: auto-detected herdr runtime" \
        "an explicit Herdr home should not be reported as auto-detected"
    else
      out=$(TMUX='' HERDR_ENV=1 BASH_ENV="$mask" run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
      assert_not_contains "$out" "NOTICE: auto-detected herdr runtime" \
        "session start should keep verified Herdr runtime auto-detection silent"
    fi
    assert_contains "$out" "SESSION START - $home" "the real session-start path did not run in the throwaway home"
    assert_not_contains "$out" "MISSING: tmux" "Herdr session start falsely required masked tmux"
    assert_not_contains "$out" "MISSING: herdr" "Herdr session start missed its available session CLI"
    assert_not_contains "$out" "MISSING: jq" "Herdr session start missed its available JSON dependency"
    assert_not_contains "$out" "MISSING: treehouse" "Herdr session start missed its available worktree provider"
  done
  pass "session start: configured and auto-detected Herdr homes never require tmux"
}

# --- status tail bounding -----------------------------------------------------

test_status_tail_bounding() {
  local rec root home fakebin out row
  rec=$(new_world status-tail)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_tmux "$fakebin" "fm-sess:live"

  printf 'window=fm-sess:live\nkind=ship\n' > "$home/state/task-a.meta"
  printf 'working: step 1\nworking: step 2\nworking: step 3\nworking: step 4\nworking: step 5\nworking: step 6\nworking [at=1]: step 7\n' \
    > "$home/state/task-a.status"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  row=$(printf '%s\n' "$out" | grep '^task-a kind=' | head -1)
  [ -n "$row" ] || fail "the fleet row for task-a was missing: $out"
  assert_contains "$row" "last=working" "the fleet row did not keep the latest status state"
  assert_contains "$out" "Records: state/<id>.meta and state/<id>.status" "the fleet block did not name the status files"
  assert_not_contains "$out" "working: step 1" "the fleet row dumped an older status line"
  assert_not_contains "$out" "step 7" "the fleet row dumped the status note"

  pass "a fleet row keeps the latest status state and the status path, not the tail"
}

# The fleet row reads the verb and [at=] stamp through bin/fm-classify-lib.sh:
# a stamp in the note, a duplicate stamp, or a future stamp is unknown time,
# and a line without a recognized status verb prints last=-.
test_fleet_row_status_fields_use_owner_grammar() {
  local rec root home fakebin out row
  rec=$(new_world fleet-row-grammar)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_tmux "$fakebin" "fm-sess:live"

  printf 'window=fm-sess:live\nkind=ship\n' > "$home/state/task-note.meta"
  printf 'done:merged relayed [at=1]\n' > "$home/state/task-note.status"
  printf 'window=fm-sess:live\nkind=ship\n' > "$home/state/task-dup.meta"
  printf 'working [at=1] [at=2]: step\n' > "$home/state/task-dup.status"
  printf 'window=fm-sess:live\nkind=ship\n' > "$home/state/task-future.meta"
  printf 'working [at=%s]: step\n' "$(( $(date +%s) + 3600 ))" > "$home/state/task-future.status"
  printf 'window=fm-sess:live\nkind=ship\n' > "$home/state/task-ok.meta"
  printf 'working [at=%s]: step\n' "$(( $(date +%s) - 30 ))" > "$home/state/task-ok.status"
  printf 'window=fm-sess:live\nkind=ship\n' > "$home/state/task-prose.meta"
  printf 'Rebasing onto main now\n' > "$home/state/task-prose.status"
  printf 'window=fm-sess:live\nkind=ship\n' > "$home/state/task-ci.meta"
  printf 'waiting on ci: run 3\n' > "$home/state/task-ci.status"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  row=$(printf '%s\n' "$out" | grep '^task-note kind=' | head -1)
  assert_contains "$row" "last=done age=- " "a done:merged row or a note stamp leaked into the fleet row"
  row=$(printf '%s\n' "$out" | grep '^task-dup kind=' | head -1)
  assert_contains "$row" "last=working age=- " "a duplicate stamp gave a fleet row age"
  row=$(printf '%s\n' "$out" | grep '^task-future kind=' | head -1)
  assert_contains "$row" "last=working age=- " "a future stamp gave a fleet row age"
  row=$(printf '%s\n' "$out" | grep '^task-ok kind=' | head -1)
  assert_contains "$row" "last=working age=3" "a well-formed stamp lost its fleet row age"
  row=$(printf '%s\n' "$out" | grep '^task-prose kind=' | head -1)
  assert_contains "$row" "last=- age=- " "a prose-only status line leaked into the fleet row"
  row=$(printf '%s\n' "$out" | grep '^task-ci kind=' | head -1)
  assert_contains "$row" "last=- age=- " "an unrecognized verb leaked into the fleet row"

  pass "a fleet row reads the status verb and stamp through the owner grammar"
}

# A fleet row is in the never-cut set: its open decision keys come last, and in a read-only session the row is the only place the
# keys appear. A long PR URL plus two run-scoped keys must not push them off.
test_fleet_row_is_never_cut() {
  local rec root home fakebin out pr row
  rec=$(new_world fleet-row-uncut)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_tmux "$fakebin" "fm-sess:live"

  pr="https://example.invalid/$(awk 'BEGIN { while (i++ < 200) printf "w" }')"
  printf 'window=fm-sess:live\nkind=ship\npr=%s\nremote_host=build-box\n' "$pr" > "$home/state/task-cap.meta"
  {
    printf 'needs-decision [key=nm-01m4nv304ctj1efpvckk8xaa7g-review]: pick one\n'
    printf 'needs-decision [key=nm-01m4nv304ctj1efpvckk8xaa7g-push]: confirm push\n'
  } > "$home/state/task-cap.status"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  row=$(printf '%s\n' "$out" | grep '^task-cap kind=' | head -1)
  [ -n "$row" ] || fail "the long fleet row was missing: $out"
  assert_not_contains "$row" "[truncated]" "a fleet row was cut"
  assert_contains "$row" "pr=$pr " "the fleet row lost its PR URL"
  assert_contains "$row" "nm-01m4nv304ctj1efpvckk8xaa7g-review" "the fleet row lost the first decision key"
  assert_contains "$row" "nm-01m4nv304ctj1efpvckk8xaa7g-push" "the fleet row lost the second decision key"
  case "$row" in
    *" decisions=nm-01m4nv304ctj1efpvckk8xaa7g-review,nm-01m4nv304ctj1efpvckk8xaa7g-push") ;;
    *) fail "the fleet row did not end with its decision keys: $row" ;;
  esac
  assert_not_contains "$row" "pick one" "the fleet row dumped the status note"

  pass "a fleet row prints whole, with every decision key"
}

test_orphan_status_logs_are_printed() {
  local rec root home fakebin out matched_count
  rec=$(new_world orphan-status)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  printf 'kind=ship\n' > "$home/state/task-a.meta"
  printf 'working: surfaced once\n' > "$home/state/task-a.status"
  printf 'working: orphan step 1\nworking: orphan step 2\nworking: orphan step 3\nworking: orphan step 4\nworking: orphan step 5\nworking: orphan step 6\n' \
    > "$home/state/task-orphan.status"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "Orphan status logs: 1" "digest did not count the orphan status log"
  assert_contains "$out" "state/<id>.status with no matching state/<id>.meta" \
    "digest did not say where an orphan status log lives"
  assert_not_contains "$out" "working: orphan step 6" "orphan status tail was printed"
  assert_not_contains "$out" "working: orphan step 1" "orphan status tail was printed"
  assert_contains "$out" "task-a kind=" "the task that still has meta lost its fleet row"
  assert_not_contains "$out" "working: surfaced once" "a matched status log dumped its tail"

  matched_count=$(printf '%s\n' "$out" | grep -c '^task-a kind=')
  [ "$matched_count" -eq 1 ] || fail "matched fleet row was printed $matched_count times: $out"

  pass "orphan status logs are counted, and status tails are not printed"
}

# --- session-start secondmate recovery boundary -----------------------------

test_session_start_relaunches_missing_pi_secondmate() {
  local rec root home fakebin mate log spawned out first_calls second_calls
  rec=$(prepare_session_start_secondmate secondmate-missing-pi)
  IFS='|' read -r root home fakebin mate log spawned <<EOF
$rec
EOF

  out=$(run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" missing)

  # The relaunch now runs off the blocking path, so the digest's own liveness
  # read may legitimately still show the pre-relaunch endpoint. What must NOT
  # happen is silence: the section names the relaunch as either done or not yet
  # confirmed.
  assert_contains "$out" "NETWORK CHECKS" "the digest lost its deferred network-check section"
  assert_contains "$out" "dead-secondmate relaunch" \
    "the digest never accounted for the dead-secondmate relaunch"

  wait_for_network_stage "$home" "$root" \
    || fail "the deferred network stage never published: $(network_stage_report "$home" "$root")"

  assert_not_contains "$(network_stage_report "$home" "$root")" "SECONDMATE_LIVENESS:" \
    "successful missing-window recovery should stay non-actionable"
  assert_contains "$(cat "$log")" "new-window" "the deferred stage did not relaunch the missing Pi secondmate"
  assert_not_contains "$(cat "$log")" "kill-window" "the deferred stage tried to kill an already-absent window"
  assert_grep 'harness=pi' "$home/state/$SESSION_START_SECOND_MATE_ID.meta" \
    "the real respawn path did not preserve the Pi harness: $(cat "$home/state/$SESSION_START_SECOND_MATE_ID.meta")"

  first_calls=$(grep -c 'new-window' "$log" || true)
  rm -f "$home/state/.lock"
  run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" missing >/dev/null
  wait_for_network_stage "$home" "$root" \
    || fail "the second pass's deferred network stage never published"
  second_calls=$(grep -c 'new-window' "$log" || true)
  [ "$first_calls" -eq 1 ] && [ "$second_calls" -eq 1 ] \
    || fail "a second session-start pass duplicated the relaunched Pi secondmate: $(cat "$log")"
  pass "session start: an absent recorded tmux window relaunches its Pi secondmate exactly once, off the blocking path"
}

# The relaunch is the sharpest deferral: it mutates the very endpoint record the
# digest printed moments earlier. Silence would leave that stale record looking
# authoritative, so the deferred pass reports it whether or not verbose facts are
# on, and the report says the digest's records are now behind.
test_deferred_relaunch_is_always_reported() {
  local rec root home fakebin mate log spawned report
  rec=$(prepare_session_start_secondmate secondmate-relaunch-reported)
  IFS='|' read -r root home fakebin mate log spawned <<EOF
$rec
EOF

  run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" missing >/dev/null
  wait_for_network_stage "$home" "$root" || fail "the deferred network stage never published"

  report=$(network_stage_report "$home" "$root")
  assert_contains "$report" "secondmate $SESSION_START_SECOND_MATE_ID relaunched" \
    "a relaunch performed after the digest was composed went unreported"
  assert_contains "$report" "re-read any record" \
    "the report did not tell the reader the digest's records are now behind"
  pass "session start: a deferred relaunch is always reported, so the digest's stale endpoint record cannot stand"
}

test_session_start_preserves_ambiguous_pi_process() {
  local rec root home fakebin mate log spawned out
  rec=$(prepare_session_start_secondmate secondmate-ambiguous-pi)
  IFS='|' read -r root home fakebin mate log spawned <<EOF
$rec
EOF

  out=$(run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" ambiguous)
  wait_for_network_stage "$home" "$root" || fail "the deferred network stage never published"

  assert_contains "$(network_stage_report "$home" "$root")" \
    "SECONDMATE_LIVENESS: secondmate $SESSION_START_SECOND_MATE_ID: skipped: existing endpoint has ambiguous agent process (backend=tmux)" \
    "session start did not distinguish an existing Pi-shaped process from a missing window"
  [ ! -s "$log" ] || fail "session start touched an ambiguous existing Pi process: $(cat "$log")"
  assert_contains "$out" "$SESSION_START_SECOND_MATE_ID kind=secondmate project=- endpoint=alive" \
    "the later fleet read should still see the ambiguous endpoint"
  pass "session start: an existing ambiguous Pi process prevents duplicate recovery"
}

test_session_start_preserves_transiently_unreadable_tmux() {
  local rec root home fakebin mate log spawned out
  rec=$(prepare_session_start_secondmate secondmate-unreadable-pi)
  IFS='|' read -r root home fakebin mate log spawned <<EOF
$rec
EOF

  out=$(run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" unreadable)
  wait_for_network_stage "$home" "$root" || fail "the deferred network stage never published"

  assert_contains "$(network_stage_report "$home" "$root")" \
    "SECONDMATE_LIVENESS: secondmate $SESSION_START_SECOND_MATE_ID: skipped: endpoint probe unreadable (backend=tmux)" \
    "session start did not distinguish transient unreadability from absence"
  [ ! -s "$log" ] || fail "session start touched a transiently unreadable target: $(cat "$log")"
  assert_contains "$out" "$SESSION_START_SECOND_MATE_ID kind=secondmate project=- endpoint=DEAD" \
    "the later cheap presence read should preserve the visible offline symptom"
  pass "session start: transient tmux unreadability never licenses a relaunch"
}

test_session_start_preserves_proven_bare_shell_recovery() {
  local rec root home fakebin mate log spawned out
  rec=$(prepare_session_start_secondmate secondmate-bare-shell)
  IFS='|' read -r root home fakebin mate log spawned <<EOF
$rec
EOF

  run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" shell >/dev/null
  wait_for_network_stage "$home" "$root" || fail "the deferred network stage never published"

  out=$(network_stage_report "$home" "$root")
  assert_not_contains "$out" "SECONDMATE_LIVENESS:" "successful bare-shell recovery should stay non-actionable"
  assert_contains "$(cat "$log")" "kill-window -t =firstmate:=fm-$SESSION_START_SECOND_MATE_ID" \
    "the proven bare-shell path did not remove its existing dead endpoint"
  assert_contains "$(cat "$log")" "new-window" "the proven bare-shell path did not relaunch"
  pass "session start: the proven bare-shell recovery path remains intact"
}

test_session_start_relaunches_herdr_husk_secondmate() {
  local rec root home fakebin mate log state out
  rec=$(prepare_session_start_herdr_secondmate secondmate-herdr-husk)
  IFS='|' read -r root home fakebin mate log state <<EOF
$rec
EOF

  run_session_start_herdr_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$state" >/dev/null
  wait_for_network_stage "$home" "$root" || fail "the deferred network stage never published"

  out=$(network_stage_report "$home" "$root")
  assert_not_contains "$out" "SECONDMATE_LIVENESS:" "successful Herdr husk recovery should stay non-actionable"
  assert_contains "$(cat "$log")" "pane close p-old" "session start did not close the confirmed Herdr husk"
  assert_contains "$(cat "$log")" "tab create" "session start did not relaunch the Herdr secondmate"
  assert_grep 'herdr_pane_id=p-new' "$home/state/$SESSION_START_HERDR_SECOND_MATE_ID.meta" \
    "the real respawn path did not record the replacement Herdr pane"
  pass "session start: a confirmed Herdr husk is closed and relaunched"
}

# --- endpoint liveness: tmux and herdr, live and dead ------------------------

test_endpoint_liveness_tmux() {
  local rec root home fakebin out
  rec=$(new_world liveness-tmux)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_tmux "$fakebin" "fm-sess:live-window"

  printf 'window=fm-sess:live-window\nkind=ship\n' > "$home/state/task-live.meta"
  printf 'window=fm-sess:dead-window\nkind=ship\n' > "$home/state/task-dead.meta"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "task-live kind=ship project=- endpoint=alive" "live tmux endpoint not reported alive"
  assert_contains "$out" "task-dead kind=ship project=- endpoint=DEAD" "dead tmux endpoint not reported dead"

  pass "tmux endpoint liveness is reported per task: alive for a live window, dead for a gone one"
}

test_endpoint_liveness_herdr() {
  local rec root home fakebin out
  rec=$(new_world liveness-herdr)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_herdr "$fakebin" "p-live" "p-odd"

  printf 'window=sess:p-live\nkind=ship\nbackend=herdr\n' > "$home/state/task-live.meta"
  printf 'window=sess:p-dead\nkind=ship\nbackend=herdr\n' > "$home/state/task-dead.meta"
  printf 'window=sess:p-odd\nkind=ship\nbackend=herdr\n' > "$home/state/task-odd.meta"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "task-live kind=ship project=- endpoint=alive" "live herdr endpoint not reported alive"
  assert_contains "$out" "task-dead kind=ship project=- endpoint=DEAD" "dead herdr endpoint not reported dead"
  assert_contains "$out" "task-odd kind=ship project=- endpoint=DEAD" \
    "a probe exiting 4 for a gone surface was not reported dead"
  assert_not_contains "$out" "task-odd kind=ship project=- endpoint=ERROR" \
    "a probe exiting 4 was mislabelled as a failed read"

  pass "herdr endpoint liveness is reported per task: alive, dead for exit 1, dead for any other probe status"
}

test_endpoint_read_death_is_isolated_and_reported() {
  local rec root home fakebin out status=0
  [ -r /proc/self/stat ] || { echo "skip: /proc not readable (the read-death shape needs process ancestry)"; return 0; }
  rec=$(new_world endpoint-death)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_herdr_deadly_read "$fakebin" "p-live" "p-doom"

  printf 'window=sess:p-doom\nkind=ship\nbackend=herdr\n' > "$home/state/task-a-doom.meta"
  printf 'working: doomed task marker\n' > "$home/state/task-a-doom.status"
  printf 'window=sess:p-live\nkind=ship\nbackend=herdr\n' > "$home/state/task-z-live.meta"

  out=$(FM_SESSION_START_ENDPOINT_TIMEOUT=bogus run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?

  expect_code 0 "$status" "one killed endpoint read must not fail the digest"
  assert_contains "$out" "task-a-doom kind=ship project=- endpoint=ERROR last=working" \
    "a killed endpoint read was not reported as that task's own error row"
  assert_contains "$out" "endpoint=ERROR means the read died or hit its 10s bound" \
    "the fleet block did not explain an ERROR endpoint"
  assert_contains "$out" "task-z-live kind=ship project=- endpoint=alive" \
    "the digest did not continue past the killed read to the next task"
  assert_contains "$out" "$(printf '\nCONTEXT\n')" \
    "a killed endpoint read cost the digest its context section"
  assert_contains "$out" "NEXT STEP" \
    "a killed endpoint read cost the digest its closing reminder"
  assert_not_contains "$out" "STARTUP TRUNCATED - SESSION START" \
    "an isolated endpoint-read death raised the truncation banner"
  assert_present "$home/state/.session-start-complete" \
    "a digest that survived a killed endpoint read did not record completion"

  pass "a killed per-task endpoint read becomes that task's error line and the digest completes"
}

test_endpoint_read_hang_is_bounded_and_reported() {
  local rec root home fakebin out status=0 stray
  rec=$(new_world endpoint-hang)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_herdr_hanging_read "$fakebin" "p-live" "p-slow"

  printf 'window=sess:p-slow\nkind=ship\nbackend=herdr\n' > "$home/state/task-a-slow.meta"
  printf 'window=sess:p-live\nkind=ship\nbackend=herdr\n' > "$home/state/task-z-live.meta"

  # The same fake hangs the side-band home summary before the endpoint section.
  # Bound that unrelated refresh at 5s instead of paying its production 60s;
  # the endpoint's own 2s bound and descendant-cleanup assertions stay real.
  out=$(FM_HOME_SUMMARY_TIMEOUT=5 FM_SESSION_START_ENDPOINT_TIMEOUT=2 \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?

  expect_code 0 "$status" "a hung endpoint read must not fail the digest"
  assert_contains "$out" "task-a-slow kind=ship project=- endpoint=ERROR" \
    "a hung endpoint read was not reported as that task's own error row"
  assert_contains "$out" "endpoint=ERROR means the read died or hit its 2s bound" \
    "a hung endpoint read was not bounded into the configured bound"
  assert_contains "$out" "task-z-live kind=ship project=- endpoint=alive" \
    "the digest did not continue past the hung read to the next task"
  assert_contains "$out" "$(printf '\nCONTEXT\n')" \
    "a hung endpoint read cost the digest its context section"
  assert_not_contains "$out" "STARTUP TRUNCATED - SESSION START" \
    "a bounded endpoint-read hang raised the whole-digest truncation banner"

  stray=$(pgrep -f "$fakebin/herdr" 2>/dev/null | wc -l | tr -d ' ')
  [ "$stray" -eq 0 ] || fail "the per-task read bound left $stray hung herdr process(es) behind"

  pass "a hung per-task endpoint read hits its configured bound, reports the task, and leaves nothing stuck"
}

test_endpoint_bound_rejects_padded_zero() {
  local rec root home fakebin out status=0 stray
  rec=$(new_world endpoint-padded-zero)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_herdr_hanging_read "$fakebin" "p-live" "p-slow"

  printf 'window=sess:p-slow\nkind=ship\nbackend=herdr\n' > "$home/state/task-a-slow.meta"
  printf 'window=sess:p-live\nkind=ship\nbackend=herdr\n' > "$home/state/task-z-live.meta"

  # Only the unrelated summary gets a shorter fixture budget. The invalid
  # endpoint value must still fall back to the real 10s production bound.
  out=$(FM_HOME_SUMMARY_TIMEOUT=5 FM_SESSION_START_ENDPOINT_TIMEOUT=00 \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?

  expect_code 0 "$status" "a padded-zero per-read bound must not fail the digest"
  assert_contains "$out" "task-a-slow kind=ship project=- endpoint=ERROR" \
    "a padded-zero bound did not bound the hung read into that task's error row"
  assert_contains "$out" "endpoint=ERROR means the read died or hit its 10s bound" \
    "a padded-zero bound did not fall back to the 10s default"
  assert_contains "$out" "$(printf '\nCONTEXT\n')" \
    "a padded-zero bound cost the digest its context section"

  stray=$(pgrep -f "$fakebin/herdr" 2>/dev/null | wc -l | tr -d ' ')
  [ "$stray" -eq 0 ] || fail "the fallback bound left $stray hung herdr process(es) behind"

  pass "a padded-zero per-read bound falls back to the 10s default instead of removing the bound"
}

test_perl_timeout_fallback_reports_signal_death_nonzero() {
  local toolbin cmd rc=0
  command -v perl >/dev/null 2>&1 || { echo "skip: perl not found (this case pins the perl mechanism only)"; return 0; }
  toolbin=$(mktemp -d "${TMPDIR:-/tmp}/fm-perl-timeout.XXXXXX")
  for cmd in bash perl sleep kill cat rm mktemp; do
    command -v "$cmd" >/dev/null 2>&1 && ln -s "$(command -v "$cmd")" "$toolbin/$cmd"
  done
  PATH="$toolbin" bash -c '
    . "$1/bin/fm-timeout-lib.sh"
    [ "$(fm_timeout_mechanism)" = perl ] || { echo "mechanism: $(fm_timeout_mechanism)" >&2; exit 99; }
    fm_run_timed 5 bash -c "kill -KILL \$\$"
  ' _ "$ROOT" || rc=$?
  rm -rf "$toolbin"
  expect_code 137 "$rc" "the perl timeout fallback did not report a SIGKILLed child as 128+9"

  pass "the perl timeout fallback reports a signal death as a nonzero status"
}

test_abnormal_digest_death_banners_and_exits_zero() {
  local rec root home fakebin out status=0
  [ -r /proc/self/stat ] || { echo "skip: /proc not readable (the digest-death shape needs process ancestry)"; return 0; }
  rec=$(new_world digest-death-banner)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  # Replace the harness ps with one that TERMs the digest process itself when
  # fm-lock.sh invokes it: the shape where the digest child dies mid-stage
  # from something other than its runtime bound, which the parent used to
  # swallow silently (no banner, exit 0, rest of the digest gone).
  # ps sits below fm-lock.sh below the digest bash, so walk /proc upward.
  # Flattened cmdline matching alone is useless: timeout's bash -c inner shell
  # and the timeout wrapper carry the script path as an ARGV element, and the
  # lock stage's own command substitution leaves a subshell whose argv is
  # still `fm-session-start.sh` - only the topmost match is the digest bash
  # itself. That digest child is the topmost ancestor whose ENVIRON carries
  # FM_SESSION_START_STAGE_FILE: the parent wrapper mktemps the file and hands
  # it over with env (which never keeps it for itself), the bash -c inner
  # shell and timeout sit BELOW env, and the parent wrapper never holds it -
  # so the env marker stops the walk above the digest child and below the
  # wrapper whose death would skip the banner entirely. Kill that topmost
  # marker carrier: the digest bash whose death the parent must banner.
  mv "$fakebin/ps" "$fakebin/ps.real"
  cat > "$fakebin/ps" <<SH
#!/usr/bin/env bash
set -u
case "\$(tr '\\0' ' ' < /proc/\$PPID/cmdline 2>/dev/null)" in
  *fm-lock.sh*)
    pid=\$PPID
    target=
    matched=0
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
      [ -n "\$pid" ] && [ "\$pid" != 1 ] || break
      if tr '\\0' '\\n' < /proc/\$pid/environ 2>/dev/null | grep -q '^FM_SESSION_START_STAGE_FILE=' \
        && case "\$(tr '\\0' ' ' < /proc/\$pid/cmdline 2>/dev/null)" in *fm-session-start.sh*) true ;; *) false ;; esac; then
        target=\$pid
        matched=1
      elif [ "\$matched" -eq 1 ]; then
        break
      fi
      pid=\$(sed 's/^[^)]*) //' /proc/\$pid/stat 2>/dev/null | awk '{print \$2}')
    done
    [ -n "\$target" ] && kill -TERM "\$target" 2>/dev/null
    ;;
esac
exec "$fakebin/ps.real" "\$@"
SH
  chmod +x "$fakebin/ps"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?

  expect_code 0 "$status" "a digest child that died mid-stage must still let the session open (parent exits 0)"
  assert_contains "$out" \
    "STARTUP TRUNCATED - SESSION START DIED UNEXPECTEDLY (exit 143, not its runtime bound)" \
    "a digest child killed mid-stage did not name its abnormal death"
  assert_contains "$out" 'stopped during the "lock" stage' \
    "the abnormal-death banner did not name the stage that never finished"
  assert_contains "$out" \
    "wake-queue supervision-instructions fleet-state network-checks context next-step" \
    "the abnormal-death banner did not list every stage that never ran"
  assert_not_contains "$out" "RUNTIME BOUND" \
    "an abnormal death was misreported as the runtime bound firing"
  assert_contains "$out" "report the exit status and the stage" \
    "the abnormal-death banner did not tell the reader to report the exit status"
  assert_not_contains "$out" "raise FM_SESSION_START_TIMEOUT" \
    "the abnormal-death banner advised raising a bound that did not fire"
  assert_not_contains "$out" "NEXT STEP" \
    "a digest that died mid-stage claimed to have reached its closing reminder"
  assert_absent "$home/state/.session-start-complete" \
    "a digest that died mid-stage recorded itself as complete"

  pass "a digest child killed mid-stage is bannered by the parent, which still exits 0"
}

# --- composition: real scripts run, not reimplemented ------------------------

test_composition_invokes_real_scripts() {
  local rec root home fakebin out
  rec=$(new_world composition)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  rm -f "$fakebin/node"

  printf 'needs-decision: pick a library\n' > "$home/state/task-z.status"
  append_wake "$home/state" signal task-z.status "needs-decision: pick a library"

  out=$(run_session_start "$home" "$root" "$fakebin:$(fm_test_base_path_sans "$BASE_PATH" node)")

  # fm-lock.sh's own exact success text.
  assert_contains "$out" "lock acquired: harness pid" "fm-lock.sh's real output did not appear (composition, not reimplementation)"
  # fm-bootstrap.sh's own exact MISSING-tool line format.
  assert_contains "$out" "MISSING: node (install:" "fm-bootstrap.sh's real detect line did not appear verbatim"
  # fm-wake-drain.sh's real drained record (raw tab-separated queue line).
  assert_contains "$out" "$(printf 'signal\ttask-z.status\tneeds-decision: pick a library')" "fm-wake-drain.sh's real drained record did not appear"
  assert_contains "$out" "wake annotation: latest wake-EVENT observed at drain, not current state: task-z.status: needs-decision: pick a library" "fm-session-start.sh did not preserve the drain's separate annotation line"

  pass "fm-session-start.sh composes the real fm-lock.sh, fm-bootstrap.sh, and fm-wake-drain.sh output verbatim"
}

test_branch_outcome_replay_respects_captain_barrier_and_lease_sweep() {
  local rec root home fakebin out
  rec=$(new_world branch-recovery)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" pi

  # A crash window the locked start must preserve: the supervision branch
  # stored a leading routine row and a captain row that never reached Pi, plus one lease whose
  # supervising process died and one still held by a live process.
  FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-a --verdict routine --summary 'worker recovered automatically' >/dev/null \
    || fail "could not seed the unread routine branch outcome"
  FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-b --verdict captain --summary 'PR https://example.com/pr/b checks green' >/dev/null \
    || fail "could not seed the unread branch outcome"
  printf 'branch\t999999\t123\n' > "$home/state/.lease-task-dead"
  FM_HOME="$home" FM_SUPERVISION_ACTOR=branch FM_LEASE_HOLDER_PID=$$ "$ROOT/bin/fm-lease.sh" claim task-live --actor branch \
    || fail "could not seed the live lease"

  out=$(run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "BRANCH OUTCOMES (handled by the supervision branch, not yet seen by this session):" \
    "locked start did not replay the leading routine branch outcome"
  assert_contains "$out" "worker recovered automatically" "replayed routine outcome lost its content"
  assert_not_contains "$out" "https://example.com/pr/b" "locked start crossed the captain delivery barrier"
  assert_contains "$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" unread)" \
    "https://example.com/pr/b" "locked start marked the unrendered captain outcome read"
  [ "$(cat "$home/state/.branch-outcomes-cursor")" = 1 ] || fail "locked start advanced past the captain row"
  [ ! -e "$home/state/.lease-task-dead" ] || fail "locked start left a provably dead lease in place"
  [ -e "$home/state/.lease-task-live" ] || fail "locked start swept a live lease"

  # Routine replay is one-shot, while the captain row remains held for Pi's
  # sequence-keyed visible-entry reconciliation.
  out=$(run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  case "$out" in
    *"BRANCH OUTCOMES"*) fail "second start re-presented already-replayed branch outcomes" ;;
  esac
  assert_contains "$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" unread)" \
    "https://example.com/pr/b" "second start consumed the captain row without a Pi entry"
  pass "locked Pi session start replays leading routine outcomes, preserves the captain barrier, and sweeps only dead leases"
}

test_non_pi_session_start_leaves_branch_state_untouched() {
  local rec root home fakebin out
  rec=$(new_world non-pi-branch-recovery)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  # A Claude home runs the supervision host by default and then presents its
  # outcomes; this case pins a home that does not run it.
  : > "$home/config/supervision-host-off"

  FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-b --verdict captain --summary 'unread Pi branch outcome' >/dev/null \
    || fail "could not seed the non-Pi unread branch outcome"
  rm -f "$home/state/.branch-outcomes-cursor"
  printf 'branch\t999999\t123\n' > "$home/state/.lease-task-dead"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  case "$out" in
    *"BRANCH OUTCOMES"*|*"unread Pi branch outcome"*) fail "non-Pi session replayed Pi branch outcomes" ;;
  esac
  [ -e "$home/state/.lease-task-dead" ] || fail "non-Pi session swept a Pi branch lease"
  [ ! -e "$home/state/.branch-outcomes-cursor" ] || fail "non-Pi session marked a Pi branch outcome read"
  pass "non-Pi session start neither sweeps nor replays Pi branch state"
}

test_session_start_seeds_the_outcome_display_tail_while_away() {
  local rec root home fakebin out store tail
  rec=$(new_world outcome-tail-seed)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  store="$home/state/branch-outcomes.jsonl"
  tail="$home/state/.branch-outcomes-tail.jsonl"
  FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-a --verdict captain --summary 'decision still waiting' >/dev/null \
    || fail "could not store the captain outcome"
  FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" mark-read --through 1 || fail "could not mark the outcome read"
  rm -f "$tail"
  FM_HOME="$home" "$ROOT/bin/fm-afk-contract.sh" enter --words 'away for the afternoon' >/dev/null \
    || fail "could not record the away posture"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "away posture recorded" "the digest did not report the away posture"
  [ -f "$tail" ] || fail "session start did not seed the display tail copy of an existing outcome store while away"
  [ "$(cat "$tail")" = "$(cat "$store")" ] || fail "the seeded display tail is not the store's rows verbatim"
  [ "$(cat "$home/state/.branch-outcomes-cursor")" = 1 ] || fail "seeding the display tail moved the read cursor"
  [ ! -e "$home/state/.branch-outcomes-processed" ] || fail "seeding the display tail acknowledged the captain outcome"
  pass "session start seeds an existing outcome store's absent display tail copy while away, moving no marker"
}

# --- deferred network stage -------------------------------------------------

# install_slow_gh <fakebin> <seconds>: one external-network call the digest used
# to make directly. Making it pathologically slow is how a test stands in for an
# unreachable host without touching one: if any part of the blocking path still
# waits on the network, the digest cannot finish before this does.
install_slow_gh() {
  local fakebin=$1 seconds=$2 finished_marker=${3:-}
  cat > "$fakebin/gh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = auth ]; then
  sleep $seconds
  [ -z '$finished_marker' ] || : > '$finished_marker'
  exit 1
fi
exit 0
SH
  chmod +x "$fakebin/gh"
}

# The locked startup scan may need the same expensive current-state read that a
# busy validation makes slow. It belongs to the detached startup worker, so the
# digest must finish while that read is still outstanding; the answer then has to
# create the ordinary durable inactive-outcome wake rather than disappear
# off-path. The slow read is held open by this case rather than by a fixed sleep,
# so "the digest did not wait for it" is decided by what had happened when the
# digest returned and not by how fast the host was.
test_inactive_reconcile_never_blocks_the_digest() {
  local rec root home fakebin world worktree crew_state calls out waited=0
  local release_gate read_finished
  rec=$(new_world inactive-reconcile-deferred)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  world=${root%/root}
  worktree="$world/child-worktree"
  crew_state="$world/slow-crew-state.sh"
  calls="$world/no-mistakes-state.calls"
  ln -s "$ROOT/bin" "$root/bin"
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  fm_git_init_commit "$worktree"

  release_gate="$world/slow-state-read.release"
  read_finished="$world/slow-state-read.finished"
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = --version ]; then
  printf '%s\n' 'no-mistakes version v1.46.0 (fake) 2026-06-27T00:02:18Z'
  exit 0
fi
if [ "${1:-} ${2:-}" = 'axi status' ]; then
  if [ "${FM_BOOTSTRAP_NETWORK:-}" = only ]; then
    printf '%s\n' 'deferred' >> "${FM_FAKE_NM_CALLS:?}"
  else
    printf '%s\n' 'blocking' >> "${FM_FAKE_NM_CALLS:?}"
  fi
  # Stay outstanding until the case releases this read. A caller that waits for
  # it therefore waits indefinitely rather than for a fixed interval a loaded
  # host could out-run. The tick bound only stops a broken case hanging forever.
  ticks=0
  while [ ! -e "${FM_FAKE_NM_RELEASE:?}" ] && [ "$ticks" -lt 300 ]; do
    sleep 0.1
    ticks=$((ticks + 1))
  done
  : > "${FM_FAKE_NM_READ_FINISHED:?}"
  printf '%s\n' 'slow validation state answered'
fi
exit 0
SH
  cat > "$crew_state" <<'SH'
#!/usr/bin/env bash
set -u
no-mistakes axi status >/dev/null
printf '%s\n' 'state: done · source: run-step · passed'
SH
  chmod +x "$fakebin/no-mistakes" "$crew_state"

  fm_write_meta "$home/state/slow-child.meta" \
    'window=firstmate:fm-slow-child' "worktree=$worktree" 'project=firstmate' \
    'harness=pi' 'kind=scout' 'mode=no-mistakes' 'yolo=off' 'spawn_gen=slow-child.1'
  printf '%s\n' 'working: validating' > "$home/state/slow-child.status"
  : > "$home/state/slow-child.turn-ended"
  touch -t 202001010000 "$home/state/slow-child.meta" \
    "$home/state/slow-child.status" "$home/state/slow-child.turn-ended"

  out=$(FM_BACKEND=tmux FM_FAKE_HARNESS_PID="$SESSION_START_TEST_HARNESS_PID" \
    FM_FAKE_NM_CALLS="$calls" FM_FAKE_NM_RELEASE="$release_gate" \
    FM_FAKE_NM_READ_FINISHED="$read_finished" FM_INACTIVE_RECONCILE_SECS=60 \
    FM_INACTIVE_RECONCILE_BUDGET_SECS=30 FM_INACTIVE_CREW_STATE_BIN="$crew_state" \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "SESSION START" "the digest did not complete"
  assert_absent "$read_finished" \
    "the digest waited for inactive reconciliation's still-unreleased state read"
  [ "$(grep -c '^blocking$' "$calls" 2>/dev/null || true)" -eq 0 ] \
    || fail "the digest called the slow state reader on its blocking path"
  : > "$release_gate"

  while ! grep -Fq $'\tcheck\tinactive-outcome:' "$home/state/.wake-queue" 2>/dev/null \
    && [ "$waited" -lt 150 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  assert_grep 'check	inactive-outcome:' "$home/state/.wake-queue" \
    "the deferred scan's terminal finding never reached the durable wake queue (calls=$(cat "$calls" 2>/dev/null), report=$(network_stage_report "$home" "$root" 2>/dev/null), queue=$(cat "$home/state/.wake-queue" 2>/dev/null))"
  [ "$(grep -c '^deferred$' "$calls" 2>/dev/null || true)" -eq 1 ] \
    || fail "the deferred scan did not make exactly one slow state read"
  pass "session start: inactive reconciliation runs after the digest and retains its durable wake"
}

# The headline guarantee: an unreachable host delays a reported CHECK, never the
# startup. The fake host hangs for 12s; the digest must be done long before that,
# must say so rather than implying the checks passed, and the sweeps must still
# run and land afterwards.
test_unreachable_network_never_blocks_the_digest() {
  local rec root home fakebin mate log spawned network_finished out started elapsed
  rec=$(prepare_session_start_secondmate secondmate-slow-network)
  IFS='|' read -r root home fakebin mate log spawned <<EOF
$rec
EOF
  network_finished="${root%/root}/network-finished"
  install_slow_gh "$fakebin" 12 "$network_finished"

  started=$(date +%s)
  out=$(run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" missing)
  elapsed=$(( $(date +%s) - started ))

  [ ! -e "$network_finished" ] \
    || fail "the digest waited for the 12s unreachable-host probe instead of returning from local state (${elapsed}s)"
  assert_contains "$out" "SESSION START" "the digest did not complete"
  assert_contains "$out" "IN PROGRESS - the deferred network checks have not finished yet." \
    "the digest did not disclose that its network checks were still running"
  assert_contains "$out" "NOT yet confirmed: GitHub authentication, dead-secondmate relaunch" \
    "the digest did not name the checks it has not confirmed"
  assert_not_contains "$out" "NEEDS_GH_AUTH" \
    "the digest reported a GitHub-auth verdict it could not yet have"

  # ... and the work itself still happens, off the blocking path.
  wait_for_network_stage "$home" "$root" 60 \
    || fail "the deferred stage never finished: $(network_stage_report "$home" "$root")"
  assert_contains "$(network_stage_report "$home" "$root")" "NEEDS_GH_AUTH" \
    "the deferred stage lost the GitHub-auth verdict it was deferring"
  assert_contains "$(cat "$log")" "new-window" \
    "the deferred stage lost the dead-secondmate relaunch"
  pass "session start: an unreachable host delays a reported check, not the digest"
}

# A result the digest could not print must still reach the agent by itself. The
# opposite half of the handshake - a printed result never ALSO queuing a wake -
# is asserted deterministically in tests/fm-startup-network.test.sh, where the
# claim can be set up directly instead of raced against digest composition.
test_deferred_result_reaches_the_agent_when_the_digest_cannot_print_it() {
  local rec root home fakebin mate log spawned queue
  rec=$(prepare_session_start_secondmate secondmate-wake-once)
  IFS='|' read -r root home fakebin mate log spawned <<EOF
$rec
EOF
  install_slow_gh "$fakebin" 8
  queue="$home/state/.wake-queue"

  run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" missing >/dev/null
  wait_for_network_stage "$home" "$root" 60 || fail "the deferred stage never finished"
  wait_for_network_wake "$home" 60 || fail "the deferred stage never settled wake delivery"
  assert_grep 'check	startup-network' "$queue" \
    "a result the digest could not print never reached the agent: $(cat "$queue" 2>/dev/null)"
  pass "session start: a deferred result the digest outran still reaches the agent as a wake"
}

# A read-only session has no lock, so it neither owns the mutating sweeps nor has
# any action a GitHub-auth verdict would gate. It must say that plainly instead of
# quietly dropping the checks.
test_read_only_session_declares_skipped_network_checks() {
  local rec root home fakebin out
  rec=$(new_world network-read-only)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  printf '999999\n' > "$home/state/.lock"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *"-p 999999"*) printf 'claude\n'; exit 0 ;;
  *"comm="*|*"args="*) printf 'bash\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/ps"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "READ-ONLY SESSION" "the read-only fixture did not actually refuse the lock"
  assert_contains "$out" "skipped (read-only session) - GitHub authentication" \
    "a read-only session did not declare its skipped network checks"
  assert_absent "$home/state/.startup-network.status" \
    "a read-only session started the deferred stage it has no authority for"
  pass "session start: a read-only session declares its skipped network checks rather than dropping them"
}

# The compatibility verdict costs three tasks-axi subprocesses and one session
# start needs it twice. The digest must pay for it once.
test_tasks_axi_compatibility_is_probed_once() {
  local rec root home fakebin log probes
  rec=$(new_world tasks-axi-once)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_tasks_axi_compact "$fakebin"
  log="$home/tasks-axi.log"
  printf '# Backlog\n\n## In flight\n\n## Queued\n' > "$home/data/backlog.md"

  FM_FAKE_TASKS_AXI_LOG="$log" run_session_start "$home" "$root" "$fakebin:$BASE_PATH" >/dev/null

  probes=$(grep -c -- '--version' "$log" || true)
  [ "$probes" -eq 1 ] \
    || fail "tasks-axi was version-probed $probes times in one session start: $(cat "$log")"
  probes=$(grep -c -- 'update --help' "$log" || true)
  [ "$probes" -eq 1 ] \
    || fail "tasks-axi update --help ran $probes times in one session start: $(cat "$log")"
  assert_grep 'ready --file' "$log" "the backlog listing never ran, so the verdict was not actually reused"
  pass "session start: the tasks-axi compatibility verdict is computed once and reused"
}

# --- fleet-state digest: compact backlog rendering --------------------------

# A backlog whose Done section, held row, blocked row, and plain queued rows can
# each be told apart in the rendered digest. DONE-ROW-LINE and the *-BODY-LINE
# markers exist so a leak is unmistakable.
write_long_body_backlog() {
  local path=$1 i=1
  cat > "$path" <<'EOF'
# Backlog

## In flight
- [ ] compact-startup - Compact startup digest (repo: firstmate) (kind: ship) (since 2026-07-15) (hold: captain choice pending) (hold-kind: captain)
  OVERSIZED-BODY-LINE current startup leaks task note bodies into the session digest.
  Another long body line that should not be printed after the fix.

## Queued
- [ ] blocked-followup - Follow compact startup blocked-by: compact-startup - waits for implementation (repo: firstmate) (kind: scout) (since 2026-07-15)
  QUEUED-BODY-LINE this is another long multiline note.
- [ ] held-queued - Held queued work (repo: firstmate) (kind: ship) (hold: captain choice pending) (hold-kind: captain)
EOF
  while [ "$i" -le 25 ]; do
    printf -- '- [ ] plain-%s - Plain queued item %s (repo: firstmate) (kind: ship)\n' "$i" "$i" >> "$path"
    i=$((i + 1))
  done
  cat >> "$path" <<'EOF'

## Done
- [x] landed-earlier - DONE-ROW-LINE already landed and torn down (repo: firstmate) (kind: ship)
EOF
}

test_backlog_compact_tasks_axi_omits_bodies_and_keeps_metadata() {
  local rec root home fakebin out log
  rec=$(new_world backlog-compact-tasks-axi)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_tasks_axi_compact "$fakebin"
  make_fake_ps_claude "$fakebin"
  write_long_body_backlog "$home/data/backlog.md"
  mkdir -p "$home/projects/firstmate"
  printf 'window=fm-sess:compact\nworktree=%s\nproject=firstmate\nkind=ship\n' "$home/projects/firstmate" \
    > "$home/state/compact-startup.meta"
  log="$home/tasks-axi.log"

  out=$(FM_FAKE_TASKS_AXI_LOG="$log" FM_FAKE_TASKS_AXI_READY=3 \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "backlog (tasks-axi): in_flight=1 held=1 blocked=1 ready=3" \
    "tasks-axi startup did not print the group counts"
  assert_contains "$out" "ready ids: ready-1 ready-2 ready-3" \
    "tasks-axi startup omitted a ready id"
  assert_contains "$out" "captain-held ids: compact-startup held-queued" \
    "tasks-axi startup omitted a captain-held id"
  assert_contains "$out" "other holds: 0" "tasks-axi startup did not count other holds"
  assert_contains "$out" "done rows omitted" "tasks-axi startup did not say done rows were omitted"
  assert_not_contains "$out" "captain choice pending" "tasks-axi startup printed a hold reason"
  assert_not_contains "$out" "tasks[1]{" "tasks-axi startup printed a raw table header"
  assert_not_contains "$out" "OVERSIZED-BODY-LINE" "tasks-axi startup leaked an in-flight task body"
  assert_not_contains "$out" "QUEUED-BODY-LINE" "tasks-axi startup leaked a queued task body"
  assert_not_contains "$out" "DONE-ROW-LINE" "tasks-axi startup listed a done row"
  assert_contains "$out" "compact-startup kind=ship project=firstmate" \
    "in-flight fleet identity disappeared from startup"
  assert_contains "$out" "Records: state/<id>.meta and state/<id>.status" \
    "the fleet block did not name the record files"
  assert_not_contains "$out" "worktree=$home/projects/firstmate" \
    "startup printed the whole meta record"
  assert_contains "$out" "Full task bodies: bin/fm-tasks-axi.sh show <id> --full" \
    "startup omitted the full-body lookup pointer"
  assert_contains "$out" "WITHHELD hold reasons :: bin/fm-tasks-axi.sh list --state held --fields hold_kind,hold_reason" \
    "startup did not name how to read hold reasons"
  assert_contains "$out" "ready_public_followups: 0 delivery-ready obligations" \
    "startup dropped the ready follow-up signal"
  assert_not_contains "$out" "help[1]:" \
    "startup repeated tasks-axi's per-group help block"

  assert_grep "--state in_flight --fields hold_kind,hold_until" "$log" \
    "session start did not ask tasks-axi for the in-flight group"
  assert_grep "--state held --fields hold_kind,hold_until" "$log" \
    "session start did not ask tasks-axi for the held group"
  assert_grep "--state queued --blocked --fields blocked_by" "$log" \
    "session start did not ask tasks-axi for the blocked queued group"
  assert_grep "ready --file $home/data/backlog.md" "$log" \
    "session start did not ask tasks-axi for the dispatchable queued set"
  assert_not_contains "$(cat "$log")" "--state done" "session start listed done rows"
  assert_not_contains "$(cat "$log")" "body" "session start requested a task body"

  pass "tasks-axi startup prints counts and ids, and does not print hold reasons or done rows"
}

test_backlog_budget_withholds_the_summary() {
  local rec root home fakebin out full
  rec=$(new_world backlog-budget)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_tasks_axi_compact "$fakebin"
  make_fake_ps_claude "$fakebin"
  write_long_body_backlog "$home/data/backlog.md"

  full=$(FM_FAKE_TASKS_AXI_READY=7 run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$full" "ready ids: ready-1 ready-2 ready-3 ready-4 ready-5 ready-6 ready-7" \
    "a normal budget dropped a ready id"
  assert_not_contains "$full" "captain choice pending" "a normal budget printed a hold reason"

  out=$(FM_FAKE_TASKS_AXI_READY=7 FM_SESSION_START_BUDGET_BYTES=1 \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "LOCK" "a tight budget dropped the lock result"
  assert_contains "$out" "SUPERVISION OPERATING INSTRUCTIONS" \
    "a tight budget dropped the supervision block"
  assert_contains "$out" "WITHHELD backlog ready=7 :: bin/fm-tasks-axi.sh ready" \
    "a tight budget did not name the ready retrieval"
  assert_contains "$out" "WITHHELD backlog in_flight=1 :: bin/fm-tasks-axi.sh list --state in_flight --fields hold_kind,hold_until" \
    "a tight budget did not name the in-flight retrieval"
  assert_contains "$out" "WITHHELD backlog held=1 captain=1 other=0 :: bin/fm-tasks-axi.sh list --state held --fields hold_kind,hold_reason" \
    "a tight budget counted an in-flight captain hold in the held retrieval"
  assert_not_contains "$out" "ready-7" "a tight budget still printed the ready id list"
  assert_not_contains "$out" "captain choice pending" "a tight budget printed a hold reason"

  pass "a tight byte budget withholds the backlog summary and keeps the never-cut sections"
}

test_backlog_compact_manual_backend_skips_indented_bodies() {
  local rec root home fakebin out
  rec=$(new_world backlog-compact-manual)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  printf '%s\n' manual > "$home/config/backlog-backend"
  write_long_body_backlog "$home/data/backlog.md"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "backlog (manual backend): in_flight=1 held=1 blocked=1 ready=25" \
    "manual backend did not print backlog counts"
  assert_contains "$out" "captain-held ids: compact-startup held-queued" \
    "manual backend omitted a captain-held id"
  assert_contains "$out" "ready ids: plain-1 " "manual backend omitted the first ready id"
  assert_contains "$out" " plain-25" "manual backend omitted the last ready id"
  assert_contains "$out" "done rows omitted: 1" "manual backend did not count omitted done rows"
  assert_not_contains "$out" "captain choice pending" "manual backend printed a hold reason"
  assert_not_contains "$out" "OVERSIZED-BODY-LINE" "manual backend leaked an in-flight task body"
  assert_not_contains "$out" "QUEUED-BODY-LINE" "manual backend leaked a queued task body"
  assert_not_contains "$out" "DONE-ROW-LINE" "manual backend listed a done row"
  assert_not_contains "$out" "## Done" "manual backend printed the done heading"
  assert_contains "$out" "WITHHELD backlog file :: sed -n p " \
    "manual backend did not name the backlog file"

  pass "manual backlog rendering prints counts and ids, and does not print bodies or hold reasons"
}

test_backlog_manual_backend_reads_every_title_line_form() {
  local rec root home fakebin out
  rec=$(new_world backlog-manual-title-forms)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  printf '%s\n' manual > "$home/config/backlog-backend"
  cat > "$home/data/backlog.md" <<'EOF'
# Backlog

## Queued
- [ ] dash-ready - Dash checkbox row (repo: firstmate) (kind: ship)
* [ ] star-ready - Star checkbox row (repo: firstmate) (kind: ship)
- **bold-ready** - Bold id row (repo: firstmate) (kind: ship)
- [ ] blocked-captain - Waits on another task blocked-by: dash-ready (hold: captain choice pending) (hold-kind: captain)
EOF

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "backlog (manual backend): in_flight=0 held=0 blocked=1 ready=3" \
    "manual backend miscounted star-bullet or bold-id title lines"
  assert_contains "$out" "ready ids: dash-ready star-ready bold-ready" \
    "manual backend dropped a star-bullet or bold-id ready row"
  assert_contains "$out" "captain-held ids: blocked-captain" \
    "manual backend dropped the captain hold on a blocked row"

  pass "manual backend reads star bullets, bold ids, and captain holds on blocked rows"
}

test_backlog_compact_tasks_axi_unavailable_uses_manual_fallback() {
  local rec root home fakebin out
  rec=$(new_world backlog-compact-unavailable)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  write_long_body_backlog "$home/data/backlog.md"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "backlog (tasks-axi unavailable or incompatible): in_flight=1 held=1 blocked=1 ready=25" \
    "unavailable tasks-axi did not fall back to title-line counts"
  assert_contains "$out" "captain-held ids: compact-startup held-queued" \
    "unavailable tasks-axi fallback omitted a captain-held id"
  assert_not_contains "$out" "OVERSIZED-BODY-LINE" "unavailable tasks-axi fallback leaked an in-flight task body"
  assert_not_contains "$out" "DONE-ROW-LINE" "unavailable tasks-axi fallback listed a done row at startup"

  pass "unavailable or incompatible tasks-axi falls back to title-line counts"
}

# --- runtime bound -----------------------------------------------------------
#
# The digest runs on a session-open hook that blocks session initialization, so
# it must have a guaranteed upper bound. These cases drive REAL processes that
# really hang, and assert the outcome the hook depends on: whatever the digest
# already emitted survives, the agent is told exactly what it never saw, and
# the command still exits 0 so the session can open.

# make_hanging_tool <fakebin> <name>: a real, unkillable-by-timeout-alone
# subprocess of the digest. `git` is the honest choice - the bootstrap stage
# shells out to it - and it also proves the bound reaches a GRANDCHILD, because
# bootstrap runs it inside its own command substitution.
make_hanging_tool() {
  local fakebin=$1 name=$2
  cat > "$fakebin/$name" <<'SH'
#!/usr/bin/env bash
trap '' TERM
sleep 600
SH
  chmod +x "$fakebin/$name"
}

make_term_escalating_timeout() {
  local fakebin=$1
  cat > "$fakebin/timeout" <<'SH'
#!/usr/bin/env perl
use strict;
use warnings;
(shift @ARGV) eq '-k' or exit 64;
my $kill_after = shift @ARGV;
my $seconds = shift @ARGV;
my $pid = fork;
defined $pid or die "fork failed";
if (!$pid) {
  setpgrp(0, 0);
  exec @ARGV;
}
local $SIG{ALRM} = sub {
  kill 'TERM', -$pid;
  select undef, undef, undef, $kill_after;
  kill 'KILL', -$pid;
  waitpid $pid, 0;
  exit 137;
};
alarm $seconds;
waitpid $pid, 0;
alarm 0;
exit($? >> 8);
SH
  chmod +x "$fakebin/timeout"
}

test_runtime_bound_truncates_loudly_and_exits_zero() {
  local rec root home fakebin out status=0 stray mechanism
  rec=$(new_world runtime-bound)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_hanging_tool "$fakebin" git

  mechanism=$(FM_TIMEOUT_MECHANISM_OVERRIDE=bash bash -c '. "$1"; fm_timeout_mechanism' \
    _ "$ROOT/bin/fm-timeout-lib.sh")
  [ "$mechanism" = bash ] || fail "the forced pure-Bash timeout fixture selected '$mechanism'"

  out=$(FM_TIMEOUT_MECHANISM_OVERRIDE=bash FM_SESSION_START_TIMEOUT=3 FM_STARTUP_NETWORK_TIMEOUT=2 \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?

  expect_code 0 "$status" "a truncated session start must still exit 0 so the session can open"
  assert_contains "$out" "SESSION START - $home" "the truncated digest lost the output it had already produced"
  assert_contains "$out" "LOCK" "the truncated digest lost a stage that had completed"
  assert_contains "$out" "STARTUP TRUNCATED - SESSION START HIT ITS" "a truncated session start did not say so"
  assert_contains "$out" "RUNTIME BOUND" "the truncation banner did not name the bound it hit"
  assert_contains "$out" 'stopped during the "bootstrap" stage' "the truncation banner did not name the incomplete stage"
  assert_contains "$out" "RECONCILE these stages" "the truncation banner did not tell the agent what to reconcile"
  assert_contains "$out" "wake-queue supervision-instructions fleet-state network-checks context next-step" \
    "the truncation banner did not list every stage that never ran"
  assert_not_contains "$out" "NEXT STEP" "a truncated digest claimed to have reached its closing reminder"
  assert_absent "$home/state/.session-start-complete" \
    "a truncated startup recorded itself as complete"

  # The bound must reach the whole process group: a hung grandchild that
  # outlives the digest would keep holding whatever the digest was waiting on.
  # There are now TWO bounds, deliberately independent - the digest's, and the
  # deferred network stage's own - because a truncated digest must not kill work
  # it was never waiting for. So the guarantee asserted here is the one that
  # actually matters: once BOTH deadlines have passed, nothing hung is left.
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_STARTUP_NETWORK_TIMEOUT=2 \
    "$ROOT/bin/fm-startup-network.sh" wait 30 >/dev/null || true
  sleep 1
  stray=$(pgrep -f "$fakebin/git" 2>/dev/null | wc -l | tr -d ' ')
  [ "$stray" -eq 0 ] || fail "the runtime bound left $stray hung subprocess(es) behind"

  status=0
  FM_TIMEOUT_MECHANISM_OVERRIDE=bash bash -c \
    '. "$1"; fm_run_timed 2 bash -c "exit 137"' _ "$ROOT/bin/fm-timeout-lib.sh" || status=$?
  expect_code 137 "$status" "pure-Bash natural command exit 137"

  pass "the pure-Bash watchdog bounds session start, kills its hung grandchild, and emits the truncation contract"
}

test_portable_timeout_escalates_term_resistant_process() {
  local fakebin="$TMP_ROOT/portable-kill-after" driver status=0
  mkdir -p "$fakebin"
  make_term_escalating_timeout "$fakebin"
  driver="$TMP_ROOT/portable-kill-after-driver.sh"
  cat > "$driver" <<'SH'
#!/usr/bin/env bash
. "$1"
shift
fm_run_timed 1 "$@"
SH
  chmod +x "$driver"

  perl -e '
    my $pid = fork;
    die "fork failed" unless defined $pid;
    if (!$pid) { setpgrp(0, 0); exec @ARGV }
    local $SIG{ALRM} = sub { kill "KILL", -$pid; waitpid $pid, 0; exit 99 };
    alarm 5;
    waitpid $pid, 0;
    exit($? >> 8);
  ' env PATH="$fakebin:$BASE_PATH" "$driver" "$ROOT/bin/fm-timeout-lib.sh" \
    perl -e '$SIG{TERM} = "IGNORE"; sleep 600' || status=$?

  expect_code 124 "$status" "portable timeout TERM-resistant escalation"
  status=0
  env PATH="$fakebin:$BASE_PATH" "$driver" "$ROOT/bin/fm-timeout-lib.sh" \
    bash -c 'exit 137' || status=$?
  expect_code 137 "$status" "natural command exit 137"
  pass "the portable timeout path force-kills a command that ignores TERM"
}

test_runtime_bound_leaves_a_healthy_digest_untouched() {
  local rec root home fakebin out
  rec=$(new_world runtime-bound-healthy)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  # The banner line itself. A finished digest must not claim it was cut.
  assert_not_contains "$out" "STARTUP TRUNCATED - SESSION START HIT ITS" \
    "a digest that finished in time reported itself truncated"
  assert_contains "$out" "NEXT STEP" "a digest that finished in time lost its closing reminder"
  assert_absent "${TMPDIR:-/tmp}/fm-session-start-stage" "the stage breadcrumb leaked a fixed-name file"

  pass "a session start inside its budget prints no truncation banner"
}

test_runtime_bound_leaves_harness_ancestry_headroom() {
  local rec root home fakebin nest out
  rec=$(new_world runtime-bound-ancestry)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"

  # Only ONE pid in the whole tree is the harness, and it sits at the very top.
  # fm-session-lock-lib.sh walks a BOUNDED sixteen parents to find it, and the
  # runtime bound spends some of that budget on its own wrapper processes, so
  # this pins that the budget still reaches a realistically deep session.
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
pid=
previous=
for argument in "$@"; do
  [ "$previous" = -p ] && pid=$argument
  previous=$argument
done
case "$*" in
  *"comm="*)
    if [ "$pid" = "${FM_FAKE_HARNESS_PID:-}" ]; then printf '%s\n' /usr/local/bin/claude
    else printf '%s\n' /bin/bash; fi
    ;;
  *"args="*)
    if [ "$pid" = "${FM_FAKE_HARNESS_PID:-}" ]; then printf '%s\n' claude
    else printf '%s\n' bash; fi
    ;;
  *"ppid="*) /bin/ps -o ppid= -p "$pid" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/ps"

  # Each level forks rather than execs, so the counter really is process depth.
  nest="$home/nest.sh"
  cat > "$nest" <<'SH'
#!/usr/bin/env bash
set -u
levels=$1
shift
if [ "$levels" -gt 0 ]; then
  bash "$0" $((levels - 1)) "$@"
  exit $?
fi
exec "$@"
SH
  chmod +x "$nest"

  # shellcheck disable=SC2016 # $$ must expand in the launched shell, not here.
  out=$(env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$fakebin:$BASE_PATH" \
    bash -c 'export FM_FAKE_HARNESS_PID=$$; exec "$1" 8 "$2"' _ "$nest" "$SESSION_START")

  assert_contains "$out" "lock acquired: harness pid" \
    "the runtime bound's wrapper processes pushed the harness out of the bounded ancestry walk"
  assert_not_contains "$out" "READ-ONLY SESSION" \
    "a session start eight shells below its harness was wrongly refused the lock"

  pass "the runtime bound leaves enough ancestry headroom for a deeply nested session to take the lock"
}

test_harness_is_detected_above_the_runtime_bound() {
  local rec root home fakebin nest out
  rec=$(new_world runtime-bound-harness)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" codex

  # A Codex exec hook starts the composer a few shells below codex. The
  # composer's parent can still see codex inside the eight levels
  # bin/fm-harness.sh climbs, but the timed child sits further down, so the
  # harness must be detected before the runtime bound adds its levels.
  nest="$home/nest.sh"
  cat > "$nest" <<'SH'
#!/usr/bin/env bash
set -u
levels=$1
shift
if [ "$levels" -gt 0 ]; then
  bash "$0" $((levels - 1)) "$@"
  exit $?
fi
exec "$@"
SH
  chmod +x "$nest"

  # shellcheck disable=SC2016 # $$ must expand in the launched shell, not here.
  out=$(env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$fakebin:$BASE_PATH" \
    bash -c 'export FM_FAKE_HARNESS_PID=$$; exec "$1" 5 "$2" --part core' _ "$nest" "$SESSION_START")

  assert_contains "$out" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: codex" \
    "the timed child lost the codex harness above the runtime bound"
  assert_contains "$out" "budget 7000 bytes" "a codex hook did not get the codex byte budget"

  pass "the harness is detected above the runtime bound, so a codex hook gets its budget"
}

# Codex publishes no harness marker, so its native process in the ancestry is the
# only evidence the digest has for choosing Codex's supervision protocol. This
# runs the tracked Codex SessionStart hook command itself, unmodified, under a
# real process named codex, so the digest's harness probe sits as deep below that
# process as it does in a live Codex session (the hook shell, the stop-park
# wrapper, the session-start runner, and the digest's own bounded child). A walk
# that falls short of that depth renders the generic unknown block, whose watcher
# wait the Codex command policy denies, while the lock walker still names the
# session. tests/fm-harness-precedence.test.sh measures and pins the walk's reach
# directly; this case pins the composed startup path that depends on it.
test_codex_sessionstart_hook_chain_selects_the_codex_protocol() {
  local rec root home fakebin w codex hook profile_home out
  command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (the Codex SessionStart hook stands down without it)"; return 0; }
  rec=$(new_world codex-hook-chain)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  w=${root%/root}
  make_fake_toolchain "$fakebin"
  # The session-start runner takes the helm only for a primary-shaped root.
  printf '# Firstmate\n' > "$root/AGENTS.md"
  ln -s "$ROOT/bin" "$root/bin"
  mkdir -p "$w/vendor"
  cp "$(command -v bash)" "$w/vendor/codex"
  codex="$w/vendor/codex"
  hook=$(jq -er '.hooks.SessionStart[0].hooks[0].command' "$ROOT/.codex/hooks.json") \
    || fail "the tracked Codex SessionStart hook command could not be read"
  # The hook runs a login shell, which may reset PATH from the system profile;
  # a test-owned HOME restores the fixture PATH and keeps the operator's own
  # profile out of the run.
  profile_home="$w/profile-home"
  mkdir -p "$profile_home"
  printf 'PATH=%q\nexport PATH\n' "$fakebin:$BASE_PATH" > "$profile_home/.bash_profile"

  # The hook resolves the code under test from its working directory, exactly
  # as a Codex session started in the home does. The subshell keeps the cd out
  # of the suite's own shell.
  # shellcheck disable=SC2016 # $FM_TEST_HOOK must expand in the codex-named shell, not here.
  out=$(cd "$ROOT" && env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u FM_SUPERVISION_ACTOR -u FM_SUPERVISION_PRIMARY_HARNESS \
    HOME="$profile_home" FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$fakebin:$BASE_PATH" \
    FM_TEST_HOOK="$hook" "$codex" -c \
    'printf "%s" "{\"hook_event_name\":\"SessionStart\",\"source\":\"startup\"}" | bash -c "$FM_TEST_HOOK"')

  assert_contains "$out" "lock acquired: harness pid" \
    "the Codex hook chain did not take the session lock, so the case never reached the digest"
  assert_contains "$out" "primary harness: codex" \
    "the digest under the real Codex SessionStart hook chain did not detect the Codex primary"
  assert_contains "$out" "Mode: Codex foreground checkpoint." \
    "the digest under the real Codex SessionStart hook chain did not render Codex's supervision protocol"
  assert_not_contains "$out" "primary harness: unknown" \
    "the digest under the real Codex SessionStart hook chain fell back to the unknown protocol"
  pass "the real Codex SessionStart hook chain renders the Codex supervision protocol"
}

# --- context re-emit (--reemit) ----------------------------------------------

test_reemit_cue_survives_the_hook_output_preview() {
  local rec root home fakebin reemit head2k part out
  rec=$(new_world reemit-cue)
  IFS='|' read -r root home fakebin <<FIXTURE
$rec
FIXTURE
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  awk 'BEGIN { for (i = 0; i < 400; i++) printf "preference line %04d padding padding padding\n", i }' > "$home/data/captain.md"
  awk 'BEGIN { for (i = 0; i < 400; i++) printf "learning line %04d padding padding padding\n", i }' > "$home/data/learnings.md"
  awk 'BEGIN {
    print "# Backlog\n\n## In flight\n"
    for (i = 0; i < 150; i++) printf "- [ ] in-flight-%03d example task title with padding padding\n", i
    print "\n## Queued\n"
  }' > "$home/data/backlog.md"
  for i in $(seq -w 1 20); do
    printf 'kind=ship\nwindow=fm-task-0%s\n' "$i" > "$home/state/task-0$i.meta"
    awk 'BEGIN { for (i = 0; i < 50; i++) printf "working [at=%d]: status event %03d padding padding padding\n", 1700000000 + i, i }' \
      > "$home/state/task-0$i.status"
  done
  for i in $(seq -w 1 5); do
    printf 'done: status event 001\n' > "$home/state/orphan-0$i.status"
  done
  append_wake "$home/state" signal task-001 "done: queued before the re-emit" || fail "seed wake failed"

  FM_FAKE_HARNESS_PID=$$ run_session_start "$home" "$root" "$fakebin:$BASE_PATH" >/dev/null

  reemit=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_HARNESS_PID=$$ PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    "$SESSION_START" --reemit --part core)
  [ "${#reemit}" -lt 10000 ] || fail "the core re-emit is ${#reemit} characters, over the 10000-character hook output cap"
  head2k=$(printf '%s' "$reemit" | head -c 2000)
  assert_contains "$head2k" "SESSION START (CONTEXT RE-EMIT)" "the re-emit banner is not inside the first 2000 characters"
  assert_contains "$head2k" "read that file through its WAKE QUEUE section first" \
    "the re-emit recovery cue for a spilled output is not inside the first 2000 characters"
  assert_not_contains "$reemit" "read the full output file the harness named" \
    "the core re-emit still asks for the whole saved output"

  assert_contains "$reemit" "lock acquired" "the re-emit dropped the lock result"
  assert_contains "$reemit" "done: queued before the re-emit" "the re-emit dropped the queued wake"
  assert_contains "$reemit" "WAKE_ACK_REQUIRED:" "the re-emit dropped the wake acknowledgement instruction"
  for i in $(seq -w 1 20); do
    assert_contains "$reemit" "task-0$i kind=ship" "the re-emit dropped the work-under-way row task-0$i"
  done
  assert_contains "$reemit" "Orphan status logs: 5" "the re-emit dropped the orphan status log count"
  assert_not_contains "$reemit" "preference line 0000" "the core re-emit inlined captain preferences"
  assert_not_contains "$reemit" "learning line 0000" "the core re-emit inlined learnings"
  assert_not_contains "$reemit" "in-flight-000" "the core re-emit inlined the backlog listing"
  assert_not_contains "$reemit" "status event 049" "the core re-emit inlined a status tail"

  for part in preferences learnings all; do
    out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_HARNESS_PID=$$ PATH="$fakebin:$BASE_PATH" \
      env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
      "$SESSION_START" --reemit --part "$part")
    [ "${#out}" -lt 10000 ] || fail "the $part re-emit is ${#out} characters, over the 10000-character hook output cap"
    assert_not_contains "$out" "read the full output file the harness named" \
      "the $part re-emit still asks for the whole saved output"
    assert_not_contains "$out" "preference line 0000" "the $part re-emit inlined captain preferences"
    assert_not_contains "$out" "learning line 0000" "the $part re-emit inlined learnings"
  done
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_HARNESS_PID=$$ PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    "$SESSION_START" --reemit --part preferences)
  assert_contains "$out" "read $home/data/captain.md" "the preferences re-emit did not point to data/captain.md"
  assert_contains "$out" "ABSENT" "the preferences re-emit stopped marking an absent data/captain-shared.md"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_HARNESS_PID=$$ PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    "$SESSION_START" --reemit --part learnings)
  assert_contains "$out" "read $home/data/learnings.md" "the learnings re-emit did not point to data/learnings.md"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_HARNESS_PID=$$ PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    "$SESSION_START" --reemit --part all)
  assert_contains "$out" "read $home/data/captain.md" "the all re-emit did not point to data/captain.md"
  assert_contains "$out" "read $home/data/learnings.md" "the all re-emit did not point to data/learnings.md"

  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_HARNESS_PID=$$ PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    "$SESSION_START" --part preferences)
  assert_contains "$out" "preference line 0399" "a full preferences part stopped printing data/captain.md in full"

  pass "--reemit keeps each part under the hook output cap, points to the context files, and cues a spilled core to its WAKE QUEUE"
}

test_reemit_skips_startup_sweeps_but_keeps_the_wake_drain() {
  local rec root home fakebin network_report reemit sequence generation
  rec=$(new_world reemit)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  mkdir -p "$home/other-secondmate/state"
  fm_write_secondmate_meta "$home/state/sm-r.meta" "$home/other-secondmate" "firstmate:fm-sm-r" alpha
  append_wake "$home/state" signal task-r "done: queued after startup" || fail "seed wake failed"

  # A full startup reconciles the secondmate sweep and reports it.
  FM_FAKE_HARNESS_PID=$$ run_session_start "$home" "$root" "$fakebin:$BASE_PATH" >/dev/null
  wait_for_network_stage "$home" "$root" \
    || fail "the full startup fixture's deferred network stage never published"
  network_report=$(network_stage_report "$home" "$root")
  assert_contains "$network_report" "SECONDMATE_LIVENESS" \
    "the full startup fixture did not exercise a mutating sweep"

  append_wake "$home/state" signal task-r "done: queued after the re-emit too" || fail "seed second wake failed"
  reemit=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_HARNESS_PID=$$ PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    "$SESSION_START" --reemit)

  assert_contains "$reemit" "SESSION START (CONTEXT RE-EMIT) - $home" "--reemit did not label itself"
  assert_not_contains "$reemit" "SECONDMATE_LIVENESS" "--reemit repeated a mutating sweep startup already ran"
  assert_contains "$reemit" "done: queued after the re-emit too" "--reemit did not drain the wake queue"
  [ -s "$home/state/.wake-queue" ] || fail "--reemit removed the wake before its handling acknowledgement"
  sequence=$(printf '%s\n' "$reemit" | sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' | tail -1)
  generation=$(printf '%s\n' "$reemit" | sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' | tail -1)
  [ -n "$sequence" ] && [ -n "$generation" ] \
    || fail "--reemit omitted the generation-bound wake acknowledgement"
  FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-wake-drain.sh" --ack-through "$sequence" \
    --recovery-generation "$generation" || fail "--reemit wake acknowledgement failed"
  [ ! -s "$home/state/.wake-queue" ] || fail "--reemit acknowledgement left queued wakes behind"
  assert_contains "$reemit" "CONTEXT" "--reemit dropped the context digest"
  assert_contains "$reemit" "FLEET STATE" "--reemit dropped the fleet-state digest"
  assert_contains "$reemit" "NEXT STEP" "--reemit dropped the closing reminder"

  pass "--reemit reprints the digest without repeating startup's mutating sweeps and still drains queued wakes"
}

test_agents_baseline_stays_at_true_start_and_reemits_on_every_drifted_pi_compact() {
  local rec root home fakebin startup compact_equal compact_first compact_second clear_out resume_out reset_out baseline baseline_after expected_hash refresh_line bootstrap_line
  rec=$(new_world agents-refresh)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" pi
  cat > "$root/AGENTS.md" <<'EOF'
FIRSTMATE_TEST_INSTRUCTION=original
Keep this original instruction.
EOF

  startup=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --source startup)
  assert_contains "$startup" "SESSION START - $home" "true startup did not run the full digest"
  assert_present "$home/state/.session-start-agents-baseline" "true startup did not record an AGENTS baseline"
  baseline=$(cat "$home/state/.session-start-agents-baseline")
  expected_hash=$(hash_file_for_test "$root/AGENTS.md")
  [ "$(printf '%s\n' "$baseline" | sed -n '2p')" = "$expected_hash" ] \
    || fail "true startup baseline did not record the original AGENTS hash: $baseline"

  compact_equal=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  assert_not_contains "$compact_equal" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "an unchanged AGENTS file was unnecessarily re-emitted"
  [ "$(cat "$home/state/.session-start-agents-baseline")" = "$baseline" ] \
    || fail "a no-drift compact rewrote the true-start baseline"

  cat > "$root/AGENTS.md" <<'EOF'
FIRSTMATE_TEST_INSTRUCTION=updated
The complete updated instruction must survive every stale rebuild.
EOF
  resume_out=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --source resume)
  assert_not_contains "$resume_out" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "a context-preserving continuation emitted a replacement contract"
  [ "$(cat "$home/state/.session-start-agents-baseline")" = "$baseline" ] \
    || fail "a context-preserving continuation rebased the true-start baseline"

  compact_first=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  assert_contains "$compact_first" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "a drifted Pi compact did not emit the replacement instructions"
  assert_contains "$compact_first" "FIRSTMATE_TEST_INSTRUCTION=updated" \
    "a drifted Pi compact did not emit the complete current AGENTS content"
  refresh_line=$(printf '%s\n' "$compact_first" | grep -n '^CURRENT AGENTS.md - INSTRUCTION REFRESH$' | head -1 | cut -d: -f1)
  bootstrap_line=$(printf '%s\n' "$compact_first" | grep -n '^BOOTSTRAP$' | head -1 | cut -d: -f1)
  [ -n "$refresh_line" ] && [ -n "$bootstrap_line" ] && [ "$refresh_line" -lt "$bootstrap_line" ] \
    || fail "replacement instructions were not emitted before the bulky digest"
  [ "$(cat "$home/state/.session-start-agents-baseline")" = "$baseline" ] \
    || fail "a drifted compact rebased the original-session baseline"

  compact_second=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  assert_contains "$compact_second" "FIRSTMATE_TEST_INSTRUCTION=updated" \
    "a second drifted compact suppressed the required replacement instructions"
  [ "$(cat "$home/state/.session-start-agents-baseline")" = "$baseline" ] \
    || fail "a repeated compact rebased the original-session baseline"

  clear_out=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source clear)
  assert_not_contains "$clear_out" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "a Pi clear, which creates a fresh runtime, unnecessarily emitted a replacement contract"
  [ "$(cat "$home/state/.session-start-agents-baseline")" = "$baseline" ] \
    || fail "a clear rebuild rebased the original-session baseline"

  reset_out=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --source reset)
  assert_not_contains "$reset_out" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "an unrecognized reset source emitted a replacement contract"
  [ "$(cat "$home/state/.session-start-agents-baseline")" = "$baseline" ] \
    || fail "reset rebased the original-session baseline"

  rm -f "$home/state/.session-start-agents-baseline"
  compact_first=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  assert_contains "$compact_first" "FIRSTMATE_TEST_INSTRUCTION=updated" \
    "a missing baseline did not trigger first-post-fix replacement instructions"
  assert_absent "$home/state/.session-start-agents-baseline" \
    "a rebuild fabricated a baseline instead of preserving true-start-only ownership"

  printf 'wrong-session\n%s\n' "$(hash_file_for_test "$root/AGENTS.md")" > "$home/state/.session-start-agents-baseline"
  compact_first=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  assert_contains "$compact_first" "FIRSTMATE_TEST_INSTRUCTION=updated" \
    "a wrong-session baseline did not trigger replacement instructions"
  baseline_after=$(cat "$home/state/.session-start-agents-baseline")
  [ "$baseline_after" = "wrong-session
$(hash_file_for_test "$root/AGENTS.md")" ] \
    || fail "a wrong-session baseline was rewritten during a rebuild"

  pass "true-start AGENTS baselines stay immutable while every drifted Pi compact re-emits the current contract"
}

test_read_only_pi_compact_refreshes_against_its_own_session_identity() {
  local rec root home fakebin holder_pid out baseline_before completion_before
  rec=$(new_world agents-refresh-read-only)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" pi
  printf '%s\n' 'READ_ONLY_AGENTS=current' > "$root/AGENTS.md"
  FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --source startup >/dev/null

  sleep 300 &
  holder_pid=$!
  printf '%s\n%s\n' "$holder_pid" "$(hash_file_for_test "$root/AGENTS.md")" \
    > "$home/state/.session-start-agents-baseline"
  printf '%s\n' "$holder_pid" > "$home/state/.lock"
  baseline_before=$(cat "$home/state/.session-start-agents-baseline")
  completion_before=$(cat "$home/state/.session-start-complete")

  out=$(FM_FAKE_HARNESS=pi FM_FAKE_LIVE_HOLDER_PID="$holder_pid" \
    run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  assert_contains "$out" "READ-ONLY SESSION" "competing live lock owner did not force read-only mode"
  assert_contains "$out" "READ_ONLY_AGENTS=current" \
    "read-only compact trusted another session's equal baseline"
  [ "$(cat "$home/state/.session-start-agents-baseline")" = "$baseline_before" ] \
    || fail "read-only compact mutated the competing session's baseline"
  [ "$(cat "$home/state/.session-start-complete")" = "$completion_before" ] \
    || fail "read-only compact mutated startup completion state"

  pass "read-only Pi compact refreshes against the rebuilding session identity without mutation"
}

test_codex_unreachable_reset_sources_do_not_claim_instruction_refresh() {
  local rec root home fakebin startup baseline clear_out compact_out
  rec=$(new_world codex-instruction-refresh)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" codex
  printf '%s\n' 'CODEX_TEST_INSTRUCTION=original' > "$root/AGENTS.md"

  startup=$(run_named_harness_session_start codex "$home" "$root" "$fakebin:$BASE_PATH" --source startup)
  assert_contains "$startup" "primary harness: codex" "codex fixture did not select the codex run tier"
  baseline=$(cat "$home/state/.session-start-agents-baseline")
  printf '%s\n' 'CODEX_TEST_INSTRUCTION=updated' > "$root/AGENTS.md"

  clear_out=$(run_named_harness_session_start codex "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source clear)
  compact_out=$(run_named_harness_session_start codex "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  assert_not_contains "$clear_out" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "Codex clear claimed an instruction-refresh channel unavailable to the tracked transport"
  assert_not_contains "$compact_out" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "Codex compact claimed an instruction-refresh channel unavailable to the tracked transport"
  [ "$(cat "$home/state/.session-start-agents-baseline")" = "$baseline" ] \
    || fail "an unsupported Codex rebuild rewrote the true-start baseline"

  pass "Codex reset sources do not claim an unavailable instruction-refresh channel"
}

test_agents_baseline_requires_sha256_and_successful_completion() {
  local rec root home fakebin compact_out
  rec=$(new_world agents-baseline-failures)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" pi
  printf '%s\n' 'AGENTS_SHA_TEST=original' > "$root/AGENTS.md"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/shasum"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/sha256sum"
  chmod +x "$fakebin/shasum" "$fakebin/sha256sum"

  FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --source startup >/dev/null
  assert_absent "$home/state/.session-start-agents-baseline" \
    "startup recorded a non-SHA-256 instruction baseline when both SHA-256 tools failed"
  printf '%s\n' 'AGENTS_SHA_TEST=updated' > "$root/AGENTS.md"
  compact_out=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  assert_contains "$compact_out" "AGENTS_SHA_TEST=updated" \
    "a missing SHA-256 baseline did not conservatively refresh a supported rebuild"

  rm -f "$fakebin/shasum" "$fakebin/sha256sum" "$home/state/.session-start-complete"
  cat > "$fakebin/mv" <<SH
#!/usr/bin/env bash
case "\${*: -1}" in
  "$home/state/.session-start-complete") exit 1 ;;
esac
exec /bin/mv "\$@"
SH
  chmod +x "$fakebin/mv"
  FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --source startup >/dev/null
  assert_absent "$home/state/.session-start-complete" \
    "startup published completion despite the atomic completion write failure"
  assert_absent "$home/state/.session-start-agents-baseline" \
    "startup recorded an instruction baseline after completion publication failed"

  pass "instruction baselines require SHA-256 and successful startup completion"
}

test_reemit_keeps_repair_ownership_with_the_lock_holder() {
  local rec root home fakebin reemit readonly_out holder_pid
  rec=$(new_world reemit-tangle)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  git -C "$root" checkout -q -B fm/reemit-tangle

  reemit=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    "$SESSION_START" --reemit)

  # A re-emit skips the sweeps because it ALREADY ran them, not because it lacks
  # the lock, so it must still own repair rather than deferring to a lock holder.
  assert_contains "$reemit" "restore the primary with: git -C $root checkout main" \
    "--reemit disowned a repair it is entitled to perform"
  assert_not_contains "$reemit" "must leave restore work to the session holding the fleet lock" \
    "--reemit misreported itself as an unlocked read-only session"

  rm -f "$home/state/.lock"
  sleep 300 &
  holder_pid=$!
  printf '%s\n' "$holder_pid" > "$home/state/.lock"
  readonly_out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    "$SESSION_START" --reemit)
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  assert_contains "$readonly_out" "READ-ONLY SESSION" \
    "--reemit assumed lock ownership instead of re-verifying it"
  assert_contains "$readonly_out" "must leave restore work to the session holding the fleet lock" \
    "a lock-refused --reemit still claimed repair ownership"

  pass "--reemit re-verifies lock ownership and keeps repair ownership with whoever holds it"
}

# --- fleet-state digest: no in-flight tasks ----------------------------------

test_fleet_digest_empty_fleet() {
  local rec root home fakebin out
  rec=$(new_world empty-fleet)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "(none)" "empty fleet did not report (none) for in-flight tasks"
  assert_contains "$out" "absent" "empty fleet's AFK section did not report absent"

  pass "an empty fleet reports (none) for in-flight tasks and an absent AFK flag"
}

test_next_step_sources_x_mode_cadence() {
  local rec root home fakebin out
  rec=$(new_world next-step-x)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  fm_fake_exit0 "$fakebin" curl jq
  printf 'FMX_PAIRING_TOKEN=tok-next-step\n' > "$home/.env"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "FMX: X mode on" "bootstrap did not activate X mode"
  assert_contains "$out" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: claude" "supervision block missing"
  assert_contains "$out" "- X mode: active" "supervision block did not mention X cadence"
  assert_contains "$out" "Follow the supervision operating instructions block above" "next step did not point back to the emitted supervision block"

  pass "session start emits X-mode cadence guidance in the harness supervision block"
}

test_next_step_afk_delegates_to_daemon() {
  local rec root home fakebin out
  rec=$(new_world next-step-afk)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  : > "$home/state/.afk"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "away-mode supervision is active" "AFK digest did not report away mode"
  assert_contains "$out" "Away mode is active" "next step did not switch to AFK guidance"
  assert_contains "$out" "daemon owns the watcher" "next step did not delegate watcher ownership to the daemon"
  assert_contains "$out" "- Away mode: active" "supervision block did not include active AFK state"
  assert_not_contains "$out" "  bin/fm-watch-arm.sh" "AFK next step still told the agent to arm the watcher directly"

  pass "next step delegates watcher ownership to the AFK daemon"
}

test_next_step_quiet_mode_delegates_to_daemon() {
  local rec root home fakebin out
  rec=$(new_world next-step-quiet)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  printf 'quiet\n%s\n' "$(date '+%s')" > "$home/state/.afk"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "quiet-mode supervision is active" "AFK digest did not report quiet mode for a quiet-content flag"
  assert_contains "$out" "only an explicit /quiet off exits it" "AFK digest lost the explicit-only exit rule"
  assert_contains "$out" "Quiet mode is active" "next step did not switch to quiet-mode guidance"
  assert_contains "$out" "load /quiet" "next step did not name the /quiet skill"
  assert_contains "$out" "- Quiet mode: active" "supervision block did not include active quiet state"
  assert_not_contains "$out" "Away mode is active" "quiet-mode flag was misreported as away mode"
  assert_not_contains "$out" "  bin/fm-watch-arm.sh" "quiet next step still told the agent to arm the watcher directly"

  pass "next step delegates watcher ownership to the daemon in quiet mode, distinctly from away mode"
}

# A restart under daemon-backed quiet mode must not read the quiet record as
# hold-for-return: the captain is present and requested actions proceed, while
# an away record keeps its hold-for-return line.
test_quiet_record_digest_holds_nothing_for_a_return() {
  local rec root home fakebin out
  rec=$(new_world quiet-record-digest)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  FM_AFK_MODE=quiet FM_HOME="$home" "$ROOT/bin/fm-afk-contract.sh" enter >/dev/null 2>&1 || fail "quiet entry failed"
  printf 'quiet\n%s\n' "$(date '+%s')" > "$home/state/.afk"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "present - quiet mode recorded at" "AFK digest did not name the quiet record"
  assert_contains "$out" "nothing is held for a return" "AFK digest did not say the quiet record holds nothing"
  assert_contains "$out" "the quiet daemon owns the watcher" "AFK digest lost the quiet daemon line"
  assert_not_contains "$out" "hold-for-return" "AFK digest read the quiet record as hold-for-return"

  FM_HOME="$home" "$ROOT/bin/fm-afk-contract.sh" enter >/dev/null 2>&1 || fail "away entry over quiet failed"
  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "present - away posture recorded at" "AFK digest did not name the away record"
  assert_contains "$out" "hold-for-return only" "AFK digest lost hold-for-return for an away record"

  pass "the AFK digest reads a quiet record as a present captain holding nothing, and an away record as hold-for-return"
}

test_next_step_afk_legacy_empty_flag_defaults_away() {
  local rec root home fakebin out
  rec=$(new_world next-step-afk-legacy)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  : > "$home/state/.afk"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "away-mode supervision is active" "a legacy empty .afk flag was not read as away mode"
  assert_contains "$out" "Away mode is active" "a legacy empty .afk flag did not drive away-mode next-step guidance"
  assert_not_contains "$out" "Quiet mode" "a legacy empty .afk flag leaked quiet-mode text"

  pass "a legacy empty .afk flag (written before mode existed) still reads as away mode"
}

test_supervision_block_exactly_one_and_pi_diagnostic() {
  local rec root home fakebin out block_count wake_line sup_line context_line
  rec=$(new_world pi-supervision-block)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" pi

  out=$(FM_FAKE_HARNESS=pi run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  block_count=$(printf '%s\n' "$out" | grep -c '^SUPERVISION OPERATING INSTRUCTIONS - primary harness:')
  [ "$block_count" -eq 1 ] || fail "expected exactly one supervision block, got $block_count"
  assert_contains "$out" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: pi" "pi supervision block missing"
  assert_contains "$out" "Mode: Pi extension background wake." "pi snippet missing from session start"
  assert_contains "$out" "PI_WATCH_EXTENSION: not loaded" "pi extension load diagnostic missing"
  assert_contains "$out" "restart plain pi so $root/.pi/extensions/fm-primary-turnend-guard.ts and $root/.pi/extensions/fm-primary-pi-watch.ts auto-load" "pi extension load diagnostic omits the turn-end guard extension"

  wake_line=$(printf '%s\n' "$out" | grep -n '^WAKE QUEUE$' | head -1 | cut -d: -f1)
  sup_line=$(printf '%s\n' "$out" | grep -n '^SUPERVISION OPERATING INSTRUCTIONS' | head -1 | cut -d: -f1)
  context_line=$(printf '%s\n' "$out" | grep -n '^CONTEXT$' | head -1 | cut -d: -f1)
  [ "$wake_line" -lt "$sup_line" ] || fail "supervision block did not follow wake queue"
  [ "$sup_line" -lt "$context_line" ] || fail "supervision block did not precede context"

  pass "session start emits exactly one detected harness block and reports Pi extension load state"
}

test_pi_signed_primary_uses_pi_extensions_without_identity_normalization() {
  local rec root home fakebin out
  rec=$(new_world pi-signed-supervision-block)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" pi-signed

  out=$(FM_FAKE_HARNESS=pi-signed run_session_start "$home" "$root" "$fakebin:$BASE_PATH" pi-signed)

  assert_contains "$out" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: pi-signed" \
    "session start normalized a pi-signed primary to pi"
  assert_contains "$out" "Mode: Pi extension background wake." \
    "pi-signed primary did not reuse Pi's supervision protocol"
  assert_contains "$out" "PI_WATCH_EXTENSION: not loaded" \
    "pi-signed primary skipped Pi extension validation"
  assert_contains "$out" "restart pi-signed so $root/.pi/extensions/fm-primary-turnend-guard.ts and $root/.pi/extensions/fm-primary-pi-watch.ts auto-load" \
    "pi-signed extension diagnostic did not preserve the executable identity"

  pass "session start preserves pi-signed primary identity while applying Pi extension guarantees"
}

test_pi_diagnostic_rejects_stale_loaded_marker() {
  local rec root home fakebin out marker holder_pid
  rec=$(new_world pi-stale-loaded-marker)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"

  sleep 300 &
  holder_pid=$!
  make_fake_ps_pi_holder "$fakebin" "$holder_pid"
  install_pi_turnend_extension_fixture "$root"
  install_pi_watch_extension_fixture "$root"
  marker="$home/state/.pi-watch-extension-loaded"
  printf 'stale-extension-version\n%s\n' "$holder_pid" > "$marker"
  write_pi_turnend_loaded_marker "$home" "$root" "$holder_pid"
  touch -t 203001010000 "$marker" 2>/dev/null || touch "$marker"

  out=$(FM_FAKE_HARNESS=pi run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  assert_contains "$out" "PI_WATCH_EXTENSION: not loaded" "pi diagnostic trusted a stale loaded marker"

  pass "session start rejects stale Pi loaded markers"
}

test_pi_diagnostic_rejects_handoff_generation_marker() {
  local rec root home fakebin out marker holder_pid
  rec=$(new_world pi-handoff-generation-marker)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"

  sleep 300 &
  holder_pid=$!
  make_fake_ps_pi_holder "$fakebin" "$holder_pid"
  install_pi_turnend_extension_fixture "$root"
  install_pi_watch_extension_fixture "$root"
  write_pi_loaded_markers "$home" "$root" "$holder_pid"
  marker="$home/state/.pi-watch-extension-loaded"
  head -n 2 "$marker" > "$marker.tmp"
  printf 'generation=1 phase=handoff\n' >> "$marker.tmp"
  mv "$marker.tmp" "$marker"

  out=$(FM_FAKE_HARNESS=pi run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  assert_contains "$out" "PI_WATCH_EXTENSION: not loaded" \
    "pi diagnostic trusted a handoff marker left by an absent replacement extension"

  pass "session start rejects a Pi watcher generation left in handoff"
}

test_pi_diagnostic_accepts_prelock_loaded_marker() {
  local rec root home fakebin out holder_pid
  rec=$(new_world pi-prelock-loaded-marker)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"

  sleep 300 &
  holder_pid=$!
  make_fake_ps_pi_holder "$fakebin" "$holder_pid"
  install_pi_turnend_extension_fixture "$root"
  install_pi_watch_extension_fixture "$root"

  write_pi_loaded_markers "$home" "$root" "$holder_pid"

  out=$(FM_FAKE_HARNESS=pi run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  assert_not_contains "$out" "PI_WATCH_EXTENSION: not loaded" "pi diagnostic rejected a current pre-lock loaded marker"

  pass "session start accepts current Pi markers written before lock acquisition"
}

test_omp_supervision_block_and_diagnostic() {
  local rec root home fakebin out block_count
  rec=$(new_world omp-supervision-block)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" omp

  out=$(FM_FAKE_HARNESS=omp run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  block_count=$(printf '%s\n' "$out" | grep -c '^SUPERVISION OPERATING INSTRUCTIONS - primary harness:')
  [ "$block_count" -eq 1 ] || fail "expected exactly one supervision block, got $block_count"
  assert_contains "$out" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: omp" "omp supervision block missing"
  assert_contains "$out" "Mode: omp (Oh My Pi) extension background wake." "omp snippet missing from session start"
  assert_contains "$out" "OMP_WATCH_EXTENSION: not loaded" "omp extension load diagnostic missing"
  assert_contains "$out" "$root/.omp/extensions/fm-primary-turnend-guard.ts and $root/.omp/extensions/fm-primary-omp-watch.ts auto-load" "omp diagnostic omits the two tracked extension paths"
  # shellcheck disable=SC2016  # backticks are literal text
  assert_contains "$out" 'exit omp and relaunch through `fm <project>` (the launcher sets FM_HOME and --cwd)' "omp diagnostic for a non-checkout home must direct to the fm launcher"
  assert_contains "$out" "a bare omp or /resume from the firstmate checkout does not register the extensions for this home" "omp diagnostic omits the bare omp warning"
  assert_not_contains "$out" "restart omp with this home as its working directory" "omp diagnostic still tells a non-checkout home to restart omp inside it"
  assert_not_contains "$out" "PI_WATCH_EXTENSION" "omp primary must not receive the Pi diagnostic"
  assert_not_contains "$out" "project trust" "omp diagnostic must not carry Pi's trust prerequisite"
  pass "session start emits the omp block and reports omp extension load state"
}

test_omp_diagnostic_checkout_home_keeps_restart_wording_and_names_cause() {
  local rec root home fakebin out
  rec=$(new_world omp-checkout-home)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" omp
  mkdir -p "$root/state" "$root/data" "$root/config"

  # Home is the checkout, FM_HOME exported, no marker: today's wording, no cause line.
  out=$(env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT FM_FAKE_HARNESS=omp \
    FM_HOME="$root" FM_ROOT_OVERRIDE="$root" PATH="$fakebin:$BASE_PATH" "$SESSION_START")
  assert_contains "$out" "OMP_WATCH_EXTENSION: not loaded - restart omp with this home as its working directory" "omp diagnostic lost today's wording for the checkout home"
  assert_not_contains "$out" "fm <project>" "omp diagnostic named the launcher for the checkout home"
  assert_not_contains "$out" "OMP_WATCH_CAUSE" "omp diagnostic named a cause that no fact establishes"

  # FM_HOME unset in the process environment.
  out=$(env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT -u FM_HOME FM_FAKE_HARNESS=omp \
    FM_ROOT_OVERRIDE="$root" PATH="$fakebin:$BASE_PATH" "$SESSION_START")
  assert_contains "$out" "OMP_WATCH_EXTENSION: not loaded - restart omp with this home as its working directory" "omp diagnostic lost the checkout wording with FM_HOME unset"
  assert_not_contains "$out" "OMP_WATCH_CAUSE" "omp diagnostic named a cause for the checkout home with FM_HOME unset"

  # Marker names a pid that is not this session.
  install_omp_extension_fixtures "$root"
  write_omp_loaded_markers "$root" "$root" 424242
  out=$(env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT FM_FAKE_HARNESS=omp \
    FM_HOME="$root" FM_ROOT_OVERRIDE="$root" PATH="$fakebin:$BASE_PATH" "$SESSION_START")
  assert_contains "$out" "OMP_WATCH_EXTENSION: not loaded" "stale-pid marker must still report not loaded"
  assert_contains "$out" "OMP_WATCH_CAUSE: the extension marker $root/state/.omp-watch-extension-loaded names pid 424242, which is not this session" "omp diagnostic did not name the foreign marker pid"
  assert_not_contains "$out" "FM_HOME is unset" "omp diagnostic named an unset FM_HOME cause"
  pass "omp diagnostic keeps today's wording for the checkout home and names the establishable cause"
}

test_omp_diagnostic_accepts_prelock_loaded_marker() {
  local rec root home fakebin out holder_pid
  rec=$(new_world omp-prelock-loaded-marker)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"

  sleep 300 &
  holder_pid=$!
  make_fake_ps_pi_holder "$fakebin" "$holder_pid" omp
  install_omp_extension_fixtures "$root"
  write_omp_loaded_markers "$home" "$root" "$holder_pid"

  out=$(FM_FAKE_HARNESS=omp run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  assert_contains "$out" "primary harness: omp" "omp holder ancestry was not detected as omp"
  assert_not_contains "$out" "OMP_WATCH_EXTENSION: not loaded" "omp diagnostic rejected a current pre-lock loaded marker"
  pass "session start accepts current omp markers written before lock acquisition"
}

test_pi_diagnostic_rejects_missing_turnend_guard_marker() {
  local rec root home fakebin out holder_pid
  rec=$(new_world pi-missing-turnend-marker)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"

  sleep 300 &
  holder_pid=$!
  make_fake_ps_pi_holder "$fakebin" "$holder_pid"
  install_pi_turnend_extension_fixture "$root"
  install_pi_watch_extension_fixture "$root"

  write_pi_watch_loaded_marker "$home" "$root" "$holder_pid"

  out=$(FM_FAKE_HARNESS=pi run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  assert_contains "$out" "PI_WATCH_EXTENSION: not loaded" "pi diagnostic trusted a session without the turn-end guard extension"

  pass "session start rejects Pi sessions missing the turn-end guard marker"
}

test_pi_diagnostic_rejects_previous_session_loaded_marker() {
  local rec root home fakebin out marker version holder_pid
  rec=$(new_world pi-previous-session-loaded-marker)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"

  sleep 300 &
  holder_pid=$!
  make_fake_ps_pi_holder "$fakebin" "$holder_pid"
  install_pi_turnend_extension_fixture "$root"
  install_pi_watch_extension_fixture "$root"
  marker="$home/state/.pi-watch-extension-loaded"
  version=$(hash_file_for_test "$root/.pi/extensions/fm-primary-pi-watch.ts")
  printf '%s\n999999\n' "$version" > "$marker"
  write_pi_turnend_loaded_marker "$home" "$root" "$holder_pid"

  out=$(FM_FAKE_HARNESS=pi run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  assert_contains "$out" "PI_WATCH_EXTENSION: not loaded" "pi diagnostic trusted a marker from a previous Pi process"

  pass "session start rejects Pi loaded markers from previous sessions"
}

test_preference_and_learnings_parts_stay_separate() {
  local rec root home fakebin prefs learnings status=0
  rec=$(new_world parts)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  printf 'standing outside voice\n' > "$home/data/captain.md"
  printf 'a learning line\n' > "$home/data/learnings.md"

  prefs=$(run_named_harness_session_start claude "$home" "$root" "$fakebin:$BASE_PATH" --part preferences)
  assert_contains "$prefs" "preferences part, budget 8500 bytes" "preferences did not name its budget"
  assert_contains "$prefs" "standing outside voice" "preferences did not print captain.md"
  assert_not_contains "$prefs" "lock acquired" "preferences took the fleet lock"
  assert_not_contains "$prefs" "SESSION START - $home" "preferences reused the core banner"

  learnings=$(run_named_harness_session_start claude "$home" "$root" "$fakebin:$BASE_PATH" --part learnings)
  assert_contains "$learnings" "learnings part, budget 8500 bytes" "learnings did not name its budget"
  assert_contains "$learnings" "a learning line" "learnings did not print data/learnings.md"
  assert_not_contains "$learnings" "lock acquired" "learnings took the fleet lock"
  assert_not_contains "$learnings" "standing outside voice" "learnings printed captain preferences"

  awk 'BEGIN { while (length(s) < 9000) s = s "x"; print s }' > "$home/data/captain.md"
  prefs=$(run_named_harness_session_start claude "$home" "$root" "$fakebin:$BASE_PATH" --part preferences)
  assert_contains "$prefs" "OVERFLOW " \
    "an over-budget preferences part did not say it overflowed"
  assert_contains "$prefs" "read data/captain-shared.md and data/captain.md" \
    "an over-budget preferences part did not name both files"
  assert_contains "$prefs" "xxxxx" "an over-budget preferences part dropped the file"

  status=0
  run_named_harness_session_start claude "$home" "$root" "$fakebin:$BASE_PATH" --part nope >/dev/null 2>"$home/part-err" || status=$?
  expect_code 2 "$status" "an unknown --part must be refused"
  assert_contains "$(cat "$home/part-err")" "unknown --part: nope" "an unknown --part did not name itself"

  pass "preferences and learnings are separate messages, and an unknown part is refused"
}

test_pi_supervision_stays_complete() {
  local rec root home fakebin out
  rec=$(new_world pi-brief)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  out=$(run_named_harness_session_start pi "$home" "$root" "$fakebin:$BASE_PATH" --part core)
  assert_contains "$out" "4. If the extension says no live session holds the lock" \
    "Pi startup cut the supervision block"
  assert_not_contains "$out" "Full protocol:" \
    "Pi startup treated --brief as a cut"
  assert_contains "$out" "budget 8500 bytes" "Pi did not use the default byte budget"

  out=$(run_named_harness_session_start codex "$home" "$root" "$fakebin:$BASE_PATH" --part core)
  assert_contains "$out" "budget 7000 bytes" "Codex did not use its smaller byte budget"

  pass "Pi keeps the full supervision block, and Codex uses the 7000 byte budget"
}

test_later_withheld_sections_stay_inside_the_budget() {
  local rec root home fakebin out full lp ls budget bytes i
  rec=$(new_world budget-later-sections)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  printf 'manual\n' > "$home/config/backlog-backend"
  {
    printf '%s\n' '# Backlog' '' '## Queued'
    i=1
    while [ "$i" -le 30 ]; do
      printf -- '- [ ] ready-row-with-a-long-identifier-%s - Ready row %s (repo: firstmate) (kind: ship)\n' "$i" "$i"
      i=$((i + 1))
    done
  } > "$home/data/backlog.md"
  printf '%s\n' '- demo [no-mistakes] - a demo project (added 2026-07-01)' > "$home/data/projects.md"
  printf '%s\n' '- sm-one - a secondmate (added 2026-07-01)' > "$home/data/secondmates.md"
  out=$(FM_SESSION_START_BUDGET_BYTES=100000 run_named_harness_session_start claude "$home" "$root" "$fakebin:$BASE_PATH" --part core)
  full=$(printf '%s\n' "$out" | LC_ALL=C wc -c | tr -d ' ')
  lp=$(printf '%s\n' "$out" | grep '^projects: ' | LC_ALL=C wc -c | tr -d ' ')
  ls=$(printf '%s\n' "$out" | grep '^secondmates: ' | LC_ALL=C wc -c | tr -d ' ')
  [ "$lp" -gt 0 ] && [ "$ls" -gt 0 ] || fail "a large budget did not print both registry name lines: $out"
  # Below the full core, so a budgeted section must give way. The cap must
  # hold even though each later registry still prints its WITHHELD line.
  budget=$((full - lp - ls - 1))
  out=$(FM_SESSION_START_BUDGET_BYTES=$budget run_named_harness_session_start claude "$home" "$root" "$fakebin:$BASE_PATH" --part core)
  bytes=$(printf '%s\n' "$out" | LC_ALL=C wc -c | tr -d ' ')
  [ "$bytes" -le "$budget" ] || fail "the core grew to $bytes bytes past its $budget byte budget: $out"
  assert_contains "$out" "NEXT STEP" "the closing text was dropped"

  pass "the core stays inside its budget when later sections print their WITHHELD lines"
}

test_fleet_rows_print_before_a_slow_later_read_finishes() {
  local rec root home fakebin outfile release pid i status=0 out
  rec=$(new_world fleet-rows-stream)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  release="$home/release-slow-read"
  cat > "$fakebin/herdr" <<SH
#!/usr/bin/env bash
set -u
if [ "\${1:-}" = pane ] && [ "\${2:-}" = get ]; then
  [ "\${3:-}" = p-live ] && exit 0
  if [ "\${3:-}" = p-hold ]; then
    n=0
    while [ ! -e "$release" ] && [ "\$n" -lt 1200 ]; do sleep 0.1; n=\$((n + 1)); done
    exit 0
  fi
  exit 1
fi
exit 1
SH
  chmod +x "$fakebin/herdr"
  printf 'window=sess:p-live\nkind=ship\nbackend=herdr\n' > "$home/state/task-a-live.meta"
  printf 'window=sess:p-hold\nkind=ship\nbackend=herdr\n' > "$home/state/task-b-hold.meta"

  outfile="$home/session-start.out"
  FM_HOME_SUMMARY_TIMEOUT=5 FM_SESSION_START_ENDPOINT_TIMEOUT=100 \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH" > "$outfile" 2>&1 &
  pid=$!
  i=0
  while ! grep -q '^task-a-live kind=ship' "$outfile" 2>/dev/null && [ "$i" -lt 600 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  if ! grep -q '^task-a-live kind=ship' "$outfile"; then
    touch "$release"
    wait "$pid" || true
    fail "a completed fleet row did not print while a later endpoint read was still running: $(cat "$outfile")"
  fi
  if grep -q '^task-b-hold ' "$outfile"; then
    touch "$release"
    wait "$pid" || true
    fail "the held endpoint read finished before its release"
  fi
  touch "$release"
  wait "$pid" || status=$?
  expect_code 0 "$status" "the digest failed after the slow read finished"
  out=$(cat "$outfile")
  assert_contains "$out" "task-b-hold kind=ship project=- endpoint=alive" "the slow task row was lost"
  [ "$(grep -c '^task-a-live ' "$outfile")" -eq 1 ] || fail "the first fleet row did not print exactly once: $out"

  pass "each fleet row prints as its endpoint read finishes, before a slow later read ends"
}

test_withheld_project_command_reads_the_file() {
  local rec root home fakebin out cmd shown status=0
  rec=$(new_world withheld-cmd)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  printf '%s\n' '- demo [no-mistakes] - a demo project (added 2026-07-01)' > "$home/data/projects.md"
  out=$(run_named_harness_session_start claude "$home" "$root" "$fakebin:$BASE_PATH" --part core)
  cmd=$(printf '%s\n' "$out" | sed -n 's/^WITHHELD projects lines :: //p' | head -1)
  [ -n "$cmd" ] || fail "core did not print a project retrieval command: $out"
  shown=$(bash -c "$cmd") || status=$?
  expect_code 0 "$status" "the project retrieval command failed"
  assert_contains "$shown" "- demo [no-mistakes] - a demo project (added 2026-07-01)" \
    "the project retrieval command did not print the registry"

  pass "a WITHHELD project command reads the registry and changes nothing"
}

test_core_budget_fits_a_small_home_and_keeps_a_large_fleet() {
  local rec root home fakebin out bytes i
  rec=$(new_world core-budget)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" claude
  out=$(FM_FAKE_HARNESS=claude run_named_harness_session_start claude "$home" "$root" "$fakebin:$BASE_PATH" --part core)
  bytes=$(printf '%s\n' "$out" | wc -c | tr -d ' ')
  [ "$bytes" -le 8500 ] || fail "claude core was $bytes bytes, above the 8500 budget: $out"
  assert_contains "$out" "budget 8500 bytes" "claude core did not name its budget"

  make_fake_ps_harness "$fakebin" codex
  out=$(FM_FAKE_HARNESS=codex run_named_harness_session_start codex "$home" "$root" "$fakebin:$BASE_PATH" --part core)
  bytes=$(printf '%s\n' "$out" | wc -c | tr -d ' ')
  [ "$bytes" -le 7000 ] || fail "codex core was $bytes bytes, above the 7000 budget: $out"
  assert_contains "$out" "budget 7000 bytes" "codex core did not name its budget"

  make_fake_ps_harness "$fakebin" claude
  i=1
  while [ "$i" -le 40 ]; do
    printf 'kind=ship\nproject=firstmate\n' > "$home/state/fleet-$i.meta"
    i=$((i + 1))
  done
  {
    printf '%s\n' '# Backlog' '' '## Queued'
    i=1
    while [ "$i" -le 60 ]; do
      printf -- '- [ ] held-%s - Held row %s (repo: firstmate) (kind: ship) (hold: SECRET-HOLD-REASON-%s) (hold-kind: captain)\n' \
        "$i" "$i" "$i"
      i=$((i + 1))
    done
  } > "$home/data/backlog.md"
  printf 'manual\n' > "$home/config/backlog-backend"
  out=$(FM_FAKE_HARNESS=claude run_named_harness_session_start claude "$home" "$root" "$fakebin:$BASE_PATH" --part core)
  i=1
  while [ "$i" -le 40 ]; do
    assert_contains "$out" "fleet-$i kind=ship" "a large fleet dropped fleet-$i"
    i=$((i + 1))
  done
  assert_contains "$out" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: claude" \
    "a large fleet dropped the supervision block"
  assert_contains "$out" "LOCK" "a large fleet dropped the lock section"
  assert_not_contains "$out" "SECRET-HOLD-REASON" "a large fleet printed hold reasons"
  assert_contains "$out" "WITHHELD" "a large fleet did not name an omission"

  pass "a small core stays inside its budget, and a large fleet keeps every row without printing hold reasons"
}

# snapshot_home_records <home>: one checksum line per file under state/ and
# data/, so a retrieval command that writes anything there changes the result.
# The detached network stage's own lock files are skipped: that stage still
# releases them after the digest returns, and no retrieval command takes them.
snapshot_home_records() {
  (cd "$1" && find state data -type f ! -path 'state/.startup-network.lock*' -print 2>/dev/null | LC_ALL=C sort | while IFS= read -r f; do
    [ -f "$f" ] || continue
    printf '%s %s\n' "$(cksum < "$f")" "$f"
  done)
}

# run_every_retrieval_line <out> <home> <root> <path> <label>: runs each
# WITHHELD command and the supervision pointer exactly as printed, from the
# code root, and fails on a nonzero exit or any change under state/ or data/.
# Echoes how many commands it ran.
run_every_retrieval_line() {
  local out=$1 home=$2 root=$3 path=$4 label=$5 cmds cmd before after status n=0
  cmds=$(printf '%s\n' "$out" | sed -n 's/^WITHHELD .* :: //p; s/^Full protocol: //p')
  # The digest's detached network stage still writes its own state files, so
  # let it finish before the snapshot.
  wait_for_network_stage "$home" "$root" >/dev/null 2>&1 || true
  before=$(snapshot_home_records "$home")
  while IFS= read -r cmd; do
    [ -n "$cmd" ] || continue
    n=$((n + 1))
    status=0
    (cd "$root" && env -u CLAUDECODE FM_HOME="$home" PATH="$path" bash -c "$cmd") >/dev/null 2>"$home/retrieval-err" \
      || status=$?
    expect_code 0 "$status" "$label retrieval failed: $cmd: $(cat "$home/retrieval-err")"
  done <<CMDS
$cmds
CMDS
  rm -f "$home/retrieval-err"
  after=$(snapshot_home_records "$home")
  [ "$before" = "$after" ] || fail "$label retrieval commands changed the home records"
  printf '%s\n' "$n"
}

test_every_withheld_command_is_read_only() {
  local rec root home fakebin out n
  if ! command -v tasks-axi >/dev/null 2>&1 || ! command -v node >/dev/null 2>&1; then
    printf 'skip - WITHHELD retrieval commands need a real tasks-axi and node\n'
    return 0
  fi
  rec=$(new_world withheld-all)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  ln -s "$ROOT/bin" "$root/bin"
  ln -s "$ROOT/docs" "$root/docs"
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  # The fake toolchain stubs node, so the real tasks-axi runs through the real
  # interpreter by absolute path.
  printf '#!/usr/bin/env bash\nexec %q %q "$@"\n' "$(command -v node)" "$(command -v tasks-axi)" > "$fakebin/tasks-axi"
  chmod +x "$fakebin/tasks-axi"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'BACKLOG'
## In flight

- [ ] live-one - Live work (repo: firstmate) (kind: ship)

## Queued

- [ ] held-one - Held work (repo: firstmate) (kind: ship) (hold: captain choice pending) (hold-kind: captain)
- [ ] blocked-one - Blocked work (repo: firstmate) (kind: ship) (blocked-by: live-one)
- [ ] ready-one - Ready work (repo: firstmate) (kind: ship)

## Done
BACKLOG
  printf '%s\n' '- demo [no-mistakes] - a demo project (added 2026-07-01)' > "$home/data/projects.md"
  printf 'window=fm-sess:live-one\nproject=firstmate\nkind=ship\n' > "$home/state/live-one.meta"

  out=$(FM_SESSION_START_BUDGET_BYTES=1 run_named_harness_session_start claude "$home" "$root" "$fakebin:$BASE_PATH" --part core)
  assert_contains "$out" "WITHHELD backlog held=" "a tight budget did not withhold the backlog: $out"
  assert_contains "$out" "Full protocol: " "the Claude supervision block named no full-protocol command"
  n=$(run_every_retrieval_line "$out" "$home" "$root" "$fakebin:$BASE_PATH" "tasks-axi tight budget") \
    || fail "a tight-budget retrieval command failed"
  [ "$n" -ge 6 ] || fail "expected at least six retrieval lines under a tight budget, ran $n: $out"

  out=$(run_named_harness_session_start claude "$home" "$root" "$fakebin:$BASE_PATH" --part core)
  assert_contains "$out" "WITHHELD hold reasons :: " "a normal budget did not name the hold-reason command: $out"
  run_every_retrieval_line "$out" "$home" "$root" "$fakebin:$BASE_PATH" "tasks-axi normal budget" >/dev/null

  printf 'manual\n' > "$home/config/backlog-backend"
  out=$(FM_SESSION_START_BUDGET_BYTES=1 run_named_harness_session_start claude "$home" "$root" "$fakebin:$BASE_PATH" --part core)
  assert_contains "$out" "WITHHELD backlog in_flight=" "a manual backend did not withhold the backlog: $out"
  run_every_retrieval_line "$out" "$home" "$root" "$fakebin:$BASE_PATH" "manual tight budget" >/dev/null

  pass "every WITHHELD command and the supervision pointer run as printed, exit 0, and change no home record"
}

test_budgeted_sections_leave_room_for_the_closing_text() {
  local rec root home fakebin out bytes full budget i
  rec=$(new_world budget-tail)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  printf 'manual\n' > "$home/config/backlog-backend"
  {
    printf '%s\n' '# Backlog' '' '## Queued'
    i=1
    while [ "$i" -le 30 ]; do
      printf -- '- [ ] ready-row-with-a-long-identifier-%s - Ready row %s (repo: firstmate) (kind: ship)\n' "$i" "$i"
      i=$((i + 1))
    done
  } > "$home/data/backlog.md"
  out=$(FM_SESSION_START_BUDGET_BYTES=100000 run_named_harness_session_start claude "$home" "$root" "$fakebin:$BASE_PATH" --part core)
  assert_contains "$out" "ready-row-with-a-long-identifier-30" "a large budget did not print the ready ids"
  full=$(printf '%s\n' "$out" | LC_ALL=C wc -c | tr -d ' ')
  # One byte short of the whole core: the backlog summary still fits in
  # front of the closing text, but not together with it.
  budget=$((full - 1))
  out=$(FM_SESSION_START_BUDGET_BYTES=$budget run_named_harness_session_start claude "$home" "$root" "$fakebin:$BASE_PATH" --part core)
  bytes=$(printf '%s\n' "$out" | LC_ALL=C wc -c | tr -d ' ')
  [ "$bytes" -le "$budget" ] || fail "the core grew to $bytes bytes past its $budget byte budget: $out"
  assert_contains "$out" "WITHHELD backlog in_flight=" "the backlog summary was not withheld"
  assert_not_contains "$out" "ready-row-with-a-long-identifier-30" "the withheld summary still printed its ids"
  assert_contains "$out" "NEXT STEP" "the closing text was dropped"

  pass "a budgeted section that would push the closing text past the budget is withheld instead"
}

test_pr_follow_guidance_is_opt_in
test_context_digest_absent_empty_present
test_lock_refusal_read_only_path
test_lock_write_failure_read_only_path
test_trace_context_effective_state_is_frozen_after_lock
test_session_lock_concurrent_single_winner
test_output_ordering_diagnostics_lead
test_startup_names_preview_and_absent_parts
test_preference_and_learnings_parts_stay_separate
test_pi_supervision_stays_complete
test_withheld_project_command_reads_the_file
test_core_budget_fits_a_small_home_and_keeps_a_large_fleet
test_every_withheld_command_is_read_only
test_budgeted_sections_leave_room_for_the_closing_text
test_later_withheld_sections_stay_inside_the_budget
test_herdr_backend_diagnostics_follow_real_session_start
test_session_start_relaunches_missing_pi_secondmate
test_deferred_relaunch_is_always_reported
test_inactive_reconcile_never_blocks_the_digest
test_unreachable_network_never_blocks_the_digest
test_deferred_result_reaches_the_agent_when_the_digest_cannot_print_it
test_read_only_session_declares_skipped_network_checks
test_tasks_axi_compatibility_is_probed_once
test_session_start_preserves_ambiguous_pi_process
test_session_start_preserves_transiently_unreadable_tmux
test_session_start_preserves_proven_bare_shell_recovery
test_session_start_relaunches_herdr_husk_secondmate
test_status_tail_bounding
test_fleet_row_status_fields_use_owner_grammar
test_fleet_row_is_never_cut
test_fleet_rows_print_before_a_slow_later_read_finishes
test_orphan_status_logs_are_printed
test_endpoint_liveness_tmux
test_endpoint_liveness_herdr
test_endpoint_read_death_is_isolated_and_reported
test_endpoint_read_hang_is_bounded_and_reported
test_endpoint_bound_rejects_padded_zero
test_perl_timeout_fallback_reports_signal_death_nonzero
test_abnormal_digest_death_banners_and_exits_zero
test_composition_invokes_real_scripts
test_branch_outcome_replay_respects_captain_barrier_and_lease_sweep
test_non_pi_session_start_leaves_branch_state_untouched
test_session_start_seeds_the_outcome_display_tail_while_away
test_backlog_compact_tasks_axi_omits_bodies_and_keeps_metadata
test_backlog_budget_withholds_the_summary
test_backlog_compact_manual_backend_skips_indented_bodies
test_backlog_manual_backend_reads_every_title_line_form
test_backlog_compact_tasks_axi_unavailable_uses_manual_fallback
test_fleet_digest_empty_fleet
test_next_step_sources_x_mode_cadence
test_next_step_afk_delegates_to_daemon
test_next_step_quiet_mode_delegates_to_daemon
test_quiet_record_digest_holds_nothing_for_a_return
test_next_step_afk_legacy_empty_flag_defaults_away
test_supervision_block_exactly_one_and_pi_diagnostic
test_pi_signed_primary_uses_pi_extensions_without_identity_normalization
test_pi_diagnostic_rejects_stale_loaded_marker
test_pi_diagnostic_rejects_handoff_generation_marker
test_pi_diagnostic_accepts_prelock_loaded_marker
test_omp_supervision_block_and_diagnostic
test_omp_diagnostic_checkout_home_keeps_restart_wording_and_names_cause
test_omp_diagnostic_accepts_prelock_loaded_marker
test_pi_diagnostic_rejects_missing_turnend_guard_marker
test_pi_diagnostic_rejects_previous_session_loaded_marker
test_runtime_bound_truncates_loudly_and_exits_zero
test_portable_timeout_escalates_term_resistant_process
test_runtime_bound_leaves_a_healthy_digest_untouched
test_runtime_bound_leaves_harness_ancestry_headroom
test_harness_is_detected_above_the_runtime_bound
test_codex_sessionstart_hook_chain_selects_the_codex_protocol
test_reemit_skips_startup_sweeps_but_keeps_the_wake_drain
test_reemit_cue_survives_the_hook_output_preview
test_agents_baseline_stays_at_true_start_and_reemits_on_every_drifted_pi_compact
test_read_only_pi_compact_refreshes_against_its_own_session_identity
test_codex_unreachable_reset_sources_do_not_claim_instruction_refresh
test_agents_baseline_requires_sha256_and_successful_completion
test_reemit_keeps_repair_ownership_with_the_lock_holder

echo "# fm-session-start.test.sh: all assertions passed"
