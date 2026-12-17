#!/usr/bin/env bash
# Behavior tests for the primary-session delegation-shape guard: the tracked
# hook registration, shared settings boundary, and PreToolUse classifier.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECK="$ROOT/bin/fm-subagent-pretool-check.sh"
TMP_ROOT=$(fm_test_tmproot fm-subagent-pretool-tests)
PRIMARY="$TMP_ROOT/primary"
STATE="$PRIMARY/state"
OUT="$TMP_ROOT/out"
ERR="$TMP_ROOT/err"

mkdir -p "$PRIMARY/bin" "$STATE"
printf '# fixture\n' > "$PRIMARY/AGENTS.md"
git -C "$PRIMARY" init -q

BRIEF_ONLY_ROUTE='first classify the work under the AGENTS.md intake contract, then use bin/fm-brief.sh followed by bin/fm-spawn.sh for dispatched work'
SCOUT_ROUTE='first classify the work under the AGENTS.md intake contract: work already classified as a scout goes to bin/fm-scout.sh "<question>" [project], while authorized ship work and its bounded research go to bin/fm-brief.sh then bin/fm-spawn.sh'

# Every delegation, scheduling, worktree, and task-tracking tool Claude Code
# 2.1.217 offered a primary session in the observed baseline.
# This inventory is shape-classification coverage for the shipped guard and the
# recommended local Claude deny-list hardening list, but tracked settings must
# not ship that Claude-only permissions layer.
DELEGATION_TOOLS='Task Agent Workflow RemoteTrigger Monitor ScheduleWakeup SendMessage EnterWorktree ExitWorktree CronCreate CronDelete CronList TaskCreate TaskGet TaskList TaskUpdate TaskStop TaskOutput'

# Tools that must stay available: denying these would break ordinary work.
PRESERVED_TOOLS='Bash Edit Read Write Skill ToolSearch WebFetch WebSearch NotebookEdit ReportFindings DesignSync PushNotification'

# Session-local todo-list tools. They match a delegation stem but create no
# runnable work, so the guard's plan-only exclusion must allow them.
PLAN_ONLY_TOOLS='TaskCreate TaskUpdate'

# Names the plan-only exclusion must NOT release. Five of them contain a
# plan-only name as a substring and would be let through by a substring rather
# than exact-name match; bare Task is what a shortened entry of "task" would
# release. Together they make the exact-name contract testable instead of
# assumed.
PLAN_ONLY_NEAR_MISSES='TaskCreateAgent TaskCreateWorktree TaskUpdateAgent RemoteTaskCreate Task TaskCreator'

run_tool() {
  local tool=$1 rc=0
  shift
  : > "$OUT"
  : > "$ERR"
  env FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" "$@" \
    "$CHECK" --claude --tool "$tool" > "$OUT" 2> "$ERR" || rc=$?
  return "$rc"
}

expect_allow() {
  local label=$1 tool=$2 rc=0
  shift 2
  run_tool "$tool" "$@" || rc=$?
  [ "$rc" -eq 0 ] || fail "$label ($tool) must allow, got exit $rc: $(cat "$ERR")"
  [ ! -s "$OUT" ] || fail "$label ($tool) allow wrote stdout: $(cat "$OUT")"
  [ ! -s "$ERR" ] || fail "$label ($tool) allow wrote stderr: $(cat "$ERR")"
}

expect_deny() {
  local label=$1 tool=$2 rc=0
  run_tool "$tool" || rc=$?
  [ "$rc" -eq 2 ] || fail "$label ($tool) must deny with exit 2, got $rc"
  [ ! -s "$OUT" ] || fail "$label ($tool) deny wrote stdout: $(cat "$OUT")"
  jq -e '.hookSpecificOutput.hookEventName == "PreToolUse" and .hookSpecificOutput.permissionDecision == "deny"' "$ERR" >/dev/null 2>&1 \
    || fail "$label ($tool) deny omitted Claude's permission decision: $(cat "$ERR")"
  jq -e --arg tool "$tool" '.systemMessage | startswith("[subagent-dispatch]") and contains("blocked tool: " + $tool)' "$ERR" >/dev/null 2>&1 \
    || fail "$label ($tool) deny message lost its code or tool name: $(jq -r '.systemMessage' "$ERR")"
}

# ---------------------------------------------------------------------------
# Delegation-shape PreToolUse guard.
# ---------------------------------------------------------------------------

test_guard_denies_every_currently_known_delegation_tool() {
  local tool
  for tool in $DELEGATION_TOOLS; do
    case "$tool" in
      TaskOutput|TaskStop|TaskGet|TaskList|CronList) continue ;;
      TaskCreate|TaskUpdate) continue ;;
    esac
    expect_deny "known delegation tool" "$tool"
  done
  pass "the guard independently denies every work-creating delegation tool by shape"
}

test_guard_denies_hypothetical_future_tools() {
  # A fixed deny list is fail-open against tools that do not exist yet.
  # None of these names is on any list.
  local tool
  for tool in SubagentCreate SpawnWorker DelegateTask AgentPool WorkflowRun \
              ScheduleJob CronSchedule CreateWorktree DispatchAgent TaskHandoff \
              RemoteExec BackgroundAgent Swarm swarm; do
    expect_deny "future delegation tool" "$tool"
  done
  pass "the guard denies delegation-shaped tools that no deny list knows about yet"
}

test_guard_allows_ordinary_and_observe_only_tools() {
  local tool
  for tool in $PRESERVED_TOOLS; do
    expect_allow "ordinary tool" "$tool"
  done
  # Observing or stopping work that already exists is not creating unaccounted
  # work, and blocking it would strand a runaway task with no way to end it.
  for tool in TaskOutput TaskStop TaskGet TaskList CronList BashOutput KillShell; do
    expect_allow "observe-or-stop tool" "$tool"
  done
  pass "the guard leaves ordinary tools and observe-or-stop operations alone"
}

test_guard_allows_session_local_todo_tools() {
  # These write, so they are not observe-or-stop, but what they write is the
  # harness's session-local todo list: no executor, no agent, no worktree, no
  # schedule, nothing that outlives the session. Denying them stops the primary
  # tracking its own plan and grants no delegation power in exchange.
  local tool
  for tool in $PLAN_ONLY_TOOLS; do
    expect_allow "session-local todo tool" "$tool"
  done
  pass "the guard leaves the session-local todo list alone"
}

test_plan_only_exclusion_is_exact_name() {
  # The plan-only exclusion must never widen by substring or by a shorter stem.
  # Every name here would be released by such a widening and must stay denied.
  local tool
  for tool in $PLAN_ONLY_NEAR_MISSES; do
    expect_deny "plan-only near miss" "$tool"
  done
  pass "the plan-only exclusion releases exactly two names and nothing that merely contains them"
}

test_guard_never_classifies_mcp_tools() {
  # An MCP server names its own tools; a task or agent noun there is common and
  # has nothing to do with fleet dispatch.
  local tool
  for tool in mcp__linear__list_issues mcp__tracker__create_task \
              mcp__acme__spawn_agent mcp__slack__slack_send_message; do
    expect_allow "MCP tool" "$tool"
  done
  pass "MCP tool names are never classified as harness delegation"
}

test_deny_message_defers_to_intake_classification() {
  local actual
  printf '#!/usr/bin/env bash\n' > "$PRIMARY/bin/fm-scout.sh"
  run_tool Agent && fail "scout-present case must still deny"
  actual=$(jq -r '.systemMessage' "$ERR")
  case "$actual" in
    *"$SCOUT_ROUTE"*) ;;
    *) fail "deny must reserve bin/fm-scout.sh for classified scout work: $actual" ;;
  esac
  case "$actual" in
    *'investigation or diagnosis goes to bin/fm-scout.sh'*) fail "deny must not classify all investigation or diagnosis as scout work: $actual" ;;
  esac
  rm -f "$PRIMARY/bin/fm-scout.sh"
  run_tool Agent && fail "scout-absent case must still deny"
  actual=$(jq -r '.systemMessage' "$ERR")
  case "$actual" in
    *"$BRIEF_ONLY_ROUTE"*) ;;
    *) fail "deny must degrade to brief-then-spawn when fm-scout.sh is absent: $actual" ;;
  esac
  pass "deny defers to intake classification and degrades gracefully without fm-scout.sh"
}

test_escape_hatch_allows_deliberate_use() {
  local rc value
  expect_allow "escape hatch set" Agent FM_ALLOW_SUBAGENT=1
  expect_deny "escape hatch unset" Agent
  for value in '' 0 yes true 11; do
    rc=0
    run_tool Agent "FM_ALLOW_SUBAGENT=$value" || rc=$?
    [ "$rc" -eq 2 ] || fail "FM_ALLOW_SUBAGENT='$value' must not release the guard, got exit $rc"
  done
  pass "the single documented escape hatch releases the guard only on the exact opt-in value"
}

test_task_worktree_and_non_firstmate_repo_are_inert() {
  local child="$TMP_ROOT/child" plain="$TMP_ROOT/plain" rc=0
  git -C "$PRIMARY" config user.name fixture
  git -C "$PRIMARY" config user.email fixture@example.test
  git -C "$PRIMARY" add AGENTS.md
  git -C "$PRIMARY" commit -qm fixture
  git -C "$PRIMARY" worktree add -q -b fixture-child "$child"
  mkdir -p "$child/bin" "$child/state"
  printf '# fixture\n' > "$child/AGENTS.md"
  : > "$OUT"
  : > "$ERR"
  FM_ROOT_OVERRIDE="$child" FM_HOME="$child" FM_STATE_OVERRIDE="$child/state" \
    "$CHECK" --claude --tool Agent > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 0 ] || fail "a crewmate task worktree must be out of scope, got exit $rc: $(cat "$ERR")"
  [ ! -s "$OUT" ] || fail "task-worktree no-op wrote stdout: $(cat "$OUT")"
  [ ! -s "$ERR" ] || fail "task-worktree no-op wrote stderr: $(cat "$ERR")"

  mkdir -p "$plain/bin"
  git -C "$plain" init -q
  rc=0
  FM_ROOT_OVERRIDE="$plain" FM_HOME="$plain" FM_STATE_OVERRIDE="$plain/state" \
    "$CHECK" --claude --tool Agent > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 0 ] || fail "a non-firstmate repo must be out of scope, got exit $rc"
  pass "the guard is inert in a crewmate task worktree and in a non-firstmate repo"
}

test_secondmate_home_is_in_scope() {
  local second="$TMP_ROOT/second" rc=0
  git -C "$PRIMARY" worktree add -q -b fixture-second "$second"
  mkdir -p "$second/bin" "$second/state"
  printf '# fixture\n' > "$second/AGENTS.md"
  printf 'sm-fixture\n' > "$second/.fm-secondmate-home"
  FM_ROOT_OVERRIDE="$second" FM_HOME="$second" FM_STATE_OVERRIDE="$second/state" \
    "$CHECK" --claude --tool Agent > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 2 ] || fail "a marked secondmate home operates a fleet and must be guarded, got exit $rc"
  pass "a marked secondmate home is guarded even though it is a linked worktree"
}

test_stdin_transports_and_output_shapes() {
  local rc=0
  : > "$OUT"; : > "$ERR"
  printf '%s' '{"tool_name":"Agent","tool_input":{"prompt":"go"}}' \
    | FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
      "$CHECK" --claude > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 2 ] || fail "Claude-shaped stdin must deny, got exit $rc"
  [ ! -s "$OUT" ] || fail "Claude deny wrote stdout, which makes Claude ignore the deny: $(cat "$OUT")"

  rc=0
  : > "$OUT"; : > "$ERR"
  printf '%s' '{"toolName":"Agent"}' \
    | FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
      "$CHECK" > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 2 ] || fail "Grok-shaped stdin must deny, got exit $rc"
  jq -e '.decision == "deny" and (.reason | startswith("[subagent-dispatch]"))' "$OUT" >/dev/null 2>&1 \
    || fail "default deny mode must write a Grok decision object on stdout: $(cat "$OUT")"

  rc=0
  : > "$OUT"; : > "$ERR"
  printf '%s' '{"tool_name":"Bash","tool_input":{"command":"ls"}}' \
    | FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
      "$CHECK" --claude > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 0 ] || fail "Bash through stdin must allow, got exit $rc"
  [ ! -s "$OUT" ] && [ ! -s "$ERR" ] || fail "stdin allow wrote output"
  pass "both stdin transports classify correctly and Claude's deny keeps stdout empty"
}

test_malformed_transport_fails_open() {
  local rc payload
  for payload in '{not-json' '' '{}' '{"tool_name":null}'; do
    rc=0
    : > "$OUT"; : > "$ERR"
    printf '%s' "$payload" \
      | FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
        "$CHECK" --claude > "$OUT" 2> "$ERR" || rc=$?
    [ "$rc" -eq 0 ] || fail "malformed transport must fail open, payload '$payload' gave exit $rc"
    [ ! -s "$OUT" ] || fail "fail-open path wrote stdout for payload '$payload'"
  done
  pass "malformed, empty, and tool-name-less payloads fail open rather than blocking every tool call"
}

test_missing_jq_stdin_transport_fails_open() {
  local fakebin="$TMP_ROOT/no-jq-bin" bash_bin cat_bin rc=0
  bash_bin=$(command -v bash) || fail "test needs bash to simulate the hook shebang"
  cat_bin=$(command -v cat) || fail "test needs cat to feed stdin without jq"
  mkdir -p "$fakebin"
  ln -sf "$bash_bin" "$fakebin/bash"
  ln -sf "$cat_bin" "$fakebin/cat"
  : > "$OUT"; : > "$ERR"
  printf '%s' '{"tool_name":"Agent"}' \
    | env PATH="$fakebin" FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
      "$CHECK" --claude > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 0 ] || fail "missing jq transport must fail open, got exit $rc: $(cat "$ERR")"
  [ ! -s "$OUT" ] || fail "missing jq fail-open path wrote stdout: $(cat "$OUT")"
  [ ! -s "$ERR" ] || fail "missing jq fail-open path wrote stderr: $(cat "$ERR")"
  pass "missing jq for stdin transport fails open rather than denying every tool call"
}


# A fake jq that records each call and then defers to the real one, so a test
# can prove which payloads the raw fast path decides without starting jq.
make_recording_jq() {  # <dir> <marker>
  local dir=$1 marker=$2 real_jq
  real_jq=$(command -v jq) || fail "test needs jq to wrap"
  mkdir -p "$dir"
  cat > "$dir/jq" <<EOF
#!/usr/bin/env bash
printf 'called\n' >> "$marker"
exec "$real_jq" "\$@"
EOF
  chmod +x "$dir/jq"
}

stdin_rc() {  # <path-prefix> <payload>
  local rc=0
  printf '%s' "$2" \
    | env PATH="${1:+$1:}$PATH" FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
      "$CHECK" --claude > "$OUT" 2> "$ERR" || rc=$?
  printf '%s' "$rc"
}

test_raw_fast_path_skips_jq_without_changing_decisions() {
  local fakebin="$TMP_ROOT/recording-jq" marker="$TMP_ROOT/jq-calls" payload
  make_recording_jq "$fakebin" "$marker"
  for payload in \
    '{"tool_name":"Bash","tool_input":{"command":"git status && ls -la"}}' \
    '{"tool_name":"Read","tool_input":{"file_path":"/home/x/README.md"}}' \
    '{"toolName":"run_terminal_command","toolInput":{"command":"ls"}}'; do
    rm -f "$marker"
    [ "$(stdin_rc "$fakebin" "$payload")" = 0 ] || fail "stem-free payload must allow: $payload"
    [ ! -e "$marker" ] || fail "stem-free payload still started jq: $payload"
  done
  # Each of these spells a stem only through bytes normalization drops, a case
  # change, or a \u escape, so the fast path must hand it to jq and still deny.
  for payload in \
    '{"tool_name":"AGENT"}' \
    '{"tool_name":"Send_Message"}' \
    '{"tool_name":"Ag\tent"}' \
    '{"tool_name":"Ag\\ent"}' \
    '{"tool_name":"Ag\"ent"}' \
    '{"tool_name":"Agent"}' \
    '{"toolName":"spawn.x"}' \
    '{"tool_name":"\u0054ask"}' \
    '{"tool_name":"\u0041\u0067\u0065\u006e\u0074"}'; do
    rm -f "$marker"
    [ "$(stdin_rc "$fakebin" "$payload")" = 2 ] || fail "delegation-shaped payload must still deny: $payload"
    [ -e "$marker" ] || fail "delegation-shaped payload skipped jq: $payload"
  done
  # A stem elsewhere in the payload reaches jq but the tool name still decides.
  payload='{"tool_name":"Bash","tool_input":{"command":"bin/fm-spawn.sh agent task"}}'
  rm -f "$marker"
  [ "$(stdin_rc "$fakebin" "$payload")" = 0 ] || fail "a stem outside the tool name must not deny"
  [ -e "$marker" ] || fail "a stem anywhere in the payload must reach jq"
  pass "the raw stdin fast path allows stem-free payloads without jq and leaves every decision unchanged"
}

# Build a single-line payload of exactly <bytes> bytes from ASCII prefix and
# suffix around stem-free padding, so the raw-scan size bound is tested exactly.
sized_payload() {  # <bytes> <prefix> <suffix>
  local pad=$(( $1 - ${#2} - ${#3} )) fill
  printf -v fill '%*s' "$pad" ''
  printf '%s%s%s' "$2" "${fill// /x}" "$3"
}

test_raw_fast_path_size_bound() {
  local fakebin="$TMP_ROOT/recording-jq" marker="$TMP_ROOT/jq-calls" size payload
  local bash_pre='{"tool_name":"Bash","tool_input":{"command":"' agent_pre='{"tool_name":"Agent","tool_input":{"prompt":"' post='"}}'
  make_recording_jq "$fakebin" "$marker"
  payload=$(sized_payload 65536 "$bash_pre" "$post")
  [ "${#payload}" -eq 65536 ] || fail "fixture payload must be exactly 65536 bytes, got ${#payload}"
  rm -f "$marker"
  [ "$(stdin_rc "$fakebin" "$payload")" = 0 ] || fail "a stem-free payload at the 64 KiB bound must allow"
  [ ! -e "$marker" ] || fail "a stem-free payload at the 64 KiB bound must not start jq"
  for size in 65537 65538 262144; do
    payload=$(sized_payload "$size" "$bash_pre" "$post")
    rm -f "$marker"
    [ "$(stdin_rc "$fakebin" "$payload")" = 0 ] || fail "a stem-free $size-byte payload must still allow"
    [ -e "$marker" ] || fail "a $size-byte payload over the 64 KiB bound must reach jq"
    payload=$(sized_payload "$size" "$agent_pre" "$post")
    rm -f "$marker"
    [ "$(stdin_rc "$fakebin" "$payload")" = 2 ] || fail "a delegation-shaped $size-byte payload must still deny"
    [ -e "$marker" ] || fail "a delegation-shaped $size-byte payload must reach jq"
  done
  pass "payloads over 64 KiB skip the raw scan for jq and keep every decision unchanged"
}

# Reference model of the classification: ASCII lowercase, keep [a-z0-9], then
# exact exclusions and stem substrings. The guard must agree with it for every
# generated name on both transports.
reference_decision() {  # <tool-name>
  local tool=$1 normalized stem
  case "$tool" in mcp__*) printf allow; return ;; esac
  normalized=$(printf '%s' "$tool" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -cd 'a-z0-9')
  for stem in taskoutput taskstop taskget tasklist cronlist bashoutput killshell taskcreate taskupdate; do
    [ "$normalized" != "$stem" ] || { printf allow; return; }
  done
  for stem in agent subagent task workflow cron schedul worktree delegate spawn dispatch handoff remote sendmessage monitor; do
    case "$normalized" in *"$stem"*) printf deny; return ;; esac
  done
  printf allow
}

test_generated_names_match_reference_model() {
  local frags i k name expected rc payload got count=0
  frags=(Agent agent AGENT Task task Output Stop Create Update Get List _ - ' ' . Send Message Cron Schedul Work tree Flow Remote Monitor Spawn Dispatch Hand off Bash Read Edit x 1 'mcp__' $'\xc3\xa9' $'\xe2\x84\xaa' K Kill Shell Delegate Sub)
  RANDOM=4242
  for ((i = 0; i < 150; i++)); do
    name=""
    for ((k = RANDOM % 4 + 1; k > 0; k--)); do
      name+=${frags[RANDOM % ${#frags[@]}]}
    done
    [ -n "$name" ] || continue
    expected=$(reference_decision "$name")
    rc=0
    run_tool "$name" || rc=$?
    got=allow; [ "$rc" -ne 2 ] || got=deny
    [ "$got" = "$expected" ] || fail "--tool '$name' gave $got, reference model says $expected"
    payload=$(jq -cn --arg name "$name" '{tool_name:$name,tool_input:{command:"ls"}}')
    rc=$(stdin_rc "" "$payload")
    got=allow; [ "$rc" -ne 2 ] || got=deny
    [ "$got" = "$expected" ] || fail "stdin '$name' gave $got, reference model says $expected"
    count=$((count + 1))
  done
  pass "$count generated tool names classify identically to the reference model on both transports"
}

# ---------------------------------------------------------------------------
# Peer first-mate exception (config/peer-firstmates).
# ---------------------------------------------------------------------------

PEER_ADDR='bridge:session_01PEERabc'
PEER_FILE="$PRIMARY/config/peer-firstmates"

claude_stdin_rc() {  # <root> <payload> [env...]
  local root=$1 payload=$2 rc=0
  shift 2
  : > "$OUT"; : > "$ERR"
  printf '%s' "$payload" \
    | env FM_ROOT_OVERRIDE="$root" FM_HOME="$root" FM_STATE_OVERRIDE="$root/state" "$@" \
      "$CHECK" --claude > "$OUT" 2> "$ERR" || rc=$?
  printf '%s' "$rc"
}

send_payload() {  # <to>
  jq -cn --arg to "$1" '{tool_name:"SendMessage",tool_input:{to:$to,message:"hello"}}'
}

write_peer_file() {  # <content>
  mkdir -p "$PRIMARY/config"
  printf '%s' "$1" > "$PEER_FILE"
}

test_peer_listed_address_allowed() {
  write_peer_file "# peers
$PEER_ADDR laptop first mate
"
  [ "$(claude_stdin_rc "$PRIMARY" "$(send_payload "$PEER_ADDR")")" = 0 ] \
    || fail "SendMessage to a listed peer address must allow: $(cat "$ERR")"
  [ ! -s "$OUT" ] && [ ! -s "$ERR" ] || fail "peer allow wrote output"
  write_peer_file "$PEER_ADDR"$'\r\n'"bridge:session_02other"
  [ "$(claude_stdin_rc "$PRIMARY" "$(send_payload "bridge:session_02other")")" = 0 ] \
    || fail "a CRLF file with an unterminated last line must still list both peers"
  pass "SendMessage to a listed peer address is allowed"
}

test_peer_unlisted_and_inexact_targets_denied() {
  local to
  write_peer_file "$PEER_ADDR laptop
"
  for to in 'bridge:session_01PEERabcd' 'bridge:session_01PEER' 'BRIDGE:session_01PEERabc' \
            'bridge:session_01peerabc' 'bridge:session_*' 'laptop' 'first' "$PEER_ADDR " \
            " $PEER_ADDR" "$PEER_ADDR"$'\n' 'team-lead' ''; do
    [ "$(claude_stdin_rc "$PRIMARY" "$(send_payload "$to")")" = 2 ] \
      || fail "SendMessage to '$to' is not an exact listed address and must deny"
  done
  [ "$(claude_stdin_rc "$PRIMARY" '{"tool_name":"SendMessage","tool_input":{"to":["bridge:session_01PEERabc"]}}')" = 2 ] \
    || fail "a non-string to must deny"
  [ "$(claude_stdin_rc "$PRIMARY" '{"tool_name":"SendMessage","tool_input":{"message":"hi"}}')" = 2 ] \
    || fail "SendMessage without to must deny"
  pass "unlisted, inexact, and label-only SendMessage targets stay denied"
}

test_peer_file_missing_empty_or_malformed_denies() {
  local content
  rm -f "$PEER_FILE"
  [ "$(claude_stdin_rc "$PRIMARY" "$(send_payload "$PEER_ADDR")")" = 2 ] || fail "missing peer file must deny"
  for content in '' $'\n\n' $'# only a comment\n' "laptop
" "$PEER_ADDR laptop
not-an-address
" " $PEER_ADDR
" "*:session
"; do
    write_peer_file "$content"
    [ "$(claude_stdin_rc "$PRIMARY" "$(send_payload "$PEER_ADDR")")" = 2 ] \
      || fail "peer file '$content' must allow nothing"
  done
  rm -f "$PEER_FILE"
  ln -s "$TMP_ROOT/peer-target" "$PEER_FILE" 2>/dev/null && {
    printf '%s\n' "$PEER_ADDR" > "$TMP_ROOT/peer-target"
    if [ -L "$PEER_FILE" ]; then
      [ "$(claude_stdin_rc "$PRIMARY" "$(send_payload "$PEER_ADDR")")" = 2 ] || fail "a symlinked peer file must allow nothing"
    fi
    rm -f "$PEER_FILE"
  }
  pass "a missing, empty, comment-only, malformed, or symlinked peer file allows nothing"
}

test_peer_file_with_nul_byte_allows_nothing() {
  local content
  # Bash's read drops NUL bytes, so without the NUL refusal the first file
  # would list bridge:session_01PEERabc although its bytes never spell it.
  for content in 'bridge:sess\0ion_01PEERabc\n' "$PEER_ADDR"'\0 junk\n' "$PEER_ADDR"'\n\0' "$PEER_ADDR"'\nbridge:other\0\n'; do
    mkdir -p "$PRIMARY/config"
    printf '%b' "$content" > "$PEER_FILE"
    [ "$(claude_stdin_rc "$PRIMARY" "$(send_payload "$PEER_ADDR")")" = 2 ] \
      || fail "a peer file with a NUL byte ($content) must allow nothing"
  done
  write_peer_file "$PEER_ADDR laptop
"
  [ "$(claude_stdin_rc "$PRIMARY" "$(send_payload "$PEER_ADDR")")" = 0 ] \
    || fail "the same peer without a NUL byte must still allow"
  rm -f "$PEER_FILE"
  pass "a peer file containing any NUL byte allows nothing"
}

test_peer_split_home_secondmate_cannot_use_exception() {
  local second="$TMP_ROOT/second" opshome="$TMP_ROOT/split-sm-home" rc dir
  # FM_ROOT is the primary checkout while FM_HOME (or FM_CONFIG_OVERRIDE)
  # names a secondmate's operational home: the peer file there must not count.
  mkdir -p "$opshome/state" "$opshome/config"
  printf 'sm-split\n' > "$opshome/.fm-secondmate-home"
  printf '%s laptop\n' "$PEER_ADDR" > "$opshome/config/peer-firstmates"
  rc=$(claude_stdin_rc "$PRIMARY" "$(send_payload "$PEER_ADDR")" FM_HOME="$opshome" FM_STATE_OVERRIDE="$opshome/state")
  [ "$rc" = 2 ] || fail "FM_HOME at a secondmate's home must not use the peer exception, got $rc"
  rc=$(claude_stdin_rc "$PRIMARY" "$(send_payload "$PEER_ADDR")" FM_CONFIG_OVERRIDE="$opshome/config")
  [ "$rc" = 2 ] || fail "FM_CONFIG_OVERRIDE inside a secondmate's home must not use the peer exception, got $rc"
  for dir in "$opshome/config/" "$opshome/config//" "$opshome/config/."; do
    rc=$(claude_stdin_rc "$PRIMARY" "$(send_payload "$PEER_ADDR")" FM_CONFIG_OVERRIDE="$dir")
    [ "$rc" = 2 ] || fail "FM_CONFIG_OVERRIDE=$dir inside a secondmate's home must not use the peer exception, got $rc"
  done
  # The same split layout without the marker is a primary and still allows,
  # so the denials above come from the secondmate check, not the layout.
  rm -f "$opshome/.fm-secondmate-home"
  rc=$(claude_stdin_rc "$PRIMARY" "$(send_payload "$PEER_ADDR")" FM_HOME="$opshome" FM_STATE_OVERRIDE="$opshome/state")
  [ "$rc" = 0 ] || fail "an unmarked split home is a primary and must allow a listed peer, got $rc"
  [ -d "$second" ] || fail "secondmate fixture missing"
  rc=$(claude_stdin_rc "$PRIMARY" "$(send_payload "$PEER_ADDR")" FM_HOME="$second" FM_STATE_OVERRIDE="$second/state" FM_CONFIG_OVERRIDE="$opshome/config")
  [ "$rc" = 2 ] || fail "FM_HOME at a marked secondmate worktree must not use the peer exception, got $rc"
  rm -rf "$opshome"
  pass "a split home whose FM_HOME or config dir is a secondmate's home cannot use the peer exception"
}

test_peer_listed_does_not_release_other_tools_or_scopes() {
  local tool rc second="$TMP_ROOT/second"
  write_peer_file "$PEER_ADDR laptop
"
  for tool in ListAgents Agent Task Workflow RemoteTrigger Monitor ScheduleWakeup EnterWorktree CronCreate Send_Message sendmessage; do
    [ "$(claude_stdin_rc "$PRIMARY" "$(jq -cn --arg t "$tool" --arg to "$PEER_ADDR" '{tool_name:$t,tool_input:{to:$to}}')")" = 2 ] \
      || fail "$tool must stay denied with a peer listed"
  done
  # Only the tracked Claude stdin path carries the exception.
  rc=0
  run_tool SendMessage || rc=$?
  [ "$rc" -eq 2 ] || fail "--tool SendMessage has no target and must stay denied"
  rc=0
  : > "$OUT"; : > "$ERR"
  send_payload "$PEER_ADDR" | env FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
    "$CHECK" > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 2 ] || fail "the non-Claude default stdin mode must stay denied, got $rc"
  rc=0
  printf '%s' "{\"toolName\":\"SendMessage\",\"toolInput\":{\"to\":\"$PEER_ADDR\"}}" \
    | env FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
      "$CHECK" --claude > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 2 ] || fail "a Grok-shaped SendMessage must stay denied, got $rc"
  # A secondmate home never honors a peer list, even one in its own config.
  [ -d "$second" ] || fail "secondmate fixture missing"
  mkdir -p "$second/config"
  printf '%s laptop\n' "$PEER_ADDR" > "$second/config/peer-firstmates"
  [ "$(claude_stdin_rc "$second" "$(send_payload "$PEER_ADDR")")" = 2 ] \
    || fail "a secondmate home must not honor a peer list"
  rm -f "$PEER_FILE"
  pass "a listed peer releases only SendMessage on the Claude path of a primary home"
}

test_guard_denies_every_currently_known_delegation_tool
test_guard_denies_hypothetical_future_tools
test_guard_allows_ordinary_and_observe_only_tools
test_guard_allows_session_local_todo_tools
test_plan_only_exclusion_is_exact_name
test_guard_never_classifies_mcp_tools
test_deny_message_defers_to_intake_classification
test_escape_hatch_allows_deliberate_use
test_task_worktree_and_non_firstmate_repo_are_inert
test_secondmate_home_is_in_scope
test_peer_listed_address_allowed
test_peer_unlisted_and_inexact_targets_denied
test_peer_file_missing_empty_or_malformed_denies
test_peer_listed_does_not_release_other_tools_or_scopes
test_peer_file_with_nul_byte_allows_nothing
test_peer_split_home_secondmate_cannot_use_exception
test_stdin_transports_and_output_shapes
test_malformed_transport_fails_open
test_missing_jq_stdin_transport_fails_open
test_raw_fast_path_skips_jq_without_changing_decisions
test_raw_fast_path_size_bound
test_generated_names_match_reference_model
