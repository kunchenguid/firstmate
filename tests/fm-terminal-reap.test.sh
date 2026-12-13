#!/usr/bin/env bash
# Behavior tests for bin/fm-terminal-reap.sh.
#
# Orca and the working-directory scan are faked so each case controls exactly
# which terminals exist and where processes work. The process trees behind the
# terminals are real: idle sessions are real shells, live sessions run a real
# agent stand-in, so the idle and live-agent verdicts come from the same reads
# the script makes on a host.
# The fake scan lists only this suite's processes, so any real browser on the
# test host reads as unknown and is never stopped.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh" || { echo "fm-terminal-reap.test: cannot load tests/lib.sh" >&2; exit 1; }

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
# Every fixture and the cleanup trap work under TMP_ROOT, so it must be a real
# temporary directory and never the checkout.
TMP_ROOT=$(fm_test_tmproot fm-terminal-reap) && [ -n "$TMP_ROOT" ] && [ -d "$TMP_ROOT" ] \
  && TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P) && [ -n "$TMP_ROOT" ] && [ "$TMP_ROOT" != "$ROOT" ] \
  || { echo "fm-terminal-reap.test: cannot create a temporary directory" >&2; exit 1; }
REAP="$ROOT/bin/fm-terminal-reap.sh"

TRACKED_PIDS=()
reap_cleanup() {
  local pid
  for pid in "${TRACKED_PIDS[@]:-}"; do
    [ -n "$pid" ] || continue
    pkill -KILL -P "$pid" 2>/dev/null || true
    kill -KILL "$pid" 2>/dev/null || true
  done
}
# Permission cases lock directories; unlock everything before removal.
trap 'reap_cleanup; chmod -R u+rwx "$TMP_ROOT" 2>/dev/null; fm_test_cleanup' EXIT

STANDIN=$(fm_agent_standin "$TMP_ROOT/standin") || STANDIN=
if [ -n "$STANDIN" ]; then
  mkdir -p "$TMP_ROOT/agent-bin"
  ln -sf "$STANDIN" "$TMP_ROOT/agent-bin/claude"
fi

FB="$TMP_ROOT/fakebin"
mkdir -p "$FB"
cat > "$FB/orca" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FX/orca.log"
case "$1 $2" in
  "terminal list") cat "$FX/list.json" ;;
  "diagnostics memory") cat "$FX/memory.json" ;;
  "terminal show")
    # A per-handle hook changes the world between the listing and the close.
    if [ -x "$FX/onshow-$4" ]; then "$FX/onshow-$4"; fi
    if [ -f "$FX/show-$4.json" ]; then cat "$FX/show-$4.json"
    else printf '{"ok":false,"error":{"code":"terminal_handle_stale"}}\n'; exit 1; fi
    ;;
  "terminal close") printf '%s\n' "$4" >> "$FX/closed.log"; printf '{"ok":true,"result":{}}\n' ;;
  *) printf '{"ok":false}\n'; exit 1 ;;
esac
SH
REAL_LSOF=$(command -v lsof || true)
cat > "$FB/lsof" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -d cwd "*)
    cat "\$FX/lsof.out"
    exit 0
    ;;
  *" -U "*)
    if [ -x "\$FX/lsof-unix.hook" ]; then
      "\$FX/lsof-unix.hook" "\$@"
      exit \$?
    fi
    if [ -f "\$FX/lsof-unix.real" ] && [ -n '$REAL_LSOF' ]; then
      exec '$REAL_LSOF' "\$@"
    fi
    if [ -f "\$FX/lsof-unix.fail" ]; then
      [ -s "\$FX/lsof-unix.fail" ] && cat "\$FX/lsof-unix.fail" >&2
      exit 1
    fi
    cat "\$FX/lsof-unix.out"
    exit 0
    ;;
  *" -iTCP "*)
    if [ -x "\$FX/lsof-tcp.hook" ]; then
      "\$FX/lsof-tcp.hook" "\$@"
      exit \$?
    fi
    if [ -f "\$FX/lsof-tcp.real" ] && [ -n '$REAL_LSOF' ]; then
      exec '$REAL_LSOF' "\$@"
    fi
    if [ -f "\$FX/lsof-tcp.fail" ]; then
      [ -s "\$FX/lsof-tcp.fail" ] && cat "\$FX/lsof-tcp.fail" >&2
      exit 1
    fi
    cat "\$FX/lsof-tcp.out"
    exit 0
    ;;
  *)
    cat "\$FX/lsof.out"
    exit 0
    ;;
esac
SH
# In the process-table snapshot, a pid with a ppid1-<pid> marker reads as an
# orphan whose parent is pid 1.
# ps passes through, except that a pid with a fresh-<pid> marker reads as just
# started, the shape of a pid reused after the reaper's process snapshot.
REAL_PS=$(command -v ps)
cat > "$FB/ps" <<SH
#!/usr/bin/env bash
if [ "\$1" = -p ] && [ "\${3:-}" = -o ] && [ "\${4:-}" = etime= ] && [ -n "\${FX:-}" ] && [ -f "\$FX/fresh-\$2" ]; then
  printf '   00:00\n'; exit 0
fi
# A pid with an argsfail-<pid> marker fails its own command-line read while it
# still runs.
if [ "\$#" = 4 ] && [ "\$1" = -p ] && [ "\$3" = -o ] && [ "\$4" = args= ] && [ -e "\${FX:-/nonexistent}/argsfail-\$2" ]; then
  exit 1
fi
# The process-tree read also holds any extra rows the case adds.
if [ "\$*" = "-axo pid=,ppid=,comm=" ] && [ -s "\${FX:-/nonexistent}/extra-rows" ]; then
  '$REAL_PS' "\$@" || exit
  cat "\$FX/extra-rows"
  exit 0
fi
if [ "\$*" = "-axo pid=,ppid=,etime=,args=" ] && [ -n "\${FX:-}" ] && ls "\$FX"/ppid1-* >/dev/null 2>&1; then
  out=\$('$REAL_PS' "\$@") || exit
  marks=\$(cd "\$FX" && ls ppid1-* | sed 's/^ppid1-//' | tr '\n' ' ')
  printf '%s\n' "\$out" | awk -v marks="\$marks" 'BEGIN { n = split(marks, m, " "); for (i = 1; i <= n; i++) o[m[i]] = 1 }
    (\$1 in o) { \$2 = 1 } { print }'
  exit 0
fi
exec '$REAL_PS' "\$@"
SH
chmod +x "$FB/orca" "$FB/lsof" "$FB/ps"

# Process starters set PID rather than print it: a command substitution would
# wait on the background process and lose the tracked pid in its subshell.
# idle_shell: a real shell with no child, the dead-session shape.
idle_shell() {  # -> PID
  local fifo
  fifo=$(mktemp -u "$TMP_ROOT/fifo.XXXXXX")
  mkfifo "$fifo"
  bash -c 'read -r _ <> "$1"' _ "$fifo" >/dev/null 2>&1 </dev/null &
  PID=$!
  disown "$PID" 2>/dev/null || true
  TRACKED_PIDS+=("$PID")
}

# agent_session: a real shell running the agent stand-in.
agent_session() {  # -> PID
  bash -c '"$1" 600; :' _ "$TMP_ROOT/agent-bin/claude" >/dev/null 2>&1 </dev/null &
  PID=$!
  disown "$PID" 2>/dev/null || true
  TRACKED_PIDS+=("$PID")
}

# orphan_idle_shell: an idle shell reparented to pid 1, so once killed it
# leaves the process table at once instead of lingering as this suite's zombie.
orphan_idle_shell() {  # -> PID
  local fifo pidf
  fifo=$(mktemp -u "$TMP_ROOT/fifo.XXXXXX")
  mkfifo "$fifo"
  pidf=$(mktemp "$TMP_ROOT/pid.XXXXXX")
  ( bash -c 'read -r _ <> "$1"' _ "$fifo" >/dev/null 2>&1 </dev/null & printf '%s\n' "$!" > "$pidf" )
  PID=$(cat "$pidf")
  TRACKED_PIDS+=("$PID")
}

idle_term() {  # <handle> <pty> <path> <title>
  term "$@"
  idle_shell
  session "$2" "$PID"
}

# Terminal and session fixture rows, assembled into Orca's JSON shapes.
fixture_reset() {  # <case>
  FX="$TMP_ROOT/$1"
  export FX
  mkdir -p "$FX"
  : > "$FX/orca.log"; : > "$FX/closed.log"; : > "$FX/lsof.out"
  : > "$FX/lsof-unix.out"; : > "$FX/lsof-tcp.out"
  : > "$FX/terms.tsv"; : > "$FX/sessions.tsv"
}
term() {  # <handle> <pty> <path> <title> [host]
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "${5:-local}" >> "$FX/terms.tsv"
}
session() {  # <pty> <pid>
  printf '%s\t%s\n' "$1" "$2" >> "$FX/sessions.tsv"
}
show() {  # <handle> <pty> <path>
  node -e 'const [h,p,w]=process.argv.slice(1);console.log(JSON.stringify({ok:true,result:{terminal:{handle:h,connected:true,writable:true,executionHostId:"local",ptyId:p,worktreePath:w}}}))' \
    "$1" "$2" "$3" > "$FX/show-$1.json"
}
fixture_write() {
  # shellcheck disable=SC2016 # JavaScript template literals, not shell expansion
  node -e '
const fs = require("fs"); const fx = process.argv[1];
const rows = (f) => fs.readFileSync(`${fx}/${f}`, "utf8").split("\n").filter(Boolean).map((l) => l.split("\t"));
const terminals = rows("terms.tsv").map(([handle, ptyId, worktreePath, title, executionHostId]) =>
  ({ handle, ptyId, worktreePath, title, executionHostId, connected: true, writable: true, orphaned: false }));
const sessions = rows("sessions.tsv").map(([sessionId, pid]) => ({ sessionId, pid: Number(pid) }));
fs.writeFileSync(`${fx}/list.json`, JSON.stringify({ ok: true, result: { terminals, truncated: false } }));
fs.writeFileSync(`${fx}/memory.json`, JSON.stringify({ ok: true, result: { worktrees: [{ sessions }] } }));
' "$FX"
}
cwd_row() {  # <pid> <cwd>
  printf 'p%s\nn%s\n' "$1" "$2" >> "$FX/lsof.out"
}

run_reap() {  # [args...] -> stdout of the reaper; exit status in RC
  RC=0
  OUT=$(PATH="$FB:$PATH" FM_HOME="$HOME_DIR" bash "$REAP" --min-age 0 --browser-min-age 0 "$@" 2>"$FX/stderr") || RC=$?
}

verdict_of() {  # <id> -> "<action> <class>" from the last OUT
  printf '%s\n' "$OUT" | awk -F'\t' -v id="$1" '$4 == id { print $1, $3 }'
}

expect() {  # <id> <action class> <why>
  local got
  got=$(verdict_of "$1")
  [ "$got" = "$2" ] || fail "$3: $1 should read '$2', got '$got' (stderr: $(cat "$FX/stderr"))"
}

clone_worktree() {  # <bare> <dir>
  git clone -q "file://$1" "$2"
}

# build_world: a home with one recorded task, a local secondmate home with its
# own recorded task, and one terminal for every terminal verdict.
build_world() {  # <case>
  local bare p
  fixture_reset "$1"
  HOME_DIR="$FX/home"
  SM_HOME="$FX/sm-home"
  WS="$FX/workspaces"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$SM_HOME/state" "$WS" "$FX/elsewhere"
  printf -- '- sm1 - Test secondmate (home: %s; scope: tests; projects: alpha; added 2026-01-01)\n' "$SM_HOME" \
    > "$HOME_DIR/data/secondmates.md"

  fm_git_init_commit "$FX/src"
  bare="$FX/src.git"
  git clone -q --bare "$FX/src" "$bare"
  for p in fm-t-live fm-landed; do clone_worktree "$bare" "$WS/$p"; done

  fm_write_meta "$HOME_DIR/state/t-live.meta" kind=ship backend=orca terminal=term-task "worktree=$WS/fm-t-live"
  fm_write_meta "$SM_HOME/state/s-task.meta" kind=ship backend=orca terminal=term-smtask "worktree=$FX/sm-wt"

  term term-remote pty-remote "$HOME_DIR" "main successor" ssh-box
  idle_term term-task pty-task "$WS/fm-t-live" fm-t-live
  idle_term term-smtask pty-smtask "$FX/sm-wt" fm-s-task
  idle_term term-twt pty-twt "$WS/fm-t-live" "Terminal 1"
  idle_term term-foreign pty-foreign "$FX/elsewhere" "captain lane"
  idle_term term-captain pty-captain "$HOME_DIR" "Terminal 2"
  idle_term term-untitled pty-untitled "$HOME_DIR" ""
  idle_term term-claude pty-claude "$HOME_DIR" "✳ Claude Code"
  idle_term term-notes pty-notes "$HOME_DIR" "notes"
  idle_term term-m4 pty-m4 "$HOME_DIR" "M4 main successor"
  idle_term term-handoff pty-handoff "$HOME_DIR" "FM handoff"
  idle_term term-idle pty-idle "$HOME_DIR" "fm main successor"
  idle_term term-mfch pty-mfch "$HOME_DIR" "M4 main Firstmate captain handoff"
  idle_term term-stamp pty-stamp "$HOME_DIR" "fm-main-successor-2300Z"
  idle_term term-path pty-path "$HOME_DIR" "eduardo@m4: ~/orca/projects/firstmate"
  idle_term term-branch pty-branch "$HOME_DIR" "zsh (main)"
  idle_term term-nested pty-nested "$HOME_DIR" "zsh (feature(old)-main)"
  idle_term term-unbalanced pty-unbalanced "$HOME_DIR" "zsh (main"
  idle_term term-pathseg pty-pathseg "$HOME_DIR" "user@host: ~/orca/projects/(old)firstmate"
  idle_term term-wordseg pty-wordseg "$HOME_DIR" "zsh [wip]fm"
  idle_term term-leash pty-leash "$HOME_DIR" "leash-drop-2236"
  idle_term term-muse pty-muse "$HOME_DIR" "Muse Code under Astra Opus"
  idle_term term-sm-idle pty-sm-idle "$SM_HOME" "sm1 successor"
  idle_term term-gone pty-gone "$WS/fm-gone" fm-gone
  idle_term term-landed pty-landed "$WS/fm-landed" fm-landed
  term term-nosession pty-none "$HOME_DIR" "old main"
  if [ -n "$STANDIN" ]; then
    local agent
    agent_session
    agent=$PID
    term term-agent pty-agent "$HOME_DIR" "fm main"; session pty-agent "$agent"
    # A session whose agent is still running but whose command-line read
    # fails: an unreadable live process is never ignored as an exited one.
    local hidden i child=
    agent_session
    hidden=$PID
    for i in $(seq 1 100); do
      child=$(pgrep -P "$hidden" 2>/dev/null | head -1) && [ -n "$child" ] && break
      sleep 0.1
    done
    [ -n "$child" ] || fail "the stand-in agent session never started its agent"
    : > "$FX/argsfail-$child"
    term term-hidden pty-hidden "$HOME_DIR" "fm main successor"; session pty-hidden "$hidden"
    # A running process this user may not signal, whose command line cannot
    # be read either, joins an idle session's tree: a denied probe is never
    # proof that it exited.
    ROOTPID=$(ps -axo pid=,ppid=,user= | awk '
      { pid[NR] = $1; user[NR] = $3; parent[$2] = 1 }
      END { for (i = 1; i <= NR; i++) if (user[i] == "root" && pid[i] > 1 && !(pid[i] in parent)) { print pid[i]; exit } }')
    if [ -n "$ROOTPID" ] && ! kill -0 "$ROOTPID" 2>/dev/null; then
      idle_term term-denied pty-denied "$HOME_DIR" "fm main handoff successor"
      printf '%s %s helper\n' "$ROOTPID" "$PID" > "$FX/extra-rows"
      : > "$FX/argsfail-$ROOTPID"
    else
      ROOTPID=
    fi
    # An idle home session that gains an agent between the listing and the
    # close: Orca's fresh read names a session running the stand-in.
    idle_term term-flip pty-flip "$HOME_DIR" "fm main handoff"
    session pty-flip-now "$agent"
    show term-flip pty-flip-now "$HOME_DIR"
  fi
  for p in term-idle:pty-idle:"$HOME_DIR" term-m4:pty-m4:"$HOME_DIR" term-handoff:pty-handoff:"$HOME_DIR" term-sm-idle:pty-sm-idle:"$SM_HOME" \
    term-mfch:pty-mfch:"$HOME_DIR" term-stamp:pty-stamp:"$HOME_DIR" \
    term-gone:pty-gone:"$WS/fm-gone" term-landed:pty-landed:"$WS/fm-landed"; do
    show "${p%%:*}" "$(printf '%s' "$p" | cut -d: -f2)" "${p#*:*:}"
  done
  fixture_write
}

test_dry_run_classifies_every_owner_and_closes_nothing() {
  build_world dry
  run_reap
  [ "$RC" = 0 ] || fail "a dry run over a readable inventory must exit 0, got $RC: $(cat "$FX/stderr")"
  expect term-remote "keep remote" "a terminal on another host is out of scope"
  expect term-task "keep task" "a recorded endpoint belongs to its task"
  expect term-smtask "keep task" "a secondmate home's recorded endpoint belongs to its task"
  expect term-twt "keep task-worktree" "an extra terminal in a recorded task's worktree belongs to that task"
  expect term-foreign "keep foreign" "a terminal outside every home and firstmate worktree is the captain's"
  expect term-captain "keep captain" "an idle default-titled tab in a home root is the captain's own"
  expect term-untitled "keep captain" "an idle untitled tab in a home root is the captain's own"
  expect term-claude "keep captain" "a program-written title that names no firstmate session is the captain's"
  expect term-notes "keep captain" "a captain-chosen title in a home root is the captain's own"
  expect term-m4 "reap idle-session" "a title naming a main successor marks a firstmate session"
  expect term-handoff "reap idle-session" "a title naming a handoff matches in any case"
  expect term-nosession "keep no-session" "a terminal Orca's sweep cannot name is never judged idle"
  expect term-idle "reap idle-session" "a finished firstmate session at its prompt is an orphan"
  expect term-sm-idle "reap idle-session" "a secondmate home root is a home root"
  expect term-mfch "reap idle-session" "a handoff title with firstmate words is a firstmate session"
  expect term-stamp "reap idle-session" "a hyphenated session name still yields whole title words"
  expect term-path "keep captain" "a home-root path in a shell title is not a firstmate session name"
  expect term-branch "keep captain" "a parenthesized branch name is not a firstmate session name"
  expect term-nested "keep captain" "a nested parenthesized branch name is not a firstmate session name"
  expect term-unbalanced "keep captain" "a title whose brackets do not balance is never a firstmate session name"
  expect term-pathseg "keep captain" "a bracketed segment inside a path part never exposes a firstmate word"
  expect term-wordseg "keep captain" "a word a bracketed segment touches is dropped whole"
  expect term-leash "keep captain" "a task-like title naming no firstmate word is the captain's"
  expect term-muse "keep captain" "a program title naming no firstmate word is the captain's"
  expect term-gone "keep unowned-task" "an idle shell in an unrecorded, gone task worktree may belong to another home"
  expect term-landed "keep unowned-task" "an idle shell in an unrecorded, present task worktree may belong to another home"
  if [ -n "$STANDIN" ]; then
    expect term-agent "keep live-agent" "a session running an agent harness is live"
    expect term-hidden "keep busy" "a running process whose command line cannot be read keeps its session"
    if [ -n "${ROOTPID:-}" ]; then
      expect term-denied "keep busy" "a running process this user cannot signal or read keeps its session"
    else
      echo "# SKIP: no childless root process to stand in for an unsignalable one" >&2
    fi
  else
    pass "SKIP: live-agent case (no agent stand-in survives here)"
  fi
  [ ! -s "$FX/closed.log" ] || fail "a dry run must close nothing, closed: $(cat "$FX/closed.log")"
  assert_contains "$OUT" "summary: mode=dry-run" "a dry run must end with its summary line"
  pass "fm-terminal-reap: a dry run classifies every owner and closes nothing"
}

test_min_age_keeps_young_sessions() {
  build_world young
  RC=0
  OUT=$(PATH="$FB:$PATH" FM_HOME="$HOME_DIR" bash "$REAP" --min-age 86400 --no-browsers 2>"$FX/stderr") || RC=$?
  [ "$RC" = 0 ] || fail "the young-session run must exit 0, got $RC"
  expect term-idle "keep young" "a session younger than --min-age may still be launching its agent"
  expect term-m4 "keep young" "the age guard applies to every home-root session"
  pass "fm-terminal-reap: --min-age keeps sessions that may still be launching"
}

test_apply_closes_only_reproven_orphans() {
  local closed want
  build_world apply
  run_reap --apply --no-browsers
  [ "$RC" = 0 ] || fail "an apply whose closes all succeed or skip must exit 0, got $RC: $(cat "$FX/stderr")"
  closed=$(sort "$FX/closed.log" | tr '\n' ' ')
  want='term-handoff term-idle term-m4 term-mfch term-sm-idle term-stamp '
  [ "$closed" = "$want" ] || fail "--apply must close exactly the orphans; want '$want', got '$closed'"
  expect term-idle "closed idle-session" "an apply reports each close"
  expect term-landed "keep unowned-task" "an apply never closes a terminal in an unrecorded task worktree"
  expect term-gone "keep unowned-task" "an apply never closes a terminal in an unrecorded, gone task worktree"
  expect term-path "keep captain" "an apply never closes a home-root tab whose title only holds a path"
  if [ -n "$STANDIN" ]; then
    expect term-flip "skipped idle-session:now-alive" "a session that gained an agent since the listing must be skipped"
  else
    pass "SKIP: apply re-proof case (no agent stand-in survives here)"
  fi
  assert_contains "$OUT" "summary: mode=apply" "an apply must end with its summary line"
  pass "fm-terminal-reap: --apply closes only orphans it re-proves just before closing"
}

# Each terminal here is a reap candidate when listed, and a hook on Orca's
# fresh read changes one fact before the close.
test_apply_reproves_facts_that_change_before_the_close() {
  local closed
  fixture_reset late
  HOME_DIR="$FX/home"
  mkdir -p "$HOME_DIR/state"

  idle_term term-replaced pty-replaced "$HOME_DIR" "fm main successor"
  idle_shell; session pty-replaced-now "$PID"
  show term-replaced pty-replaced-now "$HOME_DIR"

  idle_term term-late-ok pty-late-ok "$HOME_DIR" "fm main ok"
  show term-late-ok pty-late-ok "$HOME_DIR"

  # The captain renames a home tab while the apply works through others.
  idle_term term-retitle pty-retitle "$HOME_DIR" "fm main retitle"
  show term-retitle pty-retitle "$HOME_DIR"
  printf '#!/usr/bin/env bash\nsed "s/fm main retitle/notes/" %q > %q.new && mv %q.new %q\n' \
    "$FX/list.json" "$FX/list.json" "$FX/list.json" "$FX/list.json" > "$FX/onshow-term-retitle"

  if [ -n "$STANDIN" ]; then
    # An agent that starts inside the classified session itself, after the
    # first liveness read: the session shell runs it once a trigger appears,
    # and the hook fires it on the second fresh read, the pid check.
    local fifo trigger
    fifo=$(mktemp -u "$TMP_ROOT/fifo.XXXXXX"); mkfifo "$fifo"
    trigger="$FX/start-agent"
    bash -c 'while :; do if [ -e "$2" ]; then "$1" 600; exit 0; fi; read -r -t 1 _ <> "$3"; done' \
      _ "$TMP_ROOT/agent-bin/claude" "$trigger" "$fifo" >/dev/null 2>&1 </dev/null &
    PID=$!
    disown "$PID" 2>/dev/null || true
    TRACKED_PIDS+=("$PID")
    term term-late-agent pty-late-agent "$HOME_DIR" "fm main late agent"
    session pty-late-agent "$PID"
    show term-late-agent pty-late-agent "$HOME_DIR"
    cat > "$FX/onshow-term-late-agent" <<HOOK
#!/usr/bin/env bash
n=\$(( \$(cat '$FX/shows-late-agent' 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "\$n" > '$FX/shows-late-agent'
[ "\$n" -eq 2 ] || exit 0
: > '$trigger'
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
  pgrep -P $PID >/dev/null 2>&1 && exit 0
  sleep 0.2
done
HOOK
  fi
  # The listed session exits, so the liveness read says missing, and a new
  # session takes over the same terminal before the close.
  local exited
  term term-missing pty-missing "$HOME_DIR" "fm main missing"
  orphan_idle_shell; exited=$PID; session pty-missing "$exited"
  idle_shell; session pty-missing-now "$PID"
  show term-missing pty-missing-now "$HOME_DIR"
  mv "$FX/show-term-missing.json" "$FX/show-term-missing.next"
  show term-missing pty-missing "$HOME_DIR"
  cat > "$FX/onshow-term-missing" <<HOOK
#!/usr/bin/env bash
n=\$(( \$(cat '$FX/shows-missing' 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "\$n" > '$FX/shows-missing'
if [ "\$n" -eq 1 ]; then
  kill -KILL $exited 2>/dev/null
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    ps -p $exited >/dev/null 2>&1 || exit 0
    sleep 0.1
  done
elif [ "\$n" -eq 2 ]; then
  cp '$FX/show-term-missing.next' '$FX/show-term-missing.json'
fi
HOOK

  chmod +x "$FX"/onshow-*
  fixture_write

  run_reap --no-browsers
  expect term-replaced "reap idle-session" "the listed session is an idle firstmate session"
  expect term-missing "reap idle-session" "the listed session is an idle firstmate session"
  expect term-late-ok "reap idle-session" "the listed session is an idle firstmate session"

  run_reap --apply --no-browsers
  [ "$RC" = 0 ] || fail "an apply whose closes all succeed or skip must exit 0, got $RC: $(cat "$FX/stderr")"
  expect term-replaced "skipped idle-session:now-replaced" "a terminal whose session was replaced since the listing must be skipped"
  expect term-missing "skipped idle-session:now-replaced" "a terminal whose session exited and was replaced since the listing must be skipped"
  expect term-late-ok "closed idle-session" "an unchanged idle firstmate session is still closed"
  expect term-retitle "skipped idle-session:now-retitled" "a home tab renamed off a firstmate title since the listing is the captain's"
  if [ -n "$STANDIN" ]; then
    expect term-late-agent "skipped idle-session:now-alive" "an agent started in the classified session during the checks must keep its terminal"
  else
    pass "SKIP: late agent case (no agent stand-in survives here)"
  fi
  closed=$(sort "$FX/closed.log" | tr '\n' ' ')
  [ "$closed" = 'term-late-ok ' ] || fail "only the unchanged orphan may close, got '$closed'"
  pass "fm-terminal-reap: --apply re-proves the session and title just before each close"
}

# Unreadable is never absent: a record that cannot be read still owns its
# terminal.
test_unreadable_owner_facts_keep_terminals() {
  if [ "$(id -u)" = 0 ]; then
    pass "SKIP: permission cases (root reads through every mode)"
    return 0
  fi
  local closed
  fixture_reset unreadable
  HOME_DIR="$FX/home"
  mkdir -p "$HOME_DIR/state"
  idle_term term-first pty-first "$HOME_DIR" "fm main successor"
  show term-first pty-first "$HOME_DIR"
  idle_term term-second pty-second "$HOME_DIR" "fm main handoff"
  show term-second pty-second "$HOME_DIR"
  fm_write_meta "$HOME_DIR/state/other.meta" kind=ship backend=orca terminal=term-other "worktree=$FX/other-wt"
  printf '#!/usr/bin/env bash\nchmod 000 %q\n' "$HOME_DIR/state/other.meta" > "$FX/onshow-term-first"
  chmod +x "$FX/onshow-term-first"
  fixture_write

  run_reap --apply --no-browsers
  [ "$RC" = 0 ] || fail "an apply whose closes all succeed or skip must exit 0, got $RC: $(cat "$FX/stderr")"
  expect term-first "skipped idle-session:now-unreadable-records" "the final owner read catches records that turn unreadable during terminal checks"
  expect term-second "skipped idle-session:now-unreadable-records" "a close whose fresh record read fails must be skipped"
  closed=$(tr '\n' ' ' < "$FX/closed.log")
  [ -z "$closed" ] || fail "unreadable ownership at the final read must close nothing, got '$closed'"

  : > "$FX/closed.log"
  run_reap --apply --no-browsers
  [ "$RC" = 1 ] || fail "an unreadable task record must fail the inventory with exit 1, got $RC"
  [ ! -s "$FX/closed.log" ] || fail "an unreadable task record must close nothing, closed: $(cat "$FX/closed.log")"
  chmod 644 "$HOME_DIR/state/other.meta"

  # A home or data directory that cannot be searched hides its records, so it
  # fails the inventory rather than reading as a home with none.
  rm -f "$FX/onshow-term-first"
  chmod 000 "$HOME_DIR"
  run_reap --apply --no-browsers
  chmod 755 "$HOME_DIR"
  [ "$RC" = 1 ] || fail "an unsearchable home must fail the inventory with exit 1, got $RC"
  [ ! -s "$FX/closed.log" ] || fail "an unsearchable home must close nothing, closed: $(cat "$FX/closed.log")"
  mkdir -p "$HOME_DIR/data"
  chmod 000 "$HOME_DIR/data"
  run_reap --apply --no-browsers
  chmod 755 "$HOME_DIR/data"
  [ "$RC" = 1 ] || fail "an unsearchable data directory must fail the inventory with exit 1, got $RC"
  [ ! -s "$FX/closed.log" ] || fail "an unsearchable data directory must close nothing, closed: $(cat "$FX/closed.log")"
  # The same holds for the fresh read just before a close.
  : > "$FX/closed.log"
  printf '#!/usr/bin/env bash\nchmod 000 %q\n' "$HOME_DIR" > "$FX/onshow-term-first"
  chmod +x "$FX/onshow-term-first"
  run_reap --apply --no-browsers
  chmod 755 "$HOME_DIR"
  expect term-second "skipped idle-session:now-unreadable-records" "a close whose home turns unsearchable must be skipped"
  closed=$(tr '\n' ' ' < "$FX/closed.log")
  [ -z "$closed" ] || fail "a home turning unsearchable before the close must close nothing, got '$closed'"
  pass "fm-terminal-reap: unreadable records keep their terminals"
}

test_unreadable_inventory_closes_nothing() {
  build_world broken
  printf 'not json\n' > "$FX/list.json"
  run_reap --apply
  [ "$RC" = 1 ] || fail "an unreadable terminal list must exit 1, got $RC"
  [ ! -s "$FX/closed.log" ] || fail "an unreadable inventory must close nothing"
  pass "fm-terminal-reap: an unreadable inventory exits 1 and closes nothing"
}

test_help_prints_only_the_usage_header() {
  local out rc
  out=$("$REAP" --help 2>&1); rc=$?
  [ "$rc" = 0 ] || fail "--help must exit 0, got $rc"
  printf '%s\n' "$out" | grep -q -- '--browsers' || fail "--help must describe --browsers"
  [ "$(printf '%s\n' "$out" | tail -n 1)" = "nothing is closed; 2 on a usage error; 3 when --apply hit a failure." ] \
    || fail "--help must end at the exit-status paragraph, got: $(printf '%s\n' "$out" | tail -n 1)"
  out=$("$REAP" --no-such-flag 2>&1); rc=$?
  [ "$rc" = 2 ] || fail "an unknown argument must exit 2, got $rc"
  ! printf '%s\n' "$out" | grep -q '^set -u' || fail "a usage error must not print the script body"
  pass "fm-terminal-reap: --help and a usage error print only the usage header"
}

# await_exec: wait until a just-started process has replaced this suite's
# forked copy with its own command line, so a heavily loaded host never
# snapshots a starter mid-exec.
await_exec() {  # <pid>
  local mine i
  mine=$(ps -o args= -p "$$" 2>/dev/null) || return 0
  for i in $(seq 1 100); do
    [ "$(ps -o args= -p "$1" 2>/dev/null)" != "$mine" ] && return 0
    sleep 0.1
  done
  fail "process $1 never left this suite's command line"
}

# fake_script: a real process whose command line is node <script> [args...],
# where the script holds one child.
fake_script() {  # <script> [args...] -> PID
  mkdir -p "${1%/*}"
  printf 'sleep 600 & wait\n' > "$1"
  ( exec -a node bash "$@" ) >/dev/null 2>&1 </dev/null &
  PID=$!
  disown "$PID" 2>/dev/null || true
  TRACKED_PIDS+=("$PID")
  await_exec "$PID"
}
# fake_browser: an agent-browser daemon as node runs it.
fake_browser() {  # -> PID
  fake_script "$TMP_ROOT/lib/node_modules/agent-browser/bin/../dist/daemon.js"
}

# fake_headless: a real process whose command line starts with <exe> and
# ends with --headless, with one child.
fake_headless() {  # <exe> -> PID
  ( exec -a "$1" bash -c 'sleep 600 & wait' "$1" --headless ) >/dev/null 2>&1 </dev/null &
  PID=$!
  disown "$PID" 2>/dev/null || true
  TRACKED_PIDS+=("$PID")
  await_exec "$PID"
}
# headless_program: a non-browser program given a browser path and --headless
# as its arguments, with one child.
headless_program() {  # <browser path> -> PID
  bash -c 'sleep 600 & wait' worker "$1" --headless >/dev/null 2>&1 </dev/null &
  PID=$!
  disown "$PID" 2>/dev/null || true
  TRACKED_PIDS+=("$PID")
  await_exec "$PID"
}

test_browsers_are_reaped_only_without_a_live_owner() {
  local gone live task owner reused headless other bridge cfgarg daemonarg
  fixture_reset browsers
  HOME_DIR="$FX/home"
  mkdir -p "$HOME_DIR/state" "$FX/live-dir" "$FX/task-wt"
  fm_write_meta "$HOME_DIR/state/t.meta" kind=ship backend=orca terminal=term-x "worktree=$FX/task-wt"
  fixture_write
  fake_browser; gone=$PID
  fake_browser; live=$PID
  fake_browser; task=$PID
  fake_browser; reused=$PID
  idle_shell; owner=$PID
  # Orphaned --headless processes: a browser executable is a browser root, and
  # another program is not a browser at all, even when a browser path is one of
  # its arguments.
  fake_headless "$TMP_ROOT/browser-bin/chrome-headless-shell"; headless=$PID
  headless_program "$TMP_ROOT/browser-bin/chrome"; other=$PID
  : > "$FX/ppid1-$headless"; : > "$FX/ppid1-$other"
  # A browser path with spaces is one word only when that file exists, so
  # another program's separate arguments never join into one.
  local appexe spaced joined crash
  appexe="$TMP_ROOT/Apps/Google Chrome.app/Contents/MacOS/Google Chrome"
  mkdir -p "${appexe%/*}"; : > "$appexe"
  fake_headless "$appexe"; spaced=$PID
  ( exec -a "$TMP_ROOT/py/python3" bash -c 'sleep 600 & wait' worker.py "Chrome.app/Contents/MacOS/Google Chrome" --headless ) >/dev/null 2>&1 </dev/null &
  joined=$!
  disown "$joined" 2>/dev/null || true
  TRACKED_PIDS+=("$joined")
  await_exec "$joined"
  # A crash handler inside a Playwright browser's .app bundle is part of
  # that browser.
  crash="$TMP_ROOT/ms-playwright/chromium-1/chrome-mac-arm64/Google Chrome for Testing.app/Contents/Frameworks/Google Chrome for Testing Framework.framework/Helpers/chrome_crashpad_handler"
  mkdir -p "${crash%/*}"; : > "$crash"
  ( exec -a "$crash" bash -c 'sleep 600 & wait' "$crash" --monitor-self ) >/dev/null 2>&1 </dev/null &
  crash=$!
  disown "$crash" 2>/dev/null || true
  TRACKED_PIDS+=("$crash")
  await_exec "$crash"
  : > "$FX/ppid1-$spaced"; : > "$FX/ppid1-$joined"; : > "$FX/ppid1-$crash"
  cwd_row "$crash" "$FX/crash-dir"
  cwd_row "$spaced" "$FX/spaced-dir"
  cwd_row "$joined" "$FX/joined-dir"
  # A chrome-devtools-axi bridge is a root, and node scripts given a bridge or
  # daemon path as an argument are not.
  fake_script "$TMP_ROOT/lib/node_modules/chrome-devtools-axi/dist/bin/chrome-devtools-axi-bridge.js"; bridge=$PID
  fake_script "$TMP_ROOT/jobs/worker.js" --config "$TMP_ROOT/jobs/chrome-devtools-axi-bridge.json"; cfgarg=$PID
  fake_script "$TMP_ROOT/jobs/runner.js" "$TMP_ROOT/lib/node_modules/agent-browser/dist/daemon.js"; daemonarg=$PID
  cwd_row "$bridge" "$FX/bridge-dir"
  cwd_row "$cfgarg" "$FX/cfgarg-dir"
  cwd_row "$daemonarg" "$FX/daemonarg-dir"
  cwd_row "$headless" "$FX/headless-dir"
  cwd_row "$other" "$FX/other-dir"
  cwd_row "$gone" "$FX/gone-dir"
  cwd_row "$reused" "$FX/reused-dir"
  cwd_row "$live" "$FX/live-dir"
  cwd_row "$owner" "$FX/live-dir/sub"
  cwd_row "$task" "$FX/task-wt"
  # Identities are recorded only for processes that started before the
  # snapshot's second, so let these age past it.
  sleep 1.2
  run_reap
  [ "$RC" = 0 ] || fail "the browser dry run must exit 0, got $RC: $(cat "$FX/stderr")"
  expect "$gone" "reap owner-gone" "a browser whose working directory is gone has no owner"
  expect "$live" "keep owner-live" "a browser another process still works beside has an owner"
  expect "$task" "keep task" "a browser in a recorded task worktree belongs to that task"
  expect "$headless" "reap owner-gone" "an orphaned headless browser executable is a browser root"
  expect "$other" "" "an orphaned --headless program that is no browser executable must never be listed as a browser"
  expect "$spaced" "reap owner-gone" "an orphaned headless browser at a path with spaces is a browser root"
  expect "$joined" "" "separate arguments of another program never join into a browser path"
  expect "$crash" "reap owner-gone" "an orphaned crash handler inside a Playwright browser bundle is a browser root"
  expect "$bridge" "reap owner-gone" "a chrome-devtools-axi bridge node runs is a browser root"
  expect "$cfgarg" "" "a node script given a bridge path as an argument must never be listed as a browser"
  expect "$daemonarg" "" "a node script given a daemon path as an argument must never be listed as a browser"
  kill -0 "$gone" 2>/dev/null || fail "a dry run must stop no browser"

  run_reap --apply
  [ "$RC" = 0 ] || fail "a terminals-only apply must exit 0, got $RC: $(cat "$FX/stderr")"
  expect "$gone" "reap owner-gone" "--apply without --browsers only lists a browser verdict"
  sleep 0.3
  kill -0 "$gone" 2>/dev/null || fail "--apply without --browsers must stop no browser"

  : > "$FX/fresh-$reused"
  run_reap --apply --browsers
  [ "$RC" = 0 ] || fail "the browser apply must exit 0, got $RC: $(cat "$FX/stderr")"
  expect "$gone" "stopped owner-gone" "an apply stops an ownerless browser"
  expect "$reused" "skipped owner-gone:gone" "a root that reads as started after the snapshot may be a reused pid and is never signalled"
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$gone" 2>/dev/null || break; sleep 0.2; done
  ! kill -0 "$gone" 2>/dev/null || fail "an apply must stop the ownerless browser's root"
  kill -0 "$live" 2>/dev/null || fail "an apply must leave a browser with a live owner running"
  kill -0 "$task" 2>/dev/null || fail "an apply must leave a task's browser running"
  kill -0 "$reused" 2>/dev/null || fail "an apply must never signal a possibly reused pid"
  kill -0 "$other" 2>/dev/null || fail "an apply must never signal a --headless program that is no browser"
  kill -0 "$joined" 2>/dev/null || fail "an apply must never signal a program whose arguments only look like a browser path"
  kill -0 "$cfgarg" 2>/dev/null || fail "an apply must never signal a program given a bridge path"
  kill -0 "$daemonarg" 2>/dev/null || fail "an apply must never signal a program given a daemon path"
  pass "fm-terminal-reap: browsers are stopped only when nothing else works in their directory"
}

test_protected_terminals_and_hourly_schedule() {
  fixture_reset protected
  HOME_DIR="$FX/home"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/data"
  idle_term term_f25f1bc6 pty-excluded "$HOME_DIR" 'fm main'
  idle_term term_f25f1bc6-full-handle pty-excluded-full "$HOME_DIR" 'fm main'
  idle_term term-lock pty-lock "$HOME_DIR" 'fm main'
  printf '%s\n' "$PID" > "$HOME_DIR/state/.lock"
  printf '\nterminal=term-lock\n' > "$HOME_DIR/state/.lock-session"
  fixture_write
  run_reap --apply --no-browsers
  [ "$RC" = 0 ] || fail "protected apply failed"
  expect term_f25f1bc6 'keep protected' 'the explicit terminal exclusion is unconditional'
  expect term_f25f1bc6-full-handle 'keep protected' 'the excluded short handle protects the full handle'
  expect term-lock 'keep task' 'lock endpoint metadata protects the main terminal'
  [ ! -s "$FX/closed.log" ] || fail 'a protected terminal was closed'
  FM_HOME="$HOME_DIR" bash "$REAP" --schedule-plist > "$FX/schedule.plist" || fail 'schedule generation failed'
  python3 - "$FX/schedule.plist" "$HOME_DIR" "$REAP" <<'PY' || fail 'invalid hourly schedule'
import plistlib, sys
with open(sys.argv[1], 'rb') as f:
    p = plistlib.load(f)
assert p['StartInterval'] == 3600
assert p.get('RunAtLoad', False) is False
assert p['EnvironmentVariables']['FM_HOME'] == sys.argv[2]
assert p['ProgramArguments'] == ['/bin/bash', sys.argv[3], '--apply', '--no-browsers']
PY
  pass 'fm-terminal-reap: explicit and lock exclusions survive apply; schedule runs hourly'
}

test_discovered_home_and_lock_ancestry() {
  fixture_reset discovered
  HOME_DIR="$FX/home"
  local other="$FX/unregistered-home"
  mkdir -p "$HOME_DIR/state" "$other/state"
  idle_term term-main-pid pty-main-pid "$HOME_DIR" 'fm main'
  printf '%s\n' "$PID" > "$HOME_DIR/state/.lock"
  idle_term term-other-home pty-other-home "$other" 'fm main'
  idle_term term-elsewhere-task pty-elsewhere-task "$HOME_DIR" 'fm main'
  fm_write_meta "$other/state/live.meta" terminal=term-elsewhere-task kind=ship
  fixture_write
  run_reap --apply --no-browsers
  [ "$RC" = 0 ] || fail 'discovered home apply failed'
  expect term-main-pid 'keep main-lock' 'legacy lock pid inside session protects the main terminal'
  expect term-elsewhere-task 'keep task' 'records from another inventoried home protect a task in the main home'
  expect term-other-home 'keep foreign' 'discovery grants protection without claiming another home for cleanup'
  ! grep -Eq '^(term-main-pid|term-elsewhere-task)$' "$FX/closed.log" || fail 'live owner terminal closed'
  pass 'fm-terminal-reap: discovers other local home records and protects lock process ancestry'
}

# A live helper is an idle shell whose whole title matches sup-writer-*.
# It is not closed on a dry run or on --apply.
test_keep_list_protects_live_helpers() {
  local closed
  fixture_reset helpers
  HOME_DIR="$FX/home"
  mkdir -p "$HOME_DIR/state"

  idle_term term-still pty-still "$HOME_DIR" "fm main still"
  idle_term term-embed pty-embed "$HOME_DIR" "note sup-writer-main"
  idle_term term-promote pty-promote "$HOME_DIR" "fm main promote"
  idle_term term-helper pty-helper "$HOME_DIR" "sup-writer-main"
  idle_term term-secondary pty-secondary "$HOME_DIR" "sup-writer-secondary"
  show term-still pty-still "$HOME_DIR"
  show term-embed pty-embed "$HOME_DIR"
  show term-promote pty-promote "$HOME_DIR"
  show term-helper pty-helper "$HOME_DIR"
  show term-secondary pty-secondary "$HOME_DIR"
  printf '#!/usr/bin/env bash\nsed "s/fm main promote/sup-writer-main/" %q > %q.new && mv %q.new %q\n' \
    "$FX/list.json" "$FX/list.json" "$FX/list.json" "$FX/list.json" > "$FX/onshow-term-promote"
  chmod +x "$FX/onshow-term-promote"
  fixture_write

  run_reap --no-browsers
  [ "$RC" = 0 ] || fail "a helper dry run must exit 0, got $RC: $(cat "$FX/stderr")"
  expect term-helper "keep helper" "the sup-writer-* seed keeps sup-writer-main"
  expect term-secondary "keep helper" "the seed keeps sup-writer-secondary"
  expect term-still "reap idle-session" "an unlisted idle firstmate session is still reaped"
  expect term-embed "reap idle-session" "a title that merely contains the seed is not a seed match"
  expect term-promote "reap idle-session" "the listed title is an idle firstmate session"
  [ ! -s "$FX/closed.log" ] || fail "a dry run must close no helper, closed: $(cat "$FX/closed.log")"
  "$REAP" --help 2>&1 | grep -q 'sup-writer-\*' || fail "--help must name the helper seed"

  run_reap --apply --no-browsers
  [ "$RC" = 0 ] || fail "a helper apply must exit 0, got $RC: $(cat "$FX/stderr")"
  expect term-helper "keep helper" "an apply keeps sup-writer-main"
  expect term-secondary "keep helper" "an apply keeps sup-writer-secondary"
  expect term-still "closed idle-session" "an unlisted orphan is still closed"
  expect term-embed "closed idle-session" "a title that merely contains the seed is still closed"
  expect term-promote "skipped idle-session:helper" "a title that becomes a helper before the close is skipped"
  closed=$(sort "$FX/closed.log" | tr '\n' ' ')
  [ "$closed" = 'term-embed term-still ' ] || fail "apply must close only the unlisted orphans, got '$closed'"
  pass "fm-terminal-reap: live sup-writer helpers are kept on a dry run and on apply"
}

# spawn_headless_under <owner-argv0> <chrome-exe>: start a headless browser
# whose immediate parent carries <owner-argv0> as its command line, and print
# the browser pid. The parent keeps waiting, so it stays live.
spawn_headless_under() {  # <owner-argv0> <chrome-exe> -> PID
  local spawner="$FX/spawn-under.sh" pidfile
  pidfile=$(mktemp "$FX/child.XXXXXX"); rm -f "$pidfile"
  cat > "$spawner" <<'SH'
#!/usr/bin/env bash
( exec -a "$1" bash -c 'sleep 600 & wait' "$1" --headless ) &
printf '%s\n' "$!" > "$2"
wait
SH
  chmod +x "$spawner"
  ( exec -a "$1" bash "$spawner" "$2" "$pidfile" ) >/dev/null 2>&1 </dev/null &
  TRACKED_PIDS+=("$!")
  local i
  for i in $(seq 1 50); do [ -s "$pidfile" ] && break; sleep 0.1; done
  PID=$(cat "$pidfile")
  TRACKED_PIDS+=("$PID")
  await_exec "$PID"
}

test_browsers_reap_only_old_orphans() {
  fixture_reset browser-owners
  HOME_DIR="$FX/home"
  mkdir -p "$HOME_DIR/state"
  fixture_write
  local appexe chrome orphan owned
  appexe="$TMP_ROOT/Apps/Google Chrome.app/Contents/MacOS/Google Chrome"
  mkdir -p "${appexe%/*}"; : > "$appexe"
  chrome="$TMP_ROOT/browser-bin/chrome-headless-shell"
  fake_headless "$chrome"; orphan=$PID
  : > "$FX/ppid1-$orphan"
  cwd_row "$orphan" "$FX/gone-orphan"
  spawn_headless_under "bash -c $chrome" "$chrome"; owned=$PID
  cwd_row "$owned" "$FX/gone-owned"
  # A stable Chrome left headless with its crash handler, which Chrome
  # reparents to pid 1 beside it in the same directory: the handler is part
  # of the browser, never a live owner.
  local stable handler
  mkdir -p "$FX/stable-dir"
  fake_headless "$appexe"; stable=$PID
  handler="$TMP_ROOT/Apps/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/chrome_crashpad_handler"
  mkdir -p "${handler%/*}"; : > "$handler"
  ( exec -a "$handler" bash -c 'sleep 600 & wait' "$handler" --monitor-self ) >/dev/null 2>&1 </dev/null &
  handler=$!
  disown "$handler" 2>/dev/null || true
  TRACKED_PIDS+=("$handler")
  await_exec "$handler"
  # Chrome also starts GoogleUpdater, whose crash handler is reparented to
  # pid 1 and keeps Chrome's directory: it too is part of the browser.
  local updater
  updater="$TMP_ROOT/Library/Application Support/Google/GoogleUpdater/1.0/GoogleUpdater.app/Contents/MacOS/GoogleUpdater"
  mkdir -p "${updater%/*}"; : > "$updater"
  ( exec -a "$updater" bash -c 'sleep 600 & wait' "$updater" --crash-handler ) >/dev/null 2>&1 </dev/null &
  updater=$!
  disown "$updater" 2>/dev/null || true
  TRACKED_PIDS+=("$updater")
  await_exec "$updater"
  : > "$FX/ppid1-$stable"; : > "$FX/ppid1-$handler"; : > "$FX/ppid1-$updater"
  cwd_row "$stable" "$FX/stable-dir"
  cwd_row "$handler" "$FX/stable-dir"
  cwd_row "$updater" "$FX/stable-dir"
  # A worker outside the profile has a live headless Chrome inside it, and
  # Chrome has reparented that profile's crash handler to pid 1. The Chrome
  # is the owner. The same is true of an orphaned Chrome beside another
  # live-parent Chrome in one directory.
  local profile worker shared live_chrome live_parent handler_pw orphan_beside live_beside
  profile="$FX/pw-profile"
  worker="$FX/worker-repo"
  shared="$FX/shared-dir"
  mkdir -p "$profile" "$worker" "$shared"
  spawn_headless_under "node" "$chrome"; live_chrome=$PID
  live_parent=$(ps -o ppid= -p "$live_chrome" | tr -d ' ')
  [ -n "$live_parent" ] || fail "the live Chrome has no parent"
  cwd_row "$live_chrome" "$profile"
  cwd_row "$live_parent" "$worker"
  handler_pw="$TMP_ROOT/ms-playwright/chromium-1/chrome-mac-arm64/Google Chrome for Testing.app/Contents/Frameworks/Google Chrome for Testing Framework.framework/Helpers/chrome_crashpad_handler"
  mkdir -p "${handler_pw%/*}"; : > "$handler_pw"
  ( exec -a "$handler_pw" bash -c 'sleep 600 & wait' "$handler_pw" --database="$profile/Crashpad" ) >/dev/null 2>&1 </dev/null &
  handler_pw=$!
  disown "$handler_pw" 2>/dev/null || true
  TRACKED_PIDS+=("$handler_pw")
  await_exec "$handler_pw"
  : > "$FX/ppid1-$handler_pw"
  cwd_row "$handler_pw" "$profile"
  fake_headless "$chrome"; orphan_beside=$PID
  : > "$FX/ppid1-$orphan_beside"
  cwd_row "$orphan_beside" "$shared"
  spawn_headless_under "node" "$chrome"; live_beside=$PID
  cwd_row "$live_beside" "$shared"
  sleep 1.2
  run_reap --browser-min-age 3600
  [ "$RC" = 0 ] || fail "the browser dry run must exit 0, got $RC: $(cat "$FX/stderr")"
  expect "$orphan" "keep young" "an orphaned browser younger than one hour is never reaped"
  expect "$owned" "" "a headless browser with a live parent is never a reap candidate"
  run_reap --browser-min-age 0
  [ "$RC" = 0 ] || fail "the browser dry run must exit 0, got $RC: $(cat "$FX/stderr")"
  expect "$orphan" "reap owner-gone" "an orphaned headless browser older than the floor is reaped"
  expect "$stable" "reap owner-gone" "an orphaned stable Chrome is reaped even beside its reparented crash handlers"
  expect "$owned" "" "a headless browser with a live parent is never a reap candidate at any age"
  expect "$handler_pw" "keep owner-live" "a live worker's Chrome in that directory keeps the reparented crash handler"
  expect "$live_chrome" "" "a headless browser with a live parent is never a reap candidate"
  expect "$orphan_beside" "keep owner-live" "a live-parent browser in the same directory keeps an orphaned Chrome"
  expect "$live_beside" "" "a headless browser with a live parent is never a reap candidate"
  run_reap --apply --browsers --browser-min-age 0
  [ "$RC" = 0 ] || fail "the browser apply must exit 0, got $RC: $(cat "$FX/stderr")"
  kill -0 "$owned" 2>/dev/null || fail "an apply stopped a browser whose parent is still live"
  kill -0 "$handler_pw" 2>/dev/null || fail "an apply stopped a crash handler while the worker's browser still runs"
  kill -0 "$live_chrome" 2>/dev/null || fail "an apply stopped a browser whose parent is still live"
  kill -0 "$orphan_beside" 2>/dev/null || fail "an apply stopped an orphaned browser while another live browser still uses its directory"
  kill -0 "$live_beside" 2>/dev/null || fail "an apply stopped a browser whose parent is still live"
  pass "fm-terminal-reap: only orphaned headless browsers past the age floor are reaped"
}

# exited_show <handle> <pty> <path>: Orca's record of a pane whose process
# exited: disconnected, unwritable, with an exit cause.
exited_show() {
  node -e 'const [h,p,w]=process.argv.slice(1);console.log(JSON.stringify({ok:true,result:{terminal:{handle:h,connected:false,writable:false,exitCause:{kind:"exit"},executionHostId:"local",ptyId:p,worktreePath:w}}}))' \
    "$1" "$2" "$3" > "$FX/show-$1.json"
}

# build_lanes: Casco-style lanes an external launcher registered, each rooted
# at the lane repository's main checkout, plus one unregistered tab there.
build_lanes() {  # <case>
  local h
  fixture_reset "$1"
  HOME_DIR="$FX/home"
  CASCO="$FX/casco"
  mkdir -p "$HOME_DIR/state"
  fm_git_init_commit "$CASCO"
  CASCO=$(cd "$CASCO" && pwd -P)
  for h in term-lane-idle term-lane-exited term-lane-live term-lane-agent; do
    FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-lane-register.sh" "lane-${h#term-lane-}" \
      --repo "$CASCO" --terminal "$h" >/dev/null || fail "could not register $h"
  done
  idle_term term-lane-idle pty-lane-idle "$CASCO" "n11-g1"
  show term-lane-idle pty-lane-idle "$CASCO"
  # The pane's process exited: Orca's sweep names no session for it.
  term term-lane-exited pty-lane-exited "$CASCO" "n11-g3"
  exited_show term-lane-exited pty-lane-exited "$CASCO"
  # No session in the sweep, but Orca still calls it connected.
  term term-lane-live pty-lane-live "$CASCO" "n11-g4"
  show term-lane-live pty-lane-live "$CASCO"
  if [ -n "$STANDIN" ]; then
    agent_session
    term term-lane-agent pty-lane-agent "$CASCO" "n11-g5"; session pty-lane-agent "$PID"
    show term-lane-agent pty-lane-agent "$CASCO"
  fi
  idle_term term-casco-tab pty-casco-tab "$CASCO" "n11-g9"
  show term-casco-tab pty-casco-tab "$CASCO"
  # A registered handle whose pane Orca roots outside the lane's repository
  # and worktree is not trusted as that lane.
  FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-lane-register.sh" lane-moved \
    --repo "$CASCO" --terminal term-lane-moved >/dev/null || fail "could not register term-lane-moved"
  mkdir -p "$FX/elsewhere"
  idle_term term-lane-moved pty-lane-moved "$FX/elsewhere" "n11-g6"
  show term-lane-moved pty-lane-moved "$FX/elsewhere"
  # A lane another home registered is that home's to reap.
  mkdir -p "$FX/sm-home/state" "$HOME_DIR/data"
  printf -- '- sm1 - Test secondmate (home: %s; scope: tests; projects: alpha; added 2026-01-01)\n' "$FX/sm-home" \
    > "$HOME_DIR/data/secondmates.md"
  FM_HOME="$FX/sm-home" bash "$ROOT/bin/fm-lane-register.sh" lane-other \
    --repo "$CASCO" --terminal term-lane-other >/dev/null || fail "could not register term-lane-other"
  idle_term term-lane-other pty-lane-other "$CASCO" "n11-g7"
  show term-lane-other pty-lane-other "$CASCO"
  fixture_write
}

test_registered_external_lanes_are_reaped() {
  local closed
  build_lanes lanes-dry
  run_reap --no-browsers
  [ "$RC" = 0 ] || fail "a dry run over registered lanes must exit 0, got $RC: $(cat "$FX/stderr")"
  expect term-lane-idle "reap external-lane" "a registered lane whose session holds only a shell is reaped"
  expect term-lane-exited "reap external-lane-exited" "a registered lane whose pane exited is reaped"
  expect term-lane-live "keep no-session" "a registered lane with no session that Orca still calls connected is kept"
  expect term-casco-tab "keep foreign" "an unregistered tab in the lane repository is never firstmate's"
  expect term-lane-moved "keep foreign" "a registered handle rooted outside its lane's repository and worktree is not trusted"
  expect term-lane-other "keep foreign" "another home's registered lane is not this home's to reap"
  if [ -n "$STANDIN" ]; then
    expect term-lane-agent "keep live-agent" "a registered lane still running its agent is kept"
  fi
  [ ! -s "$FX/closed.log" ] || fail "a dry run must close nothing, closed: $(cat "$FX/closed.log")"

  build_lanes lanes-apply
  run_reap --apply --no-browsers
  [ "$RC" = 0 ] || fail "an apply over registered lanes must exit 0, got $RC: $(cat "$FX/stderr")"
  closed=$(sort "$FX/closed.log" | tr '\n' ' ')
  [ "$closed" = 'term-lane-exited term-lane-idle ' ] \
    || fail "--apply must close exactly the idle and exited lanes, got '$closed'"
  expect term-lane-idle "closed external-lane" "an apply reports the idle lane's close"
  expect term-lane-exited "closed external-lane-exited" "an apply reports the exited lane's close"

  # A lane unregistered between the listing and the close is skipped.
  build_lanes lanes-unregistered
  printf '#!/usr/bin/env bash\nrm -f %q\n' "$HOME_DIR/state/external-lanes/lane-exited.lane" > "$FX/onshow-term-lane-exited"
  chmod +x "$FX/onshow-term-lane-exited"
  run_reap --apply --no-browsers
  expect term-lane-exited "skipped external-lane-exited:now-unregistered" "a lane no longer registered at the close is skipped"
  pass "fm-terminal-reap: registered external lanes are reaped once idle or exited, with every re-proof"
}

# first_child_pid <pid>: wait briefly for <pid> to have a child in ps and print it.
first_child_pid() {  # <pid>
  local child="" i
  for i in $(seq 1 50); do
    child=$("$REAL_PS" -axo pid=,ppid= | awk -v p="$1" '$2 == p { print $1; exit }')
    [ -n "$child" ] && { printf '%s' "$child"; return 0; }
    sleep 0.1
  done
  return 1
}

test_browser_sockets_macos_and_linux_fixtures() {
  fixture_reset browser-sock-fixtures
  HOME_DIR="$FX/home"
  mkdir -p "$HOME_DIR/state"
  fixture_write

  local mac_live mac_in mac_int mac_int_child mac_unres mac_zero mac_ident mac_nofd
  local lin_live lin_int lin_int_child lin_nopeer lin_rootpeer lin_nostate lin_conn lin_unconn lin_queued lin_cmdcomma lin_dup
  local tcp_live tcp_int tcp_int_child tcp_closed_listen tcp_out tcp_v6 tcp_queued tcp_unres client_pid devsrv_pid
  idle_shell; client_pid=$PID
  idle_shell; devsrv_pid=$PID

  # macOS ->0x... and abnormal-entry fixture targets
  fake_browser; mac_live=$PID
  fake_script "$TMP_ROOT/lib/node_modules/chrome-devtools-axi/dist/bin/chrome-devtools-axi-bridge.js"; mac_in=$PID
  fake_browser; mac_int=$PID
  mac_int_child=$(first_child_pid "$mac_int") || fail "mac_int child never appeared"
  fake_browser; mac_unres=$PID
  fake_browser; mac_zero=$PID
  fake_browser; mac_ident=$PID
  fake_browser; mac_nofd=$PID

  # Linux ->INO=... fixture targets
  fake_script "$TMP_ROOT/lib/node_modules/chrome-devtools-axi/dist/bin/chrome-devtools-axi-bridge.js"; lin_live=$PID
  fake_browser; lin_int=$PID
  lin_int_child=$(first_child_pid "$lin_int") || fail "lin_int child never appeared"
  fake_browser; lin_nopeer=$PID
  fake_script "$TMP_ROOT/lib/node_modules/chrome-devtools-axi/dist/bin/chrome-devtools-axi-bridge.js"; lin_rootpeer=$PID
  fake_browser; lin_nostate=$PID
  fake_browser; lin_conn=$PID
  fake_browser; lin_unconn=$PID
  fake_browser; lin_queued=$PID
  fake_browser; lin_cmdcomma=$PID
  fake_browser; lin_dup=$PID

  # TCP loopback fixture targets
  fake_headless "$TMP_ROOT/browser-bin/chrome-headless-shell"; tcp_live=$PID
  : > "$FX/ppid1-$tcp_live"
  fake_browser; tcp_int=$PID
  tcp_int_child=$(first_child_pid "$tcp_int") || fail "tcp_int child never appeared"
  fake_headless "$TMP_ROOT/browser-bin/chrome-headless-shell"; tcp_closed_listen=$PID
  : > "$FX/ppid1-$tcp_closed_listen"
  fake_headless "$TMP_ROOT/browser-bin/chrome-headless-shell"; tcp_out=$PID
  : > "$FX/ppid1-$tcp_out"
  fake_headless "$TMP_ROOT/browser-bin/chrome-headless-shell"; tcp_v6=$PID
  : > "$FX/ppid1-$tcp_v6"
  fake_headless "$TMP_ROOT/browser-bin/chrome-headless-shell"; tcp_queued=$PID
  : > "$FX/ppid1-$tcp_queued"
  fake_headless "$TMP_ROOT/browser-bin/chrome-headless-shell"; tcp_unres=$PID
  : > "$FX/ppid1-$tcp_unres"

  local p
  for p in "$mac_live" "$mac_in" "$mac_int" "$mac_unres" "$mac_zero" "$mac_ident" "$mac_nofd" \
    "$lin_live" "$lin_int" "$lin_nopeer" "$lin_rootpeer" "$lin_nostate" "$lin_conn" "$lin_unconn" "$lin_queued" "$lin_cmdcomma" "$lin_dup" \
    "$tcp_live" "$tcp_int" "$tcp_closed_listen" "$tcp_out" "$tcp_v6" "$tcp_queued" "$tcp_unres"; do
    cwd_row "$p" "$FX/gone-$p"
  done

  cat > "$FX/lsof-unix.out" <<EOF
p$mac_live
f10
tunix
d0x00001000
n/tmp/my daemon/agent-browser-mac-live.sock
f11
tunix
d0x00001001
n->0x2000
p$client_pid
f10
tunix
d0x00002000
n->0x1001
f11
tunix
d0x00003001
n->0x3000
p$mac_in
f10
tunix
d0x00003000
n/tmp/axi-mac-dgram.sock
p$mac_int
f10
tunix
d0x00004000
n->0x4001
f11
tunix
d0x00004002
n/tmp/my daemon/agent-browser-mac-int.sock
p$mac_int_child
f10
tunix
d0x00004001
n->0x4000
p$mac_unres
f10
tunix
d0x00005000
n->0xdeadbeef
p$mac_zero
f10
tunix
d0x00006000
n->0x0
p$mac_ident
f10
tunix
d0x00006100
ncan't identify protocol
p$mac_nofd
fNOFD
tunix
n/proc/fd/read-denied
p$lin_live
f23
tunix
d0x0000000000000000
i9000
n/tmp/axi-lin-live.sock type=STREAM
TST=LISTEN
f24
tunix
d0x0000000000000000
i9001
n/tmp/axi-lin-live.sock type=STREAM ->INO=9002 $client_pid,worker,3u
TST=CONNECTED
p$client_pid
f3
tunix
d0x0000000000000000
i9002
ntype=STREAM ->INO=9001 $lin_live,node,24u
TST=CONNECTED
f4
tunix
d0x0000000000000000
i9501
n@abstract-dup type=STREAM
TST=LISTEN
p$lin_int
f23
tunix
d0x0000000000000000
i9100
n/tmp/ab-lin-int.sock type=STREAM
TST=LISTEN
f24
tunix
d0x0000000000000000
i9101
ntype=STREAM ->INO=9102 $lin_int_child,sleep,4u
TST=CONNECTED
p$lin_int_child
f4
tunix
d0x0000000000000000
i9102
ntype=STREAM ->INO=9101 $lin_int,node,24u
TST=CONNECTED
p$lin_nopeer
f24
tunix
d0x0000000000000000
i9201
n/tmp/ab-lin-nopeer.sock type=STREAM
TST=CONNECTED
p$lin_rootpeer
f24
tunix
d0x0000000000000000
i9301
ntype=STREAM ->INO=99999
TST=CONNECTED
p$lin_nostate
f24
tunix
d0x0000000000000000
i9350
ntype=STREAM
p$lin_conn
f24
tunix
d0x0000000000000000
i9360
ntype=STREAM
TST=CONNECTING
p$lin_unconn
f24
tunix
d0x0000000000000000
i9370
ntype=STREAM
TST=UNCONNECTED
p$lin_queued
f23
tunix
d0x0000000000000000
i9400
n/tmp/queued.sock type=STREAM ->INO=9401 $client_pid,worker,5u ->INO=9402 $devsrv_pid,srv,6u
TST=LISTEN
p$lin_cmdcomma
f24
tunix
d0x0000000000000000
i9450
ntype=STREAM ->INO=9451 $client_pid,app 2,0,3u
TST=CONNECTED
p$lin_dup
f23
tunix
d0x0000000000000000
i9501
n@abstract-dup type=STREAM
TST=LISTEN
EOF

  cat > "$FX/lsof-tcp.out" <<EOF
p$tcp_live
f20
tIPv4
n127.0.0.1:9222
TST=LISTEN
TQR=0
TQS=0
f21
tIPv4
n127.0.0.1:9222->127.0.0.1:54321
TST=ESTABLISHED
p$client_pid
f20
tIPv4
n127.0.0.1:54321->127.0.0.1:9222
TST=ESTABLISHED
f21
tIPv4
n127.0.0.1:54322->127.0.0.1:9229
TST=ESTABLISHED
f22
tIPv6
n[::1]:54323->[::1]:9555
TST=ESTABLISHED
f23
tIPv4
n127.0.0.1:54324->127.0.0.1:9666
TST=ESTABLISHED
p$tcp_int_child
f20
tIPv4
n127.0.0.1:9333
TST=LISTEN
f21
tIPv4
n127.0.0.1:9333->127.0.0.1:55555
TST=ESTABLISHED
p$tcp_int
f20
tIPv4
n127.0.0.1:55555->127.0.0.1:9333
TST=ESTABLISHED
p$tcp_closed_listen
f21
tIPv4
n127.0.0.1:9229->127.0.0.1:54322
TST=ESTABLISHED
p$devsrv_pid
f10
tIPv4
n127.0.0.1:3000
TST=LISTEN
f11
tIPv4
n127.0.0.1:3000->127.0.0.1:54400
TST=ESTABLISHED
p$tcp_out
f20
tIPv4
n192.168.1.5:54399->93.184.216.34:443
TST=ESTABLISHED
f21
tIPv4
n127.0.0.1:54400->127.0.0.1:3000
TST=ESTABLISHED
p$tcp_v6
f20
tIPv6
n[::1]:9555
TST=LISTEN
f21
tIPv6
n[::1]:9555->[::1]:54323
TST=ESTABLISHED
p$tcp_queued
f20
tIPv6
n[::ffff:127.0.0.1]:9666
TST=LISTEN
p$tcp_unres
f20
tIPv4
n*:9777
TST=LISTEN
f21
tIPv4
n127.0.0.1:9777->127.0.0.1:54999
TST=ESTABLISHED
EOF

  sleep 1.2
  run_reap
  [ "$RC" = 0 ] || fail "socket fixture dry run must exit 0, got $RC: $(cat "$FX/stderr")"
  expect "$mac_live" "keep client-live" "macOS ->0x peer outside process tree keeps daemon"
  expect "$mac_in" "keep client-live" "macOS incoming ->0x DGRAM peer pointing at bound socket keeps bridge"
  expect "$mac_int" "reap owner-gone" "macOS socket peer inside own process tree allows reap"
  expect "$mac_unres" "keep socket-unknown" "macOS unresolved peer address fails closed"
  expect "$mac_zero" "keep socket-unknown" "macOS ->0x0 ambiguous peer fails closed"
  expect "$mac_ident" "keep socket-unknown" "unidentified Unix socket diagnostic text fails closed"
  expect "$mac_nofd" "keep socket-unknown" "NOFD Unix entry fails closed"
  expect "$lin_live" "keep client-live" "Linux ->INO peer outside process tree keeps bridge"
  expect "$lin_int" "reap owner-gone" "Linux socket peer inside own process tree allows reap"
  expect "$lin_nopeer" "keep socket-unknown" "Linux CONNECTED socket without peer info fails closed"
  expect "$lin_rootpeer" "keep socket-unknown" "Linux ->INO with no visible peer pid fails closed"
  expect "$lin_nostate" "keep socket-unknown" "Linux socket with no TST= state and no peer fails closed"
  expect "$lin_conn" "keep socket-unknown" "Linux CONNECTING socket without peer fails closed"
  expect "$lin_unconn" "reap owner-gone" "Linux UNCONNECTED socket allows reap"
  expect "$lin_queued" "keep client-live" "Linux queued unaccepted clients on LISTEN socket keep daemon"
  expect "$lin_cmdcomma" "keep client-live" "Linux peer command containing spaces and commas still resolves client pid"
  expect "$lin_dup" "keep client-live" "dup'd @abstract unix socket shared with outside pid keeps daemon"
  expect "$tcp_live" "keep client-live" "TCP loopback listener with outside client keeps browser"
  expect "$tcp_int" "reap owner-gone" "TCP loopback listener connected only to own process tree allows reap"
  expect "$tcp_closed_listen" "keep client-live" "accepted local TCP client after listener closed still keeps browser"
  expect "$tcp_out" "reap owner-gone" "outgoing TCP connections to remote host or outside local server do not block reap"
  expect "$tcp_v6" "keep client-live" "IPv6 [::1] TCP listener with outside client keeps browser"
  expect "$tcp_queued" "keep client-live" "client-only queued TCP connection against IPv4-mapped IPv6 listener keeps browser"
  expect "$tcp_unres" "keep socket-unknown" "wildcard TCP listener with unresolved peer fails closed"

  run_reap --apply --browsers
  [ "$RC" = 0 ] || fail "socket fixture apply must exit 0, got $RC: $(cat "$FX/stderr")"
  expect "$mac_int" "stopped owner-gone" "apply stops macOS daemon whose only peer is its own child"
  expect "$lin_int" "stopped owner-gone" "apply stops Linux daemon whose only peer is its own child"
  expect "$lin_unconn" "stopped owner-gone" "apply stops Linux daemon with only UNCONNECTED socket"
  expect "$tcp_int" "stopped owner-gone" "apply stops daemon with only internal TCP peer"
  expect "$tcp_out" "stopped owner-gone" "apply stops headless browser with only outgoing TCP connections"

  for p in "$mac_live" "$mac_in" "$mac_unres" "$mac_zero" "$mac_ident" "$mac_nofd" \
    "$lin_live" "$lin_nopeer" "$lin_rootpeer" "$lin_nostate" "$lin_conn" "$lin_queued" "$lin_cmdcomma" "$lin_dup" \
    "$tcp_live" "$tcp_closed_listen" "$tcp_v6" "$tcp_queued" "$tcp_unres"; do
    kill -0 "$p" 2>/dev/null || fail "apply stopped protected browser $p"
  done
  local i
  for p in "$mac_int" "$lin_int" "$lin_unconn" "$tcp_int" "$tcp_out"; do
    for i in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$p" 2>/dev/null || break; sleep 0.2; done
    ! kill -0 "$p" 2>/dev/null || fail "apply did not stop idle browser $p"
  done
  pass "fm-terminal-reap: socket proof handles macOS ->0x, Linux ->INO, abnormal entries, and TCP peers"
}

test_browser_sockets_fail_closed_and_reprove_before_stop() {
  fixture_reset browser-sock-failclosed
  HOME_DIR="$FX/home"
  mkdir -p "$HOME_DIR/state"
  fixture_write

  local b1 b2 client_pid
  fake_browser; b1=$PID
  idle_shell; client_pid=$PID
  cwd_row "$b1" "$FX/gone-b1"
  sleep 1.2

  # 1) lsof -U fails with error message
  printf 'lsof: permission denied\n' > "$FX/lsof-unix.fail"
  run_reap --apply --browsers
  [ "$RC" = 0 ] || fail "failed unix socket scan must exit 0 while keeping browser, got $RC"
  expect "$b1" "keep socket-unknown" "failed lsof -U keeps browser root"
  kill -0 "$b1" 2>/dev/null || fail "failed lsof -U stopped browser"

  # 2) lsof -U fails silently (exit 1 with empty stderr)
  : > "$FX/lsof-unix.fail"
  run_reap --apply --browsers
  [ "$RC" = 0 ] || fail "silent lsof -U exit 1 must exit 0 while keeping browser, got $RC"
  expect "$b1" "keep socket-unknown" "silent lsof -U exit 1 fails closed"
  kill -0 "$b1" 2>/dev/null || fail "silent lsof -U exit 1 stopped browser"
  rm -f "$FX/lsof-unix.fail"

  # 3) lsof -iTCP fails with error message, exit 2, or partial stdout on exit 1
  printf 'lsof: tcp read failed\n' > "$FX/lsof-tcp.fail"
  run_reap --apply --browsers
  [ "$RC" = 0 ] || fail "failed lsof -iTCP must exit 0 while keeping browser, got $RC"
  expect "$b1" "keep socket-unknown" "failed lsof -iTCP fails closed"
  kill -0 "$b1" 2>/dev/null || fail "failed lsof -iTCP stopped browser"
  rm -f "$FX/lsof-tcp.fail"

  cat > "$FX/lsof-tcp.hook" <<'HOOK'
#!/usr/bin/env bash
printf 'p1\n'
exit 1
HOOK
  chmod +x "$FX/lsof-tcp.hook"
  run_reap --apply --browsers
  [ "$RC" = 0 ] || fail "partial-stdout lsof -iTCP exit 1 must exit 0 while keeping browser, got $RC"
  expect "$b1" "keep socket-unknown" "lsof -iTCP exit 1 with partial stdout fails closed"
  kill -0 "$b1" 2>/dev/null || fail "partial-stdout lsof -iTCP stopped browser"

  cat > "$FX/lsof-tcp.hook" <<'HOOK'
#!/usr/bin/env bash
exit 2
HOOK
  chmod +x "$FX/lsof-tcp.hook"
  run_reap --apply --browsers
  [ "$RC" = 0 ] || fail "lsof -iTCP exit 2 must exit 0 while keeping browser, got $RC"
  expect "$b1" "keep socket-unknown" "lsof -iTCP exit 2 fails closed"
  kill -0 "$b1" 2>/dev/null || fail "lsof -iTCP exit 2 stopped browser"

  # Empty stdout+stderr with exit 1 on lsof -iTCP means zero TCP sockets (dry run stays reap)
  cat > "$FX/lsof-tcp.hook" <<'HOOK'
#!/usr/bin/env bash
exit 1
HOOK
  chmod +x "$FX/lsof-tcp.hook"
  run_reap
  [ "$RC" = 0 ] || fail "empty lsof -iTCP exit 1 dry run must exit 0, got $RC"
  expect "$b1" "reap owner-gone" "lsof -iTCP exit 1 with empty stdout and stderr means zero TCP sockets"
  rm -f "$FX/lsof-tcp.hook"

  # 4) malformed / unparseable lsof -U and -iTCP output, and exit 0 with stderr
  printf 'not-a-valid-lsof-field-line\n' > "$FX/lsof-unix.out"
  run_reap --apply --browsers
  [ "$RC" = 0 ] || fail "malformed lsof -U output must exit 0 while keeping browser, got $RC"
  expect "$b1" "keep socket-unknown" "malformed lsof -U output fails closed"
  kill -0 "$b1" 2>/dev/null || fail "malformed lsof -U output stopped browser"
  : > "$FX/lsof-unix.out"

  printf 'bad-tcp-line\n' > "$FX/lsof-tcp.out"
  run_reap --apply --browsers
  [ "$RC" = 0 ] || fail "malformed lsof -iTCP output must exit 0 while keeping browser, got $RC"
  expect "$b1" "keep socket-unknown" "malformed lsof -iTCP output fails closed"
  kill -0 "$b1" 2>/dev/null || fail "malformed lsof -iTCP output stopped browser"
  : > "$FX/lsof-tcp.out"

  cat > "$FX/lsof-unix.hook" <<'HOOK'
#!/usr/bin/env bash
echo "lsof: incomplete output" >&2
exit 0
HOOK
  chmod +x "$FX/lsof-unix.hook"
  run_reap --apply --browsers
  [ "$RC" = 0 ] || fail "stderr on lsof -U exit 0 must exit 0 while keeping browser, got $RC"
  expect "$b1" "keep socket-unknown" "lsof -U exit 0 with non-empty stderr fails closed"
  kill -0 "$b1" 2>/dev/null || fail "stderr on lsof -U exit 0 stopped browser"
  rm -f "$FX/lsof-unix.hook"

  # 4b) lsof missing from PATH entirely -> fail closed, browser kept
  local nolsof="$FX/nolsof-bin" cmd path_cmd
  mkdir -p "$nolsof"
  ln -sf "$FB/orca" "$nolsof/orca"
  ln -sf "$FB/ps" "$nolsof/ps"
  for cmd in bash node awk sed tr cut grep cat date mktemp rm id uname env sleep head tail sort dirname basename; do
    path_cmd=$(command -v "$cmd" 2>/dev/null || true)
    [ -n "$path_cmd" ] && ln -sf "$path_cmd" "$nolsof/$cmd"
  done
  RC=0
  OUT=$(PATH="$nolsof" FM_HOME="$HOME_DIR" bash "$REAP" --min-age 0 --browser-min-age 0 --apply --browsers 2>"$FX/stderr") || RC=$?
  [ "$RC" = 0 ] || fail "missing lsof must exit 0 while keeping browser, got $RC: $(cat "$FX/stderr")"
  expect "$b1" "keep unknown" "missing lsof fails closed and keeps browser"
  kill -0 "$b1" 2>/dev/null || fail "missing lsof stopped browser"

  # 5) Late-connecting client right before stop_browser signals b1:
  # call 1 is read_inventory, call 2 is apply re-scan before classify_browsers,
  # call 3 is stop_browser's fresh re-proof right before kill -TERM.
  cat > "$FX/lsof-unix.hook" <<HOOK
#!/usr/bin/env bash
n=\$(( \$(cat '$FX/unix-calls' 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "\$n" > '$FX/unix-calls'
if [ "\$n" -ge 3 ]; then
  printf 'p%s\nf10\ntunix\nd0x1111\nn->0x2222\np%s\nf10\ntunix\nd0x2222\nn->0x1111\n' '$b1' '$client_pid'
fi
exit 0
HOOK
  chmod +x "$FX/lsof-unix.hook"
  run_reap --apply --browsers
  [ "$RC" = 0 ] || fail "late-client skip must exit 0, got $RC"
  expect "$b1" "skipped owner-gone:now-client-live" "a client connecting before stop skips stopping the browser"
  kill -0 "$b1" 2>/dev/null || fail "late-client browser was stopped"

  # 6) Late socket scan failure right before stop_browser signals b2
  rm -f "$FX/unix-calls" "$FX/lsof-unix.hook"
  fake_script "$TMP_ROOT/lib/node_modules/chrome-devtools-axi/dist/bin/chrome-devtools-axi-bridge.js"; b2=$PID
  : > "$FX/lsof.out"
  cwd_row "$b2" "$FX/gone-b2"
  sleep 1.2
  cat > "$FX/lsof-unix.hook" <<HOOK
#!/usr/bin/env bash
n=\$(( \$(cat '$FX/unix-calls' 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "\$n" > '$FX/unix-calls'
if [ "\$n" -ge 3 ]; then
  echo "lsof: late scan failed" >&2
  exit 1
fi
exit 0
HOOK
  chmod +x "$FX/lsof-unix.hook"
  run_reap --apply --browsers
  [ "$RC" = 0 ] || fail "late-scan-failure skip must exit 0, got $RC"
  expect "$b2" "skipped owner-gone:now-socket-unknown" "a socket read failing before stop skips stopping the browser"
  kill -0 "$b2" 2>/dev/null || fail "late-scan-failure browser was stopped"
  rm -f "$FX/lsof-unix.hook"
  pass "fm-terminal-reap: socket read failures fail closed and stop_browser re-proves sockets"
}

test_browser_sockets_live_unix_socket_processes() {
  if [ -z "$REAL_LSOF" ]; then
    pass "SKIP: live unix-socket proof (lsof not installed)"
    return 0
  fi
  fixture_reset browser-sock-live
  HOME_DIR="$FX/home"
  mkdir -p "$HOME_DIR/state" \
    "$FX/node_modules/agent-browser/dist" \
    "$FX/node_modules/chrome-devtools-axi/dist/bin"
  fixture_write

  # Short socket root so sun_path stays well under macOS's 104-byte limit even
  # when fm-test-run.sh nests TMPDIR under a deep work directory.
  local sock_root
  sock_root=$(TMPDIR=/tmp fm_test_tmproot fm-reap-sock) || fail "cannot create short socket directory"
  local live_sock="$sock_root/live.sock" int_sock="$sock_root/int.sock" idle_sock="$sock_root/idle.sock"
  local live_daemon ext_client int_daemon idle_bridge live_tcp_daemon tcp_ext_client tcp_port
  cat > "$FX/node_modules/agent-browser/dist/daemon.js" <<'JS'
const net = require("net");
const fs = require("fs");
const { spawn } = require("child_process");
const [target, mode] = process.argv.slice(2);
const srv = net.createServer((c) => { c.on("data", () => {}); });
if (mode === "tcp") {
  srv.listen(0, "127.0.0.1", () => {
    fs.writeFileSync(target + ".port", String(srv.address().port));
  });
  process.on("SIGTERM", () => process.exit(0));
} else {
  srv.listen(target, () => {
    if (mode === "internal") {
      const child = spawn(process.execPath, [
        "-e",
        'const net = require("net"); const c = net.createConnection(process.argv[1], () => { require("fs").writeFileSync(process.argv[1] + ".child", String(process.pid)); }); setTimeout(() => {}, 60000);',
        target,
      ], { stdio: "ignore" });
      process.on("SIGTERM", () => { try { child.kill("SIGTERM"); } catch (_) {} process.exit(0); });
    } else {
      process.on("SIGTERM", () => process.exit(0));
    }
    fs.writeFileSync(target + ".ready", String(process.pid));
  });
}
JS
  cat > "$FX/node_modules/chrome-devtools-axi/dist/bin/chrome-devtools-axi-bridge.js" <<'JS'
const net = require("net");
const fs = require("fs");
const sock = process.argv[2];
const srv = net.createServer((c) => { c.on("data", () => {}); });
srv.listen(sock, () => { fs.writeFileSync(sock + ".ready", String(process.pid)); });
process.on("SIGTERM", () => process.exit(0));
JS

  # a) Daemon with live outside unix-socket client
  node "$FX/node_modules/agent-browser/dist/daemon.js" "$live_sock" external >/dev/null 2>&1 </dev/null &
  live_daemon=$!; disown "$live_daemon" 2>/dev/null || true; TRACKED_PIDS+=("$live_daemon")
  local i
  for i in $(seq 1 50); do [ -s "$live_sock.ready" ] && break; sleep 0.1; done
  [ -s "$live_sock.ready" ] || fail "live unix daemon did not start"
  node -e 'const net = require("net"), fs = require("fs"); const c = net.createConnection(process.argv[1], () => fs.writeFileSync(process.argv[1] + ".client", String(process.pid))); setTimeout(() => {}, 60000);' "$live_sock" >/dev/null 2>&1 </dev/null &
  ext_client=$!; disown "$ext_client" 2>/dev/null || true; TRACKED_PIDS+=("$ext_client")
  for i in $(seq 1 50); do [ -s "$live_sock.client" ] && break; sleep 0.1; done
  [ -s "$live_sock.client" ] || fail "external unix socket client did not connect"

  # b) Daemon whose only client is its own child process
  node "$FX/node_modules/agent-browser/dist/daemon.js" "$int_sock" internal >/dev/null 2>&1 </dev/null &
  int_daemon=$!; disown "$int_daemon" 2>/dev/null || true; TRACKED_PIDS+=("$int_daemon")
  for i in $(seq 1 50); do [ -s "$int_sock.child" ] && break; sleep 0.1; done
  [ -s "$int_sock.child" ] || fail "internal child client did not connect"

  # c) Idle bridge listening on a unix socket with no client
  node "$FX/node_modules/chrome-devtools-axi/dist/bin/chrome-devtools-axi-bridge.js" "$idle_sock" >/dev/null 2>&1 </dev/null &
  idle_bridge=$!; disown "$idle_bridge" 2>/dev/null || true; TRACKED_PIDS+=("$idle_bridge")
  for i in $(seq 1 50); do [ -s "$idle_sock.ready" ] && break; sleep 0.1; done
  [ -s "$idle_sock.ready" ] || fail "idle bridge did not start"

  # d) Daemon listening on loopback TCP with a live outside TCP client
  node "$FX/node_modules/agent-browser/dist/daemon.js" "$FX/tcp-srv" tcp >/dev/null 2>&1 </dev/null &
  live_tcp_daemon=$!; disown "$live_tcp_daemon" 2>/dev/null || true; TRACKED_PIDS+=("$live_tcp_daemon")
  for i in $(seq 1 50); do [ -s "$FX/tcp-srv.port" ] && break; sleep 0.1; done
  [ -s "$FX/tcp-srv.port" ] || fail "live TCP daemon did not start"
  tcp_port=$(cat "$FX/tcp-srv.port")
  node -e 'const net = require("net"), fs = require("fs"); const c = net.createConnection(Number(process.argv[1]), "127.0.0.1", () => fs.writeFileSync(process.argv[2], String(process.pid))); setTimeout(() => {}, 60000);' "$tcp_port" "$FX/tcp-cli.ready" >/dev/null 2>&1 </dev/null &
  tcp_ext_client=$!; disown "$tcp_ext_client" 2>/dev/null || true; TRACKED_PIDS+=("$tcp_ext_client")
  for i in $(seq 1 50); do [ -s "$FX/tcp-cli.ready" ] && break; sleep 0.1; done
  [ -s "$FX/tcp-cli.ready" ] || fail "external TCP client did not connect"

  cwd_row "$live_daemon" "$FX/gone-live"
  cwd_row "$int_daemon" "$FX/gone-int"
  cwd_row "$idle_bridge" "$FX/gone-idle"
  cwd_row "$live_tcp_daemon" "$FX/gone-tcp"
  : > "$FX/lsof-unix.real"
  : > "$FX/lsof-tcp.real"

  sleep 1.2
  run_reap
  [ "$RC" = 0 ] || fail "live unix-socket dry run must exit 0, got $RC: $(cat "$FX/stderr")"
  expect "$live_daemon" "keep client-live" "real lsof keeps shared daemon with live outside unix client"
  expect "$live_tcp_daemon" "keep client-live" "real lsof keeps shared daemon with live outside TCP client"
  expect "$int_daemon" "reap owner-gone" "real lsof allows reaping daemon whose only socket peer is its own child"
  expect "$idle_bridge" "reap owner-gone" "real lsof allows reaping idle bridge listening with no clients"

  run_reap --apply --browsers
  [ "$RC" = 0 ] || fail "live unix-socket apply must exit 0, got $RC: $(cat "$FX/stderr")"
  expect "$live_daemon" "keep client-live" "apply keeps live shared unix daemon"
  expect "$live_tcp_daemon" "keep client-live" "apply keeps live shared TCP daemon"
  expect "$int_daemon" "stopped owner-gone" "apply stops daemon with only internal child peer"
  expect "$idle_bridge" "stopped owner-gone" "apply stops idle bridge"
  kill -0 "$live_daemon" 2>/dev/null || fail "apply stopped live shared unix daemon"
  kill -0 "$live_tcp_daemon" 2>/dev/null || fail "apply stopped live shared TCP daemon"
  for i in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$int_daemon" 2>/dev/null || break; sleep 0.2; done
  ! kill -0 "$int_daemon" 2>/dev/null || fail "apply did not stop internal-peer daemon"
  for i in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$idle_bridge" 2>/dev/null || break; sleep 0.2; done
  ! kill -0 "$idle_bridge" 2>/dev/null || fail "apply did not stop idle bridge"
  pass "fm-terminal-reap: real host lsof proves live unix/TCP clients keep daemons while idle/internal ones stop"
}

fm_test_run \
  test_browsers_reap_only_old_orphans \
  test_keep_list_protects_live_helpers \
  test_protected_terminals_and_hourly_schedule \
  test_discovered_home_and_lock_ancestry \
  test_dry_run_classifies_every_owner_and_closes_nothing \
  test_min_age_keeps_young_sessions \
  test_apply_closes_only_reproven_orphans \
  test_apply_reproves_facts_that_change_before_the_close \
  test_unreadable_owner_facts_keep_terminals \
  test_unreadable_inventory_closes_nothing \
  test_help_prints_only_the_usage_header \
  test_browsers_are_reaped_only_without_a_live_owner \
  test_registered_external_lanes_are_reaped \
  test_browser_sockets_macos_and_linux_fixtures \
  test_browser_sockets_fail_closed_and_reprove_before_stop \
  test_browser_sockets_live_unix_socket_processes
