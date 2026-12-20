#!/usr/bin/env bash
# Behavior tests for bin/fm-quota-alloc.sh recommend: fixture snapshots only,
# public command lines, no state writes, absent config stays silent.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-quota-alloc)
TOOL="$ROOT/bin/fm-quota-alloc.sh"
NOW=1893456000

write_alloc() {  # <home> <captain-harness> <captain-model> [extra-json-file-or-object]
  local home=$1 ch=$2 cm=$3 extra=${4:-} extrafile
  mkdir -p "$home/config" "$home/state"
  extrafile=$(mktemp "$TMP_ROOT/extra.XXXXXX")
  if [ -n "$extra" ] && [ -f "$extra" ]; then
    cat -- "$extra" > "$extrafile"
  elif [ -n "$extra" ]; then
    printf '%s\n' "$extra" > "$extrafile"
  else
    printf '{}\n' > "$extrafile"
  fi
  jq -n --arg ch "$ch" --arg cm "$cm" --slurpfile extra "$extrafile" '{
      switchAwayPercent: 8,
      switchBackPercent: 25,
      minDwellSeconds: 7200,
      resetStaySeconds: 14400,
      setupSinceEpoch: 0,
      seats: {
        captain: {kind: "personal", harness: $ch, model: $cm},
        worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
        helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"}
      }
    } + $extra[0]' > "$home/config/quota-alloc.json"
}

write_dispatch() {  # <home>
  cp "$ROOT/docs/examples/crew-dispatch.quota-alloc.json" "$1/config/crew-dispatch.json"
}

provider() {  # <name> <pct> [stale] [scope] [runway] [resets]
  jq -cn --arg p "$1" --argjson pct "$2" --arg stale "${3:-}" \
    --arg scope "${4:-all_models}" --arg runway "${5:-through_reset}" \
    --arg resets "${6:-}" '{
      provider: $p,
      state: (if $stale == "stale" then {status: "fresh", stale: true}
              else {status: "fresh", stale: false} end),
      windows: (if $resets == "" then [] else [{
        id: "five_hour", kind: "five_hour", percentRemaining: $pct, resetsAt: $resets
      }] end),
      quotaSemantics: {status: "known", effectiveAvailability: [
        {
          scope: $scope, status: "known",
          effectivePercentRemaining: $pct,
          selection: {spendPriority: ($pct / 100)},
          runway: ({status: $runway} +
            (if ($resets != "" and
                 ($runway == "exhausted_now" or $runway == "projected_exhaustion")) then
               {limitingWindowId: "five_hour",
                usableRunwaySeconds: (if $runway == "exhausted_now" then 0 else 43200 end)}
             else {} end))
        } + (if $resets == "" then {} else
              {boundedBy: ["five_hour"], limitingWindowIds: ["five_hour"]}
            end)
      ]}
    }'
}

write_snap() {  # <file> <row-json>...
  local file=$1
  shift
  mkdir -p "$(dirname "$file")"
  printf '%s\n' "$@" | jq -s '{
    generatedAt: "2030-01-01T00:00:00Z",
    schemaVersion: 5,
    providers: .,
    attention: []
  }' > "$file"
}

run_rec() {  # <home> [args...]
  local home=$1
  shift
  env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    "$TOOL" recommend "$@" 2>&1
}

test_absent_config_prints_nothing() {
  local home out rc=0
  home="$TMP_ROOT/absent/home"
  mkdir -p "$home/config" "$home/state"
  write_snap "$TMP_ROOT/absent/snap.json" "$(provider agy 95)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/absent/snap.json") || rc=$?
  expect_code 0 "$rc" "absent config must exit 0: $out"
  [ -z "$out" ] || fail "absent config must print nothing: $out"
  pass "absent config/quota-alloc.json prints nothing and exits 0"
}

test_gemini_fresh_stay_when_already_there() {
  local home out rc=0
  home="$TMP_ROOT/gemini-stay/home"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  write_snap "$TMP_ROOT/gemini-stay/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/gemini-stay/snap.json") || rc=$?
  expect_code 0 "$rc" "gemini-fresh stay: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=stay from=agy:gemini-4-neon-high to=agy:gemini-4-neon-high" \
    "already on AGY gemini stays"
  assert_contains "$out" "why=already-on-scenario stale=false" "stay reason is already-on-scenario"
  assert_absent "$home/state/quota-alloc.active" "recommend must not write an active overlay"
  pass "fresh Gemini 5h high stays on gemini-fresh when already there"
}

test_gemini_fresh_switch_from_claude_captain() {
  local home out rc=0
  home="$TMP_ROOT/gemini-switch/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/gemini-switch/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/gemini-switch/snap.json") || rc=$?
  expect_code 0 "$rc" "gemini-fresh switch: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=switch from=claude:opus to=agy:gemini-4-neon-high" \
    "Claude captain switches to AGY gemini"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=switch from=codex:gpt-5.5 to=codex:gpt-6.2-sol" \
    "workers switch to gpt-6.2-sol"
  pass "fresh Gemini 5h high switches from a Claude-captain setup"
}

test_claude_out_on_fresh_zero() {
  local home out rc=0
  home="$TMP_ROOT/claude-out/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/claude-out/snap.json" \
    "$(provider claude 0 "" all_models exhausted_now)" \
    "$(provider agy 3 "" model:gemini projected_exhaustion)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/claude-out/snap.json") || rc=$?
  expect_code 0 "$rc" "claude-out: $out"
  assert_contains "$out" "scenario=claude-out" "Claude weekly 0 classifies claude-out"
  assert_contains "$out" "seat=captain scenario=claude-out action=stay from=claude:opus to=claude:opus why=no-headroom-target" \
    "Gemini at 3 percent does not send the captain to AGY"
  assert_not_contains "$out" "action=switch" "3 percent Gemini never authorizes a claude-out switch"
  pass "Claude weekly 0 on fresh data leads to claude-out"
}

test_stale_cursor_stays() {
  local home out rc=0
  home="$TMP_ROOT/stale/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/stale/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider cursor 90 stale)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/stale/snap.json") || rc=$?
  expect_code 0 "$rc" "unrelated stale cursor: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=switch" \
    "unrelated stale Cursor does not pin the captain"
  assert_not_contains "$out" "why=stale" "unrelated stale Cursor is not named stale"
  pass "an unrelated stale Cursor row still switches"
}

test_keychain_prompt_stays() {
  local home out rc=0
  home="$TMP_ROOT/keychain/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  jq -n --argjson agy "$(provider agy 95 "" model:gemini)" '{
    generatedAt: "2030-01-01T00:00:00Z",
    schemaVersion: 5,
    providers: [$agy],
    attention: [{
      provider: "codex", scope: "all", kind: "auth_required",
      detail: "keychain_prompt_required · reason keychain_access_required",
      remedy: "quota-axi --allow-keychain-prompt"
    }]
  }' > "$TMP_ROOT/keychain/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/keychain/snap.json") || rc=$?
  expect_code 0 "$rc" "keychain: $out"
  assert_contains "$out" "action=stay" "auth required stays"
  assert_contains "$out" "why=keychain_prompt_required" "keychain detail is named"
  assert_not_contains "$out" "action=switch" "keychain never switches"
  pass "keychain_prompt_required leads to stay"
}

test_untagged_codex_is_not_client() {
  local home out rc=0
  home="$TMP_ROOT/untagged/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  jq -n --argjson agy "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" --argjson codex "$(provider codex 80)" '{
    generatedAt: "2030-01-01T00:00:00Z",
    schemaVersion: 6,
    providers: [
      ($agy + {accountKey: "default"}),
      ($codex + {accountKey: "codex-home"})
    ],
    attention: []
  }' > "$TMP_ROOT/untagged/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/untagged/snap.json") || rc=$?
  expect_code 0 "$rc" "untagged codex: $out"
  assert_contains "$out" "to=codex:gpt-6.2-sol" "untagged Codex may be recommended"
  assert_not_contains "$out" "why=client-seat" "untagged Codex is not inferred client"
  pass "client-untagged Codex is never inferred client"
}

test_client_tagged_seat_not_for_other_work() {
  local home out rc=0 extra
  home="$TMP_ROOT/client/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "client", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "codex-home": {kind: "client", harness: "codex"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/client/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider codex 80)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/client/snap.json") || rc=$?
  expect_code 0 "$rc" "client other work: $out"
  assert_contains "$out" "seat=worker" "worker line is printed"
  assert_contains "$out" "why=client-seat" "other work does not take the client seat"
  assert_not_contains "$out" "seat=worker scenario=gemini-fresh action=switch" \
    "client-tagged worker is not switched onto other work"
  pass "client-tagged seat is not recommended for other work"
}

test_hysteresis_no_flip_flop() {
  local home out_on out_off rc=0
  home="$TMP_ROOT/hyst-on/home"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  write_snap "$TMP_ROOT/hyst/snap.json" \
    "$(provider agy 15 "" model:gemini)" \
    "$(provider claude 40)"
  out_on=$(run_rec "$home" --snapshot "$TMP_ROOT/hyst/snap.json") || rc=$?
  expect_code 0 "$rc" "hysteresis on gemini: $out_on"
  assert_contains "$out_on" "seat=captain scenario=gemini-fresh action=stay" \
    "15 percent keeps gemini-fresh once there"
  home="$TMP_ROOT/hyst-off/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  out_off=$(run_rec "$home" --snapshot "$TMP_ROOT/hyst/snap.json") || rc=$?
  expect_code 0 "$rc" "hysteresis off gemini: $out_off"
  assert_contains "$out_off" "action=stay" "15 percent does not enter gemini-fresh"
  assert_not_contains "$out_off" "action=switch" "hysteresis band never switches"
  pass "hysteresis does not flip between switch-away and switch-back"
}

test_dwell_not_elapsed_stays() {
  local home out rc=0 extra
  home="$TMP_ROOT/dwell/home"
  extra=$(jq -n --argjson now "$NOW" '{setupSinceEpoch: ($now - 60)}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/dwell/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/dwell/snap.json") || rc=$?
  expect_code 0 "$rc" "dwell: $out"
  assert_contains "$out" "action=stay" "dwell not elapsed stays"
  assert_contains "$out" "why=dwell" "dwell reason is named"
  assert_not_contains "$out" "action=switch" "dwell never switches"
  pass "dwell not elapsed leads to stay"
}

test_reset_soon_prefers_stay() {
  local home out rc=0
  home="$TMP_ROOT/reset/home"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  write_snap "$TMP_ROOT/reset/snap.json" \
    "$(provider agy 5 "" model:gemini projected_exhaustion 2030-01-01T00:30:00Z)" \
    "$(provider claude 0 "" all_models exhausted_now)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/reset/snap.json") || rc=$?
  expect_code 0 "$rc" "reset soon: $out"
  assert_contains "$out" "action=stay" "soon reset stays"
  assert_contains "$out" "why=reset-soon" "reset-soon is named"
  assert_not_contains "$out" "action=switch" "soon reset never switches away"
  pass "a window resetting soon is preferred over switching away"
}

test_omitted_setup_since_epoch_prints_lines() {
  local home out rc=0
  home="$TMP_ROOT/omit-dwell/home"
  write_alloc "$home" claude opus
  jq 'del(.setupSinceEpoch)' "$home/config/quota-alloc.json" > "$home/config/quota-alloc.json.tmp"
  mv "$home/config/quota-alloc.json.tmp" "$home/config/quota-alloc.json"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/omit-dwell/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/omit-dwell/snap.json") || rc=$?
  expect_code 0 "$rc" "omitted setupSinceEpoch: $out"
  [ -n "$out" ] || fail "omitted setupSinceEpoch must print lines"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=stay from=claude:opus to=claude:opus why=dwell-unknown" \
    "omitted setupSinceEpoch stays because dwell is unknown"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=codex:gpt-5.5 to=codex:gpt-5.5 why=dwell-unknown" \
    "omitted setupSinceEpoch keeps the worker too"
  assert_not_contains "$out" "action=switch" "omitted setupSinceEpoch never switches"
  pass "omitted setupSinceEpoch stays with why=dwell-unknown and still prints lines"
}

test_client_non_codex_seats_stay() {
  local home out_none rc=0 extra
  home="$TMP_ROOT/client-any/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "client", harness: "claude", model: "opus"},
    worker: {kind: "client", harness: "droid", model: "glm-5.3-flash"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/client-any/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 80)" \
    "$(provider droid 60)"
  out_none=$(run_rec "$home" --snapshot "$TMP_ROOT/client-any/snap.json") || rc=$?
  expect_code 0 "$rc" "client seats: $out_none"
  assert_contains "$out_none" "seat=captain scenario=gemini-fresh action=stay from=claude:opus to=claude:opus why=client-seat" \
    "client Claude captain stays"
  assert_contains "$out_none" "seat=worker scenario=gemini-fresh action=stay from=droid:glm-5.3-flash to=droid:glm-5.3-flash why=client-seat" \
    "client Droid worker stays"
  assert_not_contains "$out_none" "seat=captain scenario=gemini-fresh action=switch" \
    "client Claude captain does not switch"
  assert_not_contains "$out_none" "seat=worker scenario=gemini-fresh action=switch" \
    "client Droid worker does not switch"
  pass "client captain and worker stay with why=client-seat"
}

test_claude_out_switches_captain_only_from_claude() {
  local home out rc=0
  home="$TMP_ROOT/claude-out-headroom/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/claude-out-headroom/snap.json" \
    "$(provider claude 0 "" all_models exhausted_now 2030-01-04T00:00:00Z)" \
    "$(provider agy 20 "" model:gemini through_reset 2030-01-04T00:00:00Z)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/claude-out-headroom/snap.json") || rc=$?
  expect_code 0 "$rc" "claude-out with Gemini above away: $out"
  assert_contains "$out" "seat=captain scenario=claude-out action=switch from=claude:opus to=agy:gemini-4-neon-high" \
    "Claude captain switches to AGY when Gemini remaining is above switch-away"
  assert_contains "$out" "seat=worker scenario=claude-out action=stay from=codex:gpt-5.5 to=codex:gpt-5.5 why=not-on-claude" \
    "claude-out does not switch a worker that is not on Claude"
  assert_not_contains "$out" "seat=worker scenario=claude-out action=switch" \
    "non-Claude worker is not told to switch on claude-out"
  pass "claude-out only recommends a switch for a seat currently on Claude"
}

test_missing_codex_row_worker_stays() {
  local home out rc=0
  home="$TMP_ROOT/missing-codex/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/missing-codex/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/missing-codex/snap.json") || rc=$?
  expect_code 0 "$rc" "missing codex: $out"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=codex:gpt-5.5 to=codex:gpt-5.5 why=missing-provider stale=false" \
    "worker stays when the Codex row is missing"
  assert_not_contains "$out" "seat=worker scenario=gemini-fresh action=switch" \
    "missing Codex never switches the worker"
  pass "no Codex row means worker stays"
}

test_unknown_current_never_switches() {
  local home out rc=0 extra
  home="$TMP_ROOT/unknown-current/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/unknown-current/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/unknown-current/snap.json") || rc=$?
  expect_code 0 "$rc" "unknown current: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=stay from=- to=- why=unknown-current" \
    "missing current harness stays"
  assert_not_contains "$out" "seat=captain scenario=gemini-fresh action=switch" \
    "from=- never switches"
  pass "unknown current setup never switches"
}

test_unparsable_reset_does_not_switch() {
  local home out rc=0
  home="$TMP_ROOT/bad-reset/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/bad-reset/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset not-a-timestamp)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/bad-reset/snap.json") || rc=$?
  expect_code 0 "$rc" "unparsable reset: $out"
  assert_contains "$out" "why=unparsable-reset" "unparsable reset is named"
  assert_not_contains "$out" "action=switch" "unparsable reset never switches"
  pass "unparsable reset does not authorize a switch"
}

test_fractional_and_offset_reset_stay() {
  local home out_frac out_off rc=0
  home="$TMP_ROOT/frac-reset/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/frac-reset/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T00:30:00.5Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out_frac=$(run_rec "$home" --snapshot "$TMP_ROOT/frac-reset/snap.json") || rc=$?
  expect_code 0 "$rc" "fractional reset: $out_frac"
  assert_contains "$out_frac" "why=reset-soon" "fractional resetsAt is parsed"
  assert_not_contains "$out_frac" "action=switch" "soon fractional reset stays"
  rc=0
  write_snap "$TMP_ROOT/offset-reset/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T00:30:00+00:00)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out_off=$(run_rec "$home" --snapshot "$TMP_ROOT/offset-reset/snap.json") || rc=$?
  expect_code 0 "$rc" "offset reset: $out_off"
  assert_contains "$out_off" "why=reset-soon" "offset resetsAt is parsed"
  assert_not_contains "$out_off" "action=switch" "soon offset reset stays"
  pass "fractional seconds and offset timestamps are parsed for reset-soon"
}

test_fm_now_leading_zeros_rejected() {
  local home out rc=0
  home="$TMP_ROOT/now-zeros/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/now-zeros/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW=01893456000 \
    "$TOOL" recommend --snapshot "$TMP_ROOT/now-zeros/snap.json" 2>&1) || rc=$?
  expect_code 2 "$rc" "leading-zero FM_NOW must exit 2: $out"
  printf '%s\n' "$out" | grep -Fq 'FM_NOW must be a canonical non-negative integer' \
    || fail "leading-zero FM_NOW must name the canonical integer rule: $out"
  assert_not_contains "$out" "action=switch" "rejected FM_NOW never switches"
  pass "FM_NOW with leading zeros is rejected"
}

test_live_read_is_refresh_free() {
  local home fakebin out rc=0
  home="$TMP_ROOT/live/home"
  fakebin="$TMP_ROOT/live/fakebin"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  mkdir -p "$fakebin"
  write_snap "$TMP_ROOT/live/snap.json" "$(provider agy 95 "" model:gemini)"
  cat > "$fakebin/quota-axi" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$TMP_ROOT/live/argv'
cat '$TMP_ROOT/live/snap.json'
SH
  chmod +x "$fakebin/quota-axi"
  out=$(env -i PATH="$fakebin:/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    "$TOOL" recommend) || rc=$?
  expect_code 0 "$rc" "live read: $out"
  grep -F 'json --no-credential-refresh' "$TMP_ROOT/live/argv" >/dev/null \
    || fail "live recommend reads quota-axi --json --no-credential-refresh: $(cat "$TMP_ROOT/live/argv" 2>/dev/null)"
  assert_no_grep "allow-keychain-prompt" "$TMP_ROOT/live/argv" \
    "live recommend never passes --allow-keychain-prompt"
  pass "production reads are refresh-free"
}

test_live_read_keeps_json_when_quota_axi_exits_1() {
  local home fakebin out rc=0
  home="$TMP_ROOT/live-exit1/home"
  fakebin="$TMP_ROOT/live-exit1/fakebin"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  mkdir -p "$fakebin"
  write_snap "$TMP_ROOT/live-exit1/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  cat > "$fakebin/quota-axi" <<SH
#!/usr/bin/env bash
cat '$TMP_ROOT/live-exit1/snap.json'
exit 1
SH
  chmod +x "$fakebin/quota-axi"
  out=$(env -i PATH="$fakebin:/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    "$TOOL" recommend) || rc=$?
  expect_code 0 "$rc" "live read exit 1: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=switch from=claude:opus to=agy:gemini-4-neon-high" \
    "quota-axi exit 1 still classifies stdout"
  assert_not_contains "$out" "why=malformed" "quota-axi exit 1 is not an empty snapshot"
  pass "a live quota-axi exit 1 still classifies printed JSON"
}

write_reviewer_successor() {  # <home>
  printf 'seat=google:agy:gemini-4-neon-high\n' > "$1/config/merge-review"
  printf 'codex:gpt-5.5\n' > "$1/config/supervisor-failover-candidates"
}

agy_all_models_and_claude_gpt() {  # all_models remaining, claude_gpt remaining
  jq -cn --argjson all "$1" --argjson gpt "$2" '{
    provider: "agy",
    state: {status: "fresh", stale: false},
    windows: [],
    quotaSemantics: {status: "known", effectiveAvailability: [
      {scope: "all_models", status: "known",
       effectivePercentRemaining: $all,
       selection: {spendPriority: ($all / 100)},
       runway: {status: "through_reset"}},
      {scope: "model:claude_gpt", status: "known",
       effectivePercentRemaining: $gpt,
       selection: {spendPriority: ($gpt / 100)},
       runway: {status: "exhausted_now"}}
    ]}
  }'
}

codex_all_models_and_gpt_sol() {  # all_models remaining, model:gpt-6.2-sol remaining
  jq -cn --argjson all "$1" --argjson sol "$2" '{
    provider: "codex",
    state: {status: "fresh", stale: false},
    windows: [],
    quotaSemantics: {status: "known", effectiveAvailability: [
      {scope: "all_models", status: "known",
       effectivePercentRemaining: $all,
       selection: {spendPriority: ($all / 100)},
       runway: {status: (if $all == 0 then "exhausted_now" else "through_reset" end)}},
      {scope: "model:gpt-6.2-sol", status: "known",
       effectivePercentRemaining: $sol,
       selection: {spendPriority: ($sol / 100)},
       runway: {status: "through_reset"}}
    ]}
  }'
}

seats_of() {  # <output>
  printf '%s\n' "$1" | sed -n 's/^seat=\([^ ]*\).*/\1/p'
}

test_agy_all_models_without_gemini_scope_does_not_switch() {
  local home out rc=0
  home="$TMP_ROOT/agy-all-models/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/agy-all-models/snap.json" \
    "$(agy_all_models_and_claude_gpt 95 0)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/agy-all-models/snap.json") || rc=$?
  expect_code 0 "$rc" "AGY all_models only: $out"
  assert_not_contains "$out" "scenario=gemini-fresh" "all_models is not a Gemini-scoped row"
  assert_not_contains "$out" "action=switch" "missing Gemini-scoped row never switches"
  pass "AGY all_models=95 with model:claude_gpt=0 prints no switch"
}

test_unparsable_reset_unknown_or_non_string() {
  local home out_unk out_num rc=0
  home="$TMP_ROOT/reset-unknown/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/reset-unknown/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset unknown)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out_unk=$(run_rec "$home" --snapshot "$TMP_ROOT/reset-unknown/snap.json") || rc=$?
  expect_code 0 "$rc" "resetsAt unknown: $out_unk"
  assert_contains "$out_unk" "why=unparsable-reset" "string unknown is unparsable"
  assert_not_contains "$out_unk" "action=switch" "string unknown never switches"
  rc=0
  write_snap "$TMP_ROOT/reset-number/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.providers[] |= (if .provider == "agy" then
        .windows[0].resetsAt = 12345 |
        .quotaSemantics.effectiveAvailability[0].resetsAt = 12345
      else . end)' \
    "$TMP_ROOT/reset-number/snap.json" > "$TMP_ROOT/reset-number/snap.json.tmp"
  mv "$TMP_ROOT/reset-number/snap.json.tmp" "$TMP_ROOT/reset-number/snap.json"
  out_num=$(run_rec "$home" --snapshot "$TMP_ROOT/reset-number/snap.json") || rc=$?
  expect_code 0 "$rc" "resetsAt number: $out_num"
  assert_contains "$out_num" "why=unparsable-reset" "non-string resetsAt is unparsable"
  assert_not_contains "$out_num" "action=switch" "non-string resetsAt never switches"
  pass "resetsAt unknown or non-string stays"
}

test_missing_json_state_stays() {
  local home out rc=0
  home="$TMP_ROOT/missing-state/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/missing-state/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.providers[] |= (if .provider == "agy" then del(.state) else . end)' \
    "$TMP_ROOT/missing-state/snap.json" > "$TMP_ROOT/missing-state/snap.json.tmp"
  mv "$TMP_ROOT/missing-state/snap.json.tmp" "$TMP_ROOT/missing-state/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/missing-state/snap.json") || rc=$?
  expect_code 0 "$rc" "missing state: $out"
  assert_contains "$out" "action=stay" "missing JSON state stays"
  assert_not_contains "$out" "action=switch" "missing JSON state never switches"
  pass "missing JSON provider .state stays"
}

test_quota_semantics_partial_stays() {
  local home out rc=0
  home="$TMP_ROOT/partial/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/partial/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.providers[] |= (if .provider == "agy" then .quotaSemantics.status = "partial" else . end)' \
    "$TMP_ROOT/partial/snap.json" > "$TMP_ROOT/partial/snap.json.tmp"
  mv "$TMP_ROOT/partial/snap.json.tmp" "$TMP_ROOT/partial/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/partial/snap.json") || rc=$?
  expect_code 0 "$rc" "partial semantics: $out"
  assert_contains "$out" "action=stay" "partial quotaSemantics stays"
  assert_not_contains "$out" "action=switch" "partial quotaSemantics never switches"
  pass "quotaSemantics.status partial stays"
}

test_live_read_closes_stdin() {
  local home fakebin out rc=0
  home="$TMP_ROOT/live-stdin/home"
  fakebin="$TMP_ROOT/live-stdin/fakebin"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  mkdir -p "$fakebin"
  write_snap "$TMP_ROOT/live-stdin/snap.json" "$(provider agy 95 "" model:gemini)"
  cat > "$fakebin/quota-axi" <<SH
#!/usr/bin/env bash
cat > '$TMP_ROOT/live-stdin/stdin'
cat '$TMP_ROOT/live-stdin/snap.json'
SH
  chmod +x "$fakebin/quota-axi"
  out=$(printf 'payload\n' | env -i PATH="$fakebin:/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    "$TOOL" recommend) || rc=$?
  expect_code 0 "$rc" "live stdin: $out"
  [ -f "$TMP_ROOT/live-stdin/stdin" ] || fail "live quota-axi did not capture stdin"
  [ ! -s "$TMP_ROOT/live-stdin/stdin" ] || fail "live quota-axi stdin must be empty, got: $(cat "$TMP_ROOT/live-stdin/stdin")"
  pass "live quota-axi read closes stdin"
}

test_unknown_scenario_is_named() {
  local home out rc=0
  home="$TMP_ROOT/unknown-scenario/home"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  write_snap "$TMP_ROOT/unknown-scenario/snap.json" \
    "$(agy_all_models_and_claude_gpt 95 0)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/unknown-scenario/snap.json") || rc=$?
  expect_code 0 "$rc" "unknown scenario: $out"
  assert_contains "$out" "seat=captain scenario=unknown action=stay from=agy:gemini-4-neon-high to=agy:gemini-4-neon-high why=unknown-scenario" \
    "unknown scenario is named even when already on the current setup"
  assert_not_contains "$out" "why=already-on-scenario" "unknown is not already-on-scenario"
  assert_not_contains "$out" "action=switch" "unknown scenario never switches"
  pass "unknown scenario prints why=unknown-scenario"
}

test_malformed_snapshot_prints_the_normal_seat_set() {
  local home out_ok out_bad rc=0 seats_ok seats_bad
  home="$TMP_ROOT/malformed-seats/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_reviewer_successor "$home"
  write_snap "$TMP_ROOT/malformed-seats/ok.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out_ok=$(run_rec "$home" --snapshot "$TMP_ROOT/malformed-seats/ok.json") || rc=$?
  expect_code 0 "$rc" "well-formed with extras: $out_ok"
  assert_contains "$out_ok" "seat=helper" "normal path prints helper"
  assert_contains "$out_ok" "seat=reviewer" "normal path prints reviewer"
  assert_contains "$out_ok" "seat=captain-successor" "normal path prints successor"
  rc=0
  printf '{"nope":true}\n' > "$TMP_ROOT/malformed-seats/bad.json"
  out_bad=$(run_rec "$home" --snapshot "$TMP_ROOT/malformed-seats/bad.json") || rc=$?
  expect_code 0 "$rc" "malformed snapshot: $out_bad"
  assert_contains "$out_bad" "seat=helper scenario=unknown action=stay" "malformed path prints helper"
  assert_contains "$out_bad" "seat=reviewer" "malformed path prints reviewer"
  assert_contains "$out_bad" "seat=captain-successor" "malformed path prints successor"
  assert_contains "$out_bad" "why=malformed" "malformed snapshot is named"
  seats_ok=$(seats_of "$out_ok")
  seats_bad=$(seats_of "$out_bad")
  [ "$seats_ok" = "$seats_bad" ] || fail "malformed seat set '$seats_bad' != normal '$seats_ok'"
  pass "malformed snapshot prints the same seat set as the normal path"
}

test_client_seat_without_harness_blocks() {
  local home out rc=0 extra
  home="$TMP_ROOT/client-no-harness/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "codex-home": {kind: "client"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/client-no-harness/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 80)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/client-no-harness/snap.json") || rc=$?
  expect_code 0 "$rc" "client seat without harness: $out"
  assert_contains "$out" "warn seat=codex-home why=client-seat-no-harness" \
    "unresolved client harness is flagged"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=codex:gpt-5.5 to=codex:gpt-5.5 why=client-seat" \
    "unresolved client seat blocks a switch onto a harness it might own"
  assert_not_contains "$out" "action=switch" "unresolved client harness never switches"
  pass "client seat without a resolvable harness blocks every target"
}

test_exhausted_all_models_with_model_headroom_stays() {
  local home out rc=0
  home="$TMP_ROOT/exhausted-target/home"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  write_snap "$TMP_ROOT/exhausted-target/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(codex_all_models_and_gpt_sol 0 40)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/exhausted-target/snap.json") || rc=$?
  expect_code 0 "$rc" "exhausted Codex all_models: $out"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=codex:gpt-5.5 to=codex:gpt-5.5 why=exhausted-target stale=false" \
    "exhausted all_models vetoes a Codex model row with headroom"
  assert_not_contains "$out" "action=switch" \
    "exhausted all_models never switches onto that provider"
  pass "exhausted Codex all_models with model:gpt-6.2-sol=40 stays"
}

test_non_object_provider_state_stays() {
  local home out rc=0
  home="$TMP_ROOT/state-number/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/state-number/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.providers[] |= (if .provider == "agy" then .state = 1 else . end)' \
    "$TMP_ROOT/state-number/snap.json" > "$TMP_ROOT/state-number/snap.json.tmp"
  mv "$TMP_ROOT/state-number/snap.json.tmp" "$TMP_ROOT/state-number/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/state-number/snap.json") || rc=$?
  expect_code 0 "$rc" "non-object state: $out"
  printf '%s\n' "$out" | grep -E '^seat=' >/dev/null \
    || fail "non-object state printed no seats: $out"
  bad=$(printf '%s\n' "$out" | grep '^seat=' | grep -v 'action=stay' || true)
  [ -z "$bad" ] || fail "a seat did not stay on non-object state: $bad"
  assert_not_contains "$out" "action=switch" "non-object provider state never switches"
  pass "non-object provider .state stays on every seat"
}

test_snapshot_age_old_stays_fresh_switches() {
  local home out_old out_missing out_fresh rc=0
  home="$TMP_ROOT/snap-age/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/snap-age/fresh.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.generatedAt = "2020-01-01T00:00:00Z"' \
    "$TMP_ROOT/snap-age/fresh.json" > "$TMP_ROOT/snap-age/old.json"
  jq 'del(.generatedAt)' \
    "$TMP_ROOT/snap-age/fresh.json" > "$TMP_ROOT/snap-age/missing.json"
  out_old=$(run_rec "$home" --snapshot "$TMP_ROOT/snap-age/old.json") || rc=$?
  expect_code 0 "$rc" "old snapshot: $out_old"
  assert_contains "$out_old" "why=stale-snapshot" "old generatedAt is named"
  assert_not_contains "$out_old" "action=switch" "old snapshot never switches"
  rc=0
  out_missing=$(run_rec "$home" --snapshot "$TMP_ROOT/snap-age/missing.json") || rc=$?
  expect_code 0 "$rc" "missing generatedAt: $out_missing"
  assert_contains "$out_missing" "why=stale-snapshot" "missing generatedAt is named"
  assert_not_contains "$out_missing" "action=switch" "missing generatedAt never switches"
  rc=0
  out_fresh=$(run_rec "$home" --snapshot "$TMP_ROOT/snap-age/fresh.json") || rc=$?
  expect_code 0 "$rc" "fresh snapshot: $out_fresh"
  assert_contains "$out_fresh" "seat=captain scenario=gemini-fresh action=switch from=claude:opus to=agy:gemini-4-neon-high" \
    "fresh generatedAt still switches"
  pass "old or missing generatedAt stays; fresh still switches"
}

test_empty_use_stays_no_target() {
  local home out rc=0
  home="$TMP_ROOT/empty-use/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  jq '.rules[] |= (if (.why | startswith("quota-alloc:gemini-fresh")) then .use = [] else . end)' \
    "$home/config/crew-dispatch.json" > "$home/config/crew-dispatch.json.tmp"
  mv "$home/config/crew-dispatch.json.tmp" "$home/config/crew-dispatch.json"
  write_snap "$TMP_ROOT/empty-use/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/empty-use/snap.json") || rc=$?
  expect_code 0 "$rc" "empty use: $out"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=codex:gpt-5.5 to=codex:gpt-5.5 why=no-target" \
    "empty use array stays with why=no-target"
  assert_not_contains "$out" "action=switch to=-" "empty use never switches onto -"
  pass "empty crew-dispatch use stays why=no-target"
}

test_malformed_use_prints_no_seat_lines() {
  local home out rc=0 err
  home="$TMP_ROOT/bad-use/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  jq '.rules[] |= (if (.why | startswith("quota-alloc:gemini-fresh")) then .use = "codex" else . end)' \
    "$home/config/crew-dispatch.json" > "$home/config/crew-dispatch.json.tmp"
  mv "$home/config/crew-dispatch.json.tmp" "$home/config/crew-dispatch.json"
  write_snap "$TMP_ROOT/bad-use/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  err="$TMP_ROOT/bad-use/err"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    "$TOOL" recommend --snapshot "$TMP_ROOT/bad-use/snap.json" \
    2>"$err") || rc=$?
  expect_code 2 "$rc" "malformed use: stdout=$out stderr=$(cat "$err")"
  [ -z "$out" ] || fail "malformed use printed stdout: $out"
  assert_not_contains "$out" "seat=" "malformed use must not print a seat line"
  grep -Fq 'fm-quota-alloc: invalid config/crew-dispatch.json' "$err" \
    || fail "malformed use must name invalid crew-dispatch on stderr: $(cat "$err")"
  assert_no_grep "seat=" "$err" "malformed use stderr must not carry seat lines"
  rc=0
  write_dispatch "$home"
  jq '.rules[] |= (if (.why | startswith("quota-alloc:gemini-fresh")) then .use = ["codex"] else . end)' \
    "$home/config/crew-dispatch.json" > "$home/config/crew-dispatch.json.tmp"
  mv "$home/config/crew-dispatch.json.tmp" "$home/config/crew-dispatch.json"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    "$TOOL" recommend --snapshot "$TMP_ROOT/bad-use/snap.json" \
    2>"$err") || rc=$?
  expect_code 2 "$rc" "non-object use[0]: stdout=$out stderr=$(cat "$err")"
  [ -z "$out" ] || fail "non-object use[0] printed stdout: $out"
  grep -Fq 'fm-quota-alloc: invalid config/crew-dispatch.json' "$err" \
    || fail "non-object use[0] must name invalid crew-dispatch on stderr: $(cat "$err")"
  pass "malformed use prints no partial seat lines"
}

test_toon_snapshot_matches_json_gemini_fresh_switch() {
  local home out rc=0
  home="$TMP_ROOT/toon-switch/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  cat > "$TMP_ROOT/toon-switch/snap.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[0]:
TOON
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-switch/snap.toon") || rc=$?
  expect_code 0 "$rc" "TOON gemini-fresh: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=switch from=claude:opus to=agy:gemini-4-neon-high" \
    "TOON snapshot switches the Claude captain like JSON"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=switch from=codex:gpt-5.5 to=codex:gpt-6.2-sol" \
    "TOON snapshot switches workers like JSON"
  pass "default quota-axi TOON snapshot matches the JSON gemini-fresh switch"
}

test_toon_snapshot_keeps_resets_at() {
  local home out rc=0
  home="$TMP_ROOT/toon-reset/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  cat > "$TMP_ROOT/toon-reset/snap.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T00:30:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[0]:
TOON
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-reset/snap.toon") || rc=$?
  expect_code 0 "$rc" "TOON reset-soon: $out"
  assert_contains "$out" "why=reset-soon" "TOON keeps resetsAt so reset-soon still fires"
  assert_not_contains "$out" "action=switch" "soon TOON resetsAt never switches"
  pass "TOON snapshot keeps resetsAt for reset-soon"
}

test_toon_attention_stale_or_keychain_stays() {
  local home out_stale out_kc rc=0
  home="$TMP_ROOT/toon-att/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  cat > "$TMP_ROOT/toon-att/stale.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[4]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
  cursor,all_models,90,0.9,through_reset,high,auto_usage,2030-01-02T00:00:00Z
exhaustion[0]:
attention[1]{provider,scope,kind,detail,remedy}:
  cursor,all,stale,cached,refresh
TOON
  out_stale=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-att/stale.toon") || rc=$?
  expect_code 0 "$rc" "TOON unrelated stale attention: $out_stale"
  assert_contains "$out_stale" "seat=captain scenario=gemini-fresh action=switch" \
    "unrelated TOON stale attention does not pin the captain"
  rc=0
  cat > "$TMP_ROOT/toon-att/keychain.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[1]{provider,scope,kind,detail,remedy}:
  codex,all,auth_required,keychain_prompt_required · reason keychain_access_required,quota-axi --allow-keychain-prompt
TOON
  out_kc=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-att/keychain.toon") || rc=$?
  expect_code 0 "$rc" "TOON keychain attention: $out_kc"
  assert_contains "$out_kc" "why=keychain_prompt_required" "TOON keychain attention is named"
  assert_not_contains "$out_kc" "action=switch" "TOON keychain attention never switches"
  pass "TOON stale or keychain attention stays with no switch"
}

test_toon_old_generated_at_stays() {
  local home out rc=0
  home="$TMP_ROOT/toon-old/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  cat > "$TMP_ROOT/toon-old/snap.toon" <<'TOON'
bin: quota-axi
generatedAt: "2020-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[0]:
TOON
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-old/snap.toon") || rc=$?
  expect_code 0 "$rc" "TOON old generatedAt: $out"
  assert_contains "$out" "why=stale-snapshot" "old TOON preamble is named"
  assert_not_contains "$out" "action=switch" "old TOON preamble never switches"
  pass "TOON snapshot with old preamble generatedAt stays"
}

test_future_generated_at_stays() {
  local home out rc=0
  home="$TMP_ROOT/snap-future/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/snap-future/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.generatedAt = "2030-01-01T00:02:00Z"' \
    "$TMP_ROOT/snap-future/snap.json" > "$TMP_ROOT/snap-future/snap.json.tmp"
  mv "$TMP_ROOT/snap-future/snap.json.tmp" "$TMP_ROOT/snap-future/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/snap-future/snap.json") || rc=$?
  expect_code 0 "$rc" "future generatedAt: $out"
  assert_contains "$out" "why=stale-snapshot" "future generatedAt is named"
  assert_not_contains "$out" "action=switch" "future generatedAt never switches"
  pass "generatedAt more than 60 seconds ahead stays"
}

test_client_codex_blocks_opencode_target() {
  local home out_open out_codex rc=0 extra
  home="$TMP_ROOT/client-open/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "codex-home": {kind: "client", harness: "codex"}
  }}')
  write_alloc "$home" claude opus "$extra"
  jq -n '{rules: [
    {when: "gemini-fresh",
     use: [{harness: "opencode", model: "gpt-6.2-sol"}],
     why: "quota-alloc:gemini-fresh. Workers use OpenCode."}
  ]}' > "$home/config/crew-dispatch.json"
  write_snap "$TMP_ROOT/client-open/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 80)"
  out_open=$(run_rec "$home" --snapshot "$TMP_ROOT/client-open/snap.json") || rc=$?
  expect_code 0 "$rc" "client Codex vs OpenCode target: $out_open"
  assert_contains "$out_open" "seat=worker scenario=gemini-fresh action=stay from=droid:glm-5.3-flash to=droid:glm-5.3-flash why=client-seat" \
    "client Codex seat blocks an OpenCode target"
  assert_not_contains "$out_open" "seat=worker scenario=gemini-fresh action=switch" \
    "OpenCode target never switches onto a client Codex seat"
  rc=0
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "open-home": {kind: "client", harness: "opencode"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  out_codex=$(run_rec "$home" --snapshot "$TMP_ROOT/client-open/snap.json") || rc=$?
  expect_code 0 "$rc" "client OpenCode vs Codex target: $out_codex"
  assert_contains "$out_codex" "seat=worker scenario=gemini-fresh action=stay from=droid:glm-5.3-flash to=droid:glm-5.3-flash why=client-seat" \
    "client OpenCode seat blocks a Codex target"
  assert_not_contains "$out_codex" "seat=worker scenario=gemini-fresh action=switch" \
    "Codex target never switches onto a client OpenCode seat"
  pass "client Codex and OpenCode seats block each other"
}

test_personal_never_moves_onto_client_harness() {
  local home out rc=0 extra
  home="$TMP_ROOT/personal-client/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "codex-home": {kind: "client", harness: "codex"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/personal-client/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 80)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/personal-client/snap.json") || rc=$?
  expect_code 0 "$rc" "personal worker vs client harness: $out"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=droid:glm-5.3-flash to=droid:glm-5.3-flash why=client-seat" \
    "personal worker does not switch onto a client harness"
  assert_not_contains "$out" "seat=worker scenario=gemini-fresh action=switch" \
    "personal worker never takes a client Codex harness"
  pass "personal worker never moves onto a client harness"
}

test_malformed_state_and_attention_kind_stays() {
  local home out_empty out_str out_kind rc=0
  home="$TMP_ROOT/state-strict/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/state-strict/base.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.providers[] |= (if .provider == "agy" then .state = {} else . end)' \
    "$TMP_ROOT/state-strict/base.json" > "$TMP_ROOT/state-strict/empty.json"
  out_empty=$(run_rec "$home" --snapshot "$TMP_ROOT/state-strict/empty.json") || rc=$?
  expect_code 0 "$rc" "empty state object: $out_empty"
  assert_not_contains "$out_empty" "action=switch" "empty state object never switches"
  rc=0
  jq '.providers[] |= (if .provider == "agy" then .state.stale = "true" else . end)' \
    "$TMP_ROOT/state-strict/base.json" > "$TMP_ROOT/state-strict/stale-str.json"
  out_str=$(run_rec "$home" --snapshot "$TMP_ROOT/state-strict/stale-str.json") || rc=$?
  expect_code 0 "$rc" "string stale: $out_str"
  assert_not_contains "$out_str" "action=switch" "string stale never switches"
  rc=0
  jq '.attention = [{provider: "agy", scope: "all", kind: "STALE", detail: "cached", remedy: "refresh"}]' \
    "$TMP_ROOT/state-strict/base.json" > "$TMP_ROOT/state-strict/kind.json"
  out_kind=$(run_rec "$home" --snapshot "$TMP_ROOT/state-strict/kind.json") || rc=$?
  expect_code 0 "$rc" "uppercase STALE kind: $out_kind"
  assert_contains "$out_kind" "why=stale" "uppercase STALE kind is named"
  assert_not_contains "$out_kind" "action=switch" "uppercase STALE kind never switches"
  pass "empty state, string stale, and STALE kind stay"
}

test_truncated_toon_attention_stays() {
  local home out_miss out_short rc=0
  home="$TMP_ROOT/toon-trunc/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  cat > "$TMP_ROOT/toon-trunc/missing.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
TOON
  out_miss=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-trunc/missing.toon") || rc=$?
  expect_code 0 "$rc" "TOON missing attention: $out_miss"
  assert_contains "$out_miss" "action=stay" "missing TOON attention stays"
  assert_not_contains "$out_miss" "action=switch" "missing TOON attention never switches"
  rc=0
  cat > "$TMP_ROOT/toon-trunc/short.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[2]{provider,scope,kind,detail,remedy}:
  cursor,all,stale,cached,refresh
TOON
  out_short=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-trunc/short.toon") || rc=$?
  expect_code 0 "$rc" "TOON short attention: $out_short"
  assert_contains "$out_short" "action=stay" "short TOON attention stays"
  assert_not_contains "$out_short" "action=switch" "short TOON attention never switches"
  pass "missing or truncated TOON attention stays"
}

test_zero_read_secs_falls_back() {
  local home fakebin out rc=0
  home="$TMP_ROOT/read-secs/home"
  fakebin="$TMP_ROOT/read-secs/fakebin"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  mkdir -p "$fakebin"
  write_snap "$TMP_ROOT/read-secs/snap.json" "$(provider agy 95 "" model:gemini)"
  cat > "$fakebin/quota-axi" <<SH
#!/usr/bin/env bash
cat '$TMP_ROOT/read-secs/snap.json'
SH
  chmod +x "$fakebin/quota-axi"
  out=$(env -i PATH="$fakebin:/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" FM_QUOTA_ALLOC_READ_SECS=0 \
    "$TOOL" recommend) || rc=$?
  expect_code 0 "$rc" "READ_SECS=0: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=stay" \
    "READ_SECS below 1 still completes a live read"
  assert_not_contains "$out" "why=malformed" "READ_SECS below 1 is not an empty snapshot"
  pass "FM_QUOTA_ALLOC_READ_SECS below 1 falls back to 60"
}

test_newline_in_seat_model_fails_config() {
  local home out rc=0
  home="$TMP_ROOT/nl-model/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  jq --arg m $'opus\nswitch' '.seats.captain.model = $m' \
    "$home/config/quota-alloc.json" > "$home/config/quota-alloc.json.tmp"
  mv "$home/config/quota-alloc.json.tmp" "$home/config/quota-alloc.json"
  write_snap "$TMP_ROOT/nl-model/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/nl-model/snap.json") || rc=$?
  expect_code 2 "$rc" "newline in model must exit 2: $out"
  assert_not_contains "$out" "action=switch" "newline in a seat model never switches"
  pass "newline in a seat model fails closed"
}

test_quota_alloc_id_is_exact() {
  local home out rc=0
  home="$TMP_ROOT/rule-exact/home"
  write_alloc "$home" claude opus
  jq -n '{rules: [
    {when: "gemini-fresh",
     use: [{harness: "codex", model: "gpt-6.2-sol"}],
     why: "quota-alloc:gemini-fresh. Captains stay on AGY."}
  ]}' > "$home/config/crew-dispatch.json"
  write_snap "$TMP_ROOT/rule-exact/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/rule-exact/snap.json") || rc=$?
  expect_code 0 "$rc" "exact quota-alloc id: $out"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=switch from=codex:gpt-5.5 to=codex:gpt-6.2-sol" \
    "quota-alloc:gemini-fresh with a non-identifier suffix still selects the worker list"
  pass "quota-alloc:gemini-fresh with a prose suffix still matches gemini-fresh"
}

test_already_on_target_not_client_seat() {
  local home out rc=0 extra
  home="$TMP_ROOT/already-client/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "agy", model: "gemini-4-neon-high"},
    worker: {kind: "personal", harness: "codex", model: "gpt-6.2-sol"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "codex-home": {kind: "client", harness: "codex"}
  }}')
  write_alloc "$home" agy gemini-4-neon-high "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/already-client/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 80)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/already-client/snap.json") || rc=$?
  expect_code 0 "$rc" "already on target with client seat: $out"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=codex:gpt-6.2-sol to=codex:gpt-6.2-sol why=already-on-scenario" \
    "already-on-target worker is not named client-seat"
  assert_not_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=codex:gpt-6.2-sol to=codex:gpt-6.2-sol why=client-seat" \
    "no switch wanted is already-on-scenario"
  pass "already-on-target prints already-on-scenario, not client-seat"
}

test_exhausted_now_still_switches_on_claude_out() {
  local home out rc=0
  home="$TMP_ROOT/exhausted-now-reset/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/exhausted-now-reset/snap.json" \
    "$(provider claude 0 "" all_models exhausted_now 2030-01-01T01:00:00Z)" \
    "$(provider agy 20 "" model:gemini through_reset 2030-01-04T00:00:00Z)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/exhausted-now-reset/snap.json") || rc=$?
  expect_code 0 "$rc" "exhausted_now with soon reset: $out"
  assert_contains "$out" "seat=captain scenario=claude-out action=switch from=claude:opus to=agy:gemini-4-neon-high" \
    "exhausted_now skips reset-stay so the captain still switches"
  pass "claude-out exhausted_now with a soon resetsAt still switches"
}

test_non_array_attention_stays_unknown() {
  local home out rc=0
  home="$TMP_ROOT/att-obj/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/att-obj/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.attention = {"kind":"stale"}' \
    "$TMP_ROOT/att-obj/snap.json" > "$TMP_ROOT/att-obj/snap.json.tmp"
  mv "$TMP_ROOT/att-obj/snap.json.tmp" "$TMP_ROOT/att-obj/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/att-obj/snap.json") || rc=$?
  expect_code 0 "$rc" "object attention: $out"
  assert_contains "$out" "why=unknown" "non-array attention is named unknown"
  assert_not_contains "$out" "action=switch" "non-array attention never switches"
  pass "snapshot-level object attention stays why=unknown"
}

test_cursor_pool_floor_pair() {
  local home out_low out_ok rc=0 extra
  home="$TMP_ROOT/pool-floor/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"}
  }}')
  write_alloc "$home" claude opus "$extra"
  jq -n '{rules: [
    {when: "gemini-fresh",
     use: [{harness: "cursor", model: "gpt-4o"}],
     why: "quota-alloc:gemini-fresh. Workers use Cursor."}
  ]}' > "$home/config/crew-dispatch.json"
  write_snap "$TMP_ROOT/pool-floor/low.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(jq -cn '{
      provider: "cursor",
      state: {status: "fresh", stale: false},
      windows: [],
      quotaSemantics: {status: "known", effectiveAvailability: [
        {scope: "pool:api", status: "known",
         effectivePercentRemaining: 4,
         selection: {spendPriority: 0.04},
         runway: {status: "through_reset"}}
      ]}
    }')"
  out_low=$(run_rec "$home" --snapshot "$TMP_ROOT/pool-floor/low.json") || rc=$?
  expect_code 0 "$rc" "cursor pool 4 percent: $out_low"
  assert_contains "$out_low" "seat=worker scenario=gemini-fresh action=stay from=droid:glm-5.3-flash to=droid:glm-5.3-flash why=exhausted-target stale=false" \
    "cursor pool at 4 percent stays exhausted-target"
  assert_not_contains "$out_low" "seat=worker scenario=gemini-fresh action=switch" \
    "cursor pool at 4 percent never switches"
  rc=0
  write_snap "$TMP_ROOT/pool-floor/ok.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(jq -cn '{
      provider: "cursor",
      state: {status: "fresh", stale: false},
      windows: [],
      quotaSemantics: {status: "known", effectiveAvailability: [
        {scope: "pool:api", status: "known",
         effectivePercentRemaining: 40,
         selection: {spendPriority: 0.4},
         runway: {status: "through_reset"}}
      ]}
    }')"
  out_ok=$(run_rec "$home" --snapshot "$TMP_ROOT/pool-floor/ok.json") || rc=$?
  expect_code 0 "$rc" "cursor pool 40 percent: $out_ok"
  assert_contains "$out_ok" "seat=worker scenario=gemini-fresh action=switch from=droid:glm-5.3-flash to=cursor:gpt-4o" \
    "cursor pool at 40 percent switches"
  pass "cursor pool floor at 4 percent stays and at 40 percent switches"
}

test_printed_token_allowlist() {
  local home out rc=0
  home="$TMP_ROOT/token-esc/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/token-esc/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  printf 'seat=google:agy:gemini-4-neon-high\033\r\n' > "$home/config/merge-review"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/token-esc/snap.json") || rc=$?
  expect_code 2 "$rc" "ESC/CR merge-review must exit 2: $out"
  assert_not_contains "$out" "seat=" "ESC/CR merge-review prints no seat line"
  rc=0
  home="$TMP_ROOT/token-space/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  jq '.seats.captain.model = "opus extra"' \
    "$home/config/quota-alloc.json" > "$home/config/quota-alloc.json.tmp"
  mv "$home/config/quota-alloc.json.tmp" "$home/config/quota-alloc.json"
  write_snap "$TMP_ROOT/token-space/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/token-space/snap.json") || rc=$?
  expect_code 2 "$rc" "space in model must exit 2: $out"
  assert_not_contains "$out" "seat=" "space in a model prints no seat line"
  pass "printed-token allowlist rejects ESC/CR and spaces"
}

test_non_digit_read_secs_falls_back() {
  local home fakebin out rc=0
  home="$TMP_ROOT/read-secs-abc/home"
  fakebin="$TMP_ROOT/read-secs-abc/fakebin"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  mkdir -p "$fakebin"
  write_snap "$TMP_ROOT/read-secs-abc/snap.json" "$(provider agy 95 "" model:gemini)"
  cat > "$fakebin/quota-axi" <<SH
#!/usr/bin/env bash
cat '$TMP_ROOT/read-secs-abc/snap.json'
SH
  chmod +x "$fakebin/quota-axi"
  out=$(env -i PATH="$fakebin:/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" FM_QUOTA_ALLOC_READ_SECS=12abc \
    "$TOOL" recommend) || rc=$?
  expect_code 0 "$rc" "READ_SECS=12abc: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=stay" \
    "non-digit READ_SECS still completes a live read"
  assert_not_contains "$out" "why=malformed" "non-digit READ_SECS is not an empty snapshot"
  pass "FM_QUOTA_ALLOC_READ_SECS=12abc falls back and still completes the live read"
}

test_pi_codex_native_blocked_by_client_codex() {
  local home out rc=0 extra
  home="$TMP_ROOT/pi-codex/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "codex-home": {kind: "client", harness: "codex"}
  }}')
  write_alloc "$home" claude opus "$extra"
  jq -n '{rules: [
    {when: "gemini-fresh",
     use: [{harness: "pi", model: "codex-native/gpt-6.2-sol"}],
     why: "quota-alloc:gemini-fresh. Workers use pi Codex-native."}
  ]}' > "$home/config/crew-dispatch.json"
  write_snap "$TMP_ROOT/pi-codex/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 80)" \
    "$(provider pi 80)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/pi-codex/snap.json") || rc=$?
  expect_code 0 "$rc" "pi codex-native vs client Codex: $out"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=droid:glm-5.3-flash to=droid:glm-5.3-flash why=client-seat" \
    "client Codex and pi:codex-native share the Codex account lane"
  assert_not_contains "$out" "seat=worker scenario=gemini-fresh action=switch" \
    "a pi:codex-native worker target never switches onto a client Codex lane"
  pass "client Codex blocks a pi:codex-native worker target"
}

test_dispatch_dash_and_client_harness_case() {
  local home out rc=0 extra
  home="$TMP_ROOT/dash-harness/home"
  write_alloc "$home" claude opus
  jq -n '{rules: [
    {when: "gemini-fresh",
     use: [{harness: "-", model: "gpt-6.2-sol"}],
     why: "quota-alloc:gemini-fresh. Dash harness."}
  ]}' > "$home/config/crew-dispatch.json"
  write_snap "$TMP_ROOT/dash-harness/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/dash-harness/snap.json") || rc=$?
  expect_code 2 "$rc" "dispatch harness dash must exit 2: $out"
  assert_not_contains "$out" "seat=" "dispatch harness dash prints no seat line"
  rc=0
  home="$TMP_ROOT/client-case/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "client", harness: "Claude", model: "opus"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/client-case/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/client-case/snap.json") || rc=$?
  expect_code 2 "$rc" "uppercase client harness must exit 2: $out"
  assert_not_contains "$out" "seat=" "uppercase client harness prints no seat line"
  rc=0
  home="$TMP_ROOT/client-ws/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "client", harness: " claude", model: "opus"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/client-ws/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/client-ws/snap.json") || rc=$?
  expect_code 2 "$rc" "whitespace client harness must exit 2: $out"
  assert_not_contains "$out" "seat=" "whitespace client harness prints no seat line"
  pass "dispatch harness dash and client harness case/whitespace fail closed"
}

test_toon_bad_percent_or_second_attention_stays() {
  local home out_pct out_att rc=0
  home="$TMP_ROOT/toon-pct/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  cat > "$TMP_ROOT/toon-pct/over.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,101,1.01,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[0]:
TOON
  out_pct=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-pct/over.toon") || rc=$?
  expect_code 0 "$rc" "TOON percent 101: $out_pct"
  assert_contains "$out_pct" "why=malformed" "TOON percent 101 is malformed"
  assert_contains "$out_pct" "action=stay" "TOON percent 101 stays"
  assert_not_contains "$out_pct" "action=switch" "TOON percent 101 never switches"
  rc=0
  cat > "$TMP_ROOT/toon-pct/nan.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,nope,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[0]:
TOON
  out_pct=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-pct/nan.toon") || rc=$?
  expect_code 0 "$rc" "TOON non-numeric percent: $out_pct"
  assert_contains "$out_pct" "why=malformed" "TOON non-numeric percent is malformed"
  assert_contains "$out_pct" "action=stay" "TOON non-numeric percent stays"
  assert_not_contains "$out_pct" "action=switch" "TOON non-numeric percent never switches"
  rc=0
  cat > "$TMP_ROOT/toon-pct/two-att.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[0]:
attention[1]{provider,scope,kind,detail,remedy}:
  cursor,all,stale,cached,refresh
TOON
  out_att=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-pct/two-att.toon") || rc=$?
  expect_code 0 "$rc" "TOON second attention: $out_att"
  assert_contains "$out_att" "why=malformed" "second TOON attention is malformed"
  assert_contains "$out_att" "action=stay" "second TOON attention stays"
  assert_not_contains "$out_att" "action=switch" "second TOON attention never switches"
  pass "TOON percent out of range, non-numeric, or a second attention section stays"
}

test_client_pi_harness_blocks_pi_codex_native() {
  local home out rc=0 extra
  home="$TMP_ROOT/client-pi/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "pi-home": {kind: "client", harness: "pi"}
  }}')
  write_alloc "$home" claude opus "$extra"
  jq -n '{rules: [
    {when: "gemini-fresh",
     use: [{harness: "pi", model: "codex-native/gpt-6.2-sol"}],
     why: "quota-alloc:gemini-fresh. Workers use pi Codex-native."}
  ]}' > "$home/config/crew-dispatch.json"
  write_snap "$TMP_ROOT/client-pi/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 80)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/client-pi/snap.json") || rc=$?
  expect_code 0 "$rc" "client pi vs pi:codex-native: $out"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=droid:glm-5.3-flash to=droid:glm-5.3-flash why=client-seat" \
    "client pi harness blocks a pi:codex-native target"
  assert_not_contains "$out" "seat=worker scenario=gemini-fresh action=switch" \
    "pi:codex-native never switches onto a client pi harness"
  pass "client harness pi with target pi:codex-native stays"
}

test_client_pi_codex_native_blocks_codex() {
  local home out rc=0 extra
  home="$TMP_ROOT/client-pi-model/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "pi-home": {kind: "client", harness: "pi", model: "codex-native/gpt-6.2-sol"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/client-pi-model/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 80)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/client-pi-model/snap.json") || rc=$?
  expect_code 0 "$rc" "client pi:codex-native vs Codex: $out"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=droid:glm-5.3-flash to=droid:glm-5.3-flash why=client-seat" \
    "client pi plus a codex-native model blocks a Codex target"
  assert_not_contains "$out" "seat=worker scenario=gemini-fresh action=switch" \
    "a Codex worker target never switches onto a client pi Codex-native lane"
  pass "client pi plus model codex-native blocks a Codex target"
}

test_trailing_newline_tokens_fail() {
  local home out rc=0
  home="$TMP_ROOT/nl-trail-model/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  jq --arg m $'gpt-5.5\n' '.seats.worker.model = $m' \
    "$home/config/quota-alloc.json" > "$home/config/quota-alloc.json.tmp"
  mv "$home/config/quota-alloc.json.tmp" "$home/config/quota-alloc.json"
  write_snap "$TMP_ROOT/nl-trail-model/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/nl-trail-model/snap.json") || rc=$?
  expect_code 2 "$rc" "trailing newline in model must exit 2: $out"
  assert_not_contains "$out" "seat=" "trailing newline in a seat model prints no seat line"
  rc=0
  home="$TMP_ROOT/nl-trail-dispatch/home"
  write_alloc "$home" claude opus
  jq -n --arg m $'gpt-6.2-sol\n' '{rules: [
    {when: "gemini-fresh",
     use: [{harness: "codex", model: $m}],
     why: "quota-alloc:gemini-fresh. Trailing newline model."}
  ]}' > "$home/config/crew-dispatch.json"
  write_snap "$TMP_ROOT/nl-trail-dispatch/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/nl-trail-dispatch/snap.json") || rc=$?
  expect_code 2 "$rc" "trailing newline in dispatch model must exit 2: $out"
  assert_not_contains "$out" "seat=" "trailing newline in a crew-dispatch model prints no seat line"
  rc=0
  home="$TMP_ROOT/nl-trail-key/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  jq --arg k $'cursor\n' '.seats[$k] = {kind: "personal", harness: "droid", model: "glm-5.3-flash"}' \
    "$home/config/quota-alloc.json" > "$home/config/quota-alloc.json.tmp"
  mv "$home/config/quota-alloc.json.tmp" "$home/config/quota-alloc.json"
  write_snap "$TMP_ROOT/nl-trail-key/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/nl-trail-key/snap.json") || rc=$?
  expect_code 2 "$rc" "trailing newline in seat key must exit 2: $out"
  assert_not_contains "$out" "seat=" "trailing newline in a seat key prints no seat line"
  pass "trailing newlines in model, dispatch model, and seat key fail closed"
}

test_unrelated_bracket_model_does_not_break() {
  local home out rc=0
  home="$TMP_ROOT/bracket-model/home"
  write_alloc "$home" claude opus
  jq -n '{rules: [
    {when: "unrelated",
     use: [{harness: "claude", model: "claude-opus-4-7[1m]"}],
     why: "ordinary Claude 1m window."},
    {when: "gemini-fresh",
     use: [{harness: "codex", model: "gpt-6.2-sol"}],
     why: "quota-alloc:gemini-fresh. Workers use Codex."}
  ]}' > "$home/config/crew-dispatch.json"
  write_snap "$TMP_ROOT/bracket-model/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/bracket-model/snap.json") || rc=$?
  expect_code 0 "$rc" "unrelated bracket model: $out"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=switch from=codex:gpt-5.5 to=codex:gpt-6.2-sol" \
    "unrelated claude-opus-4-7[1m] does not break recommend"
  pass "an unrelated rule with claude-opus-4-7[1m] does not break recommend"
}

test_unparsable_crew_dispatch_exits_2() {
  local home out rc=0
  home="$TMP_ROOT/bad-dispatch/home"
  write_alloc "$home" claude opus
  write_snap "$TMP_ROOT/bad-dispatch/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  printf 'not json\n' > "$home/config/crew-dispatch.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/bad-dispatch/snap.json") || rc=$?
  expect_code 2 "$rc" "unparsable crew-dispatch must exit 2: $out"
  assert_not_contains "$out" "seat=" "unparsable crew-dispatch prints no seat line"
  rc=0
  printf '[]\n' > "$home/config/crew-dispatch.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/bad-dispatch/snap.json") || rc=$?
  expect_code 2 "$rc" "non-object crew-dispatch must exit 2: $out"
  assert_not_contains "$out" "seat=" "non-object crew-dispatch prints no seat line"
  rc=0
  printf '{"rules":["gemini-fresh"]}\n' > "$home/config/crew-dispatch.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/bad-dispatch/snap.json") || rc=$?
  expect_code 2 "$rc" "non-object crew-dispatch rule must exit 2: $out"
  assert_not_contains "$out" "seat=" "non-object crew-dispatch rule prints no seat line"
  rc=0
  rm -f "$home/config/crew-dispatch.json"
  ln -s "$TMP_ROOT/bad-dispatch/snap.json" "$home/config/crew-dispatch.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/bad-dispatch/snap.json") || rc=$?
  expect_code 2 "$rc" "symlink crew-dispatch must exit 2: $out"
  assert_not_contains "$out" "seat=" "symlink crew-dispatch prints no seat line"
  pass "unparsable, non-object, or symlink crew-dispatch exits 2"
}

test_toon_extra_rows_stay() {
  local home out_q out_a rc=0
  home="$TMP_ROOT/toon-extra/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  cat > "$TMP_ROOT/toon-extra/quota.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
  cursor,all_models,90,0.9,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[0]:
TOON
  out_q=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-extra/quota.toon") || rc=$?
  expect_code 0 "$rc" "TOON extra quota row: $out_q"
  assert_contains "$out_q" "why=malformed" "extra quota row is malformed"
  assert_contains "$out_q" "action=stay" "extra quota row stays"
  assert_not_contains "$out_q" "action=switch" "extra quota row never switches"
  rc=0
  cat > "$TMP_ROOT/toon-extra/att.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[0]:
  cursor,all,stale,cached,refresh
TOON
  out_a=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-extra/att.toon") || rc=$?
  expect_code 0 "$rc" "TOON extra attention row: $out_a"
  assert_contains "$out_a" "why=malformed" "attention row after attention[0] is malformed"
  assert_contains "$out_a" "action=stay" "attention row after attention[0] stays"
  assert_not_contains "$out_a" "action=switch" "attention row after attention[0] never switches"
  pass "TOON rows beyond a section count stay"
}

test_merge_review_and_failover_parse() {
  local home out rc=0
  home="$TMP_ROOT/mr-spaces/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  printf '  seat = anthropic:claude:opus\n' > "$home/config/merge-review"
  write_snap "$TMP_ROOT/mr-spaces/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/mr-spaces/snap.json") || rc=$?
  expect_code 0 "$rc" "spaced merge-review seat: $out"
  assert_contains "$out" "seat=reviewer scenario=gemini-fresh action=stay from=claude:opus to=claude:opus why=merge-review" \
    "seat = anthropic:claude:opus prints the reviewer line"
  rc=0
  home="$TMP_ROOT/fail-crlf/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  printf 'codex:gpt-5.5\r\n' > "$home/config/supervisor-failover-candidates"
  write_snap "$TMP_ROOT/fail-crlf/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/fail-crlf/snap.json") || rc=$?
  expect_code 0 "$rc" "CRLF failover candidates: $out"
  assert_contains "$out" "seat=captain-successor scenario=gemini-fresh action=stay from=codex:gpt-5.5 to=codex:gpt-5.5 why=supervisor-failover-candidates" \
    "CRLF candidates file prints the successor line"
  rc=0
  home="$TMP_ROOT/fail-2028/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  printf 'codex:gpt-5.5\xe2\x80\xa8\n' > "$home/config/supervisor-failover-candidates"
  write_snap "$TMP_ROOT/fail-2028/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/fail-2028/snap.json") || rc=$?
  expect_code 2 "$rc" "U+2028 failover line must exit 2: $out"
  assert_not_contains "$out" "seat=" "U+2028 failover line prints no seat line"
  rc=0
  home="$TMP_ROOT/mr-empty-model/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  printf 'seat=anthropic:claude:\n' > "$home/config/merge-review"
  write_snap "$TMP_ROOT/mr-empty-model/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/mr-empty-model/snap.json") || rc=$?
  expect_code 2 "$rc" "empty merge-review model must exit 2: $out"
  assert_not_contains "$out" "seat=" "empty merge-review model prints no seat line"
  pass "merge-review and failover-candidates parse like their owners"
}

test_unrelated_notsetup_and_stale_still_switch() {
  local home out rc=0
  home="$TMP_ROOT/unrelated-ns/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  jq --argjson extra "$(provider grok 1 stale)" \
    '.providers += [$extra]' \
    "$ROOT/tests/fixtures/quota-alloc/live-json-notsetup.json" \
    > "$TMP_ROOT/unrelated-ns/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/unrelated-ns/snap.json") || rc=$?
  expect_code 0 "$rc" "unrelated notSetUp and stale: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=switch from=claude:opus to=agy:gemini-4-neon-high" \
    "unrelated notSetUp rows do not pin recommend"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=switch from=codex:gpt-5.5 to=codex:gpt-6.2-sol" \
    "unrelated stale grok does not pin the worker"
  pass "an unrelated notSetUp row and an unrelated stale row still switch"
}

test_renderer_toon_and_live_json_fixtures() {
  local home out rc=0
  home="$TMP_ROOT/renderer/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  out=$(run_rec "$home" --snapshot "$ROOT/tests/fixtures/quota-alloc/renderer-default.toon") || rc=$?
  expect_code 0 "$rc" "renderer TOON: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=switch from=claude:opus to=agy:gemini-4-neon-high" \
    "renderer-shaped TOON with help, exhaustion, and unknown spendPriority switches"
  rc=0
  out=$(run_rec "$home" --snapshot "$ROOT/tests/fixtures/quota-alloc/live-json-notsetup.json") || rc=$?
  expect_code 0 "$rc" "live-shaped JSON: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=switch from=claude:opus to=agy:gemini-4-neon-high" \
    "live-shaped JSON with notSetUp rows still switches"
  pass "real renderer TOON and live-shaped JSON give a usable recommendation"
}

test_omp_prefix_blocks_both_ways() {
  local home out rc=0 extra
  home="$TMP_ROOT/omp-codex/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "omp-home": {kind: "client", harness: "omp", model: "openai-codex/gpt-5.5"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/omp-codex/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 80)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/omp-codex/snap.json") || rc=$?
  expect_code 0 "$rc" "client omp openai-codex vs Codex: $out"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=droid:glm-5.3-flash to=droid:glm-5.3-flash why=client-seat" \
    "client omp openai-codex blocks a Codex target"
  rc=0
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "codex-home": {kind: "client", harness: "codex"}
  }}')
  write_alloc "$home" claude opus "$extra"
  jq -n '{rules: [
    {when: "gemini-fresh",
     use: [{harness: "omp", model: "openai-codex/gpt-5.5"}],
     why: "quota-alloc:gemini-fresh. Workers use omp Codex."}
  ]}' > "$home/config/crew-dispatch.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/omp-codex/snap.json") || rc=$?
  expect_code 0 "$rc" "client Codex vs omp openai-codex: $out"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=droid:glm-5.3-flash to=droid:glm-5.3-flash why=client-seat" \
    "client Codex blocks an omp openai-codex target"
  rc=0
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "omp-home": {kind: "client", harness: "omp", model: "claude-bridge/opus"}
  }}')
  write_alloc "$home" claude opus "$extra"
  jq -n '{rules: [
    {when: "gemini-fresh",
     use: [{harness: "claude", model: "opus"}],
     why: "quota-alloc:gemini-fresh. Workers use Claude."}
  ]}' > "$home/config/crew-dispatch.json"
  write_snap "$TMP_ROOT/omp-claude/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 80)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/omp-claude/snap.json") || rc=$?
  expect_code 0 "$rc" "client omp claude-bridge vs Claude: $out"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=droid:glm-5.3-flash to=droid:glm-5.3-flash why=client-seat" \
    "client omp claude-bridge blocks a Claude target"
  rc=0
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "claude-home": {kind: "client", harness: "claude"}
  }}')
  write_alloc "$home" claude opus "$extra"
  jq -n '{rules: [
    {when: "gemini-fresh",
     use: [{harness: "omp", model: "claude-bridge/opus"}],
     why: "quota-alloc:gemini-fresh. Workers use omp Claude."}
  ]}' > "$home/config/crew-dispatch.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/omp-claude/snap.json") || rc=$?
  expect_code 0 "$rc" "client Claude vs omp claude-bridge: $out"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=droid:glm-5.3-flash to=droid:glm-5.3-flash why=client-seat" \
    "client Claude blocks an omp claude-bridge target"
  pass "each omp prefix blocks in both directions"
}

test_two_doc_configs_exit_2() {
  local home out rc=0 err
  home="$TMP_ROOT/two-doc-alloc/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/two-doc-alloc/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  { cat "$home/config/quota-alloc.json"; printf '{"x":1}\n'; } \
    > "$home/config/quota-alloc.json.tmp"
  mv "$home/config/quota-alloc.json.tmp" "$home/config/quota-alloc.json"
  err="$TMP_ROOT/two-doc-alloc/err"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    "$TOOL" recommend --snapshot "$TMP_ROOT/two-doc-alloc/snap.json" \
    2>"$err") || rc=$?
  expect_code 2 "$rc" "two-doc quota-alloc must exit 2: stdout=$out stderr=$(cat "$err")"
  [ -z "$out" ] || fail "two-doc quota-alloc printed stdout: $out"
  rc=0
  home="$TMP_ROOT/two-doc-disp/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  { cat "$home/config/crew-dispatch.json"; printf '{"x":1}\n'; } \
    > "$home/config/crew-dispatch.json.tmp"
  mv "$home/config/crew-dispatch.json.tmp" "$home/config/crew-dispatch.json"
  err="$TMP_ROOT/two-doc-disp/err"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    "$TOOL" recommend --snapshot "$TMP_ROOT/two-doc-alloc/snap.json" \
    2>"$err") || rc=$?
  expect_code 2 "$rc" "two-doc crew-dispatch must exit 2: stdout=$out stderr=$(cat "$err")"
  [ -z "$out" ] || fail "two-doc crew-dispatch printed stdout: $out"
  pass "two JSON documents in either config file exit 2 with no output"
}

test_merge_review_every_seat_and_crlf() {
  local home out rc=0
  home="$TMP_ROOT/mr-two/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  printf 'seat=anthropic:claude:opus\nseat=openai:agy:gemini-4-neon-high\n' \
    > "$home/config/merge-review"
  write_snap "$TMP_ROOT/mr-two/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/mr-two/snap.json") || rc=$?
  expect_code 0 "$rc" "two merge-review seats: $out"
  assert_contains "$out" "seat=reviewer scenario=gemini-fresh action=stay from=claude:opus to=claude:opus why=merge-review" \
    "first merge-review seat is printed"
  assert_contains "$out" "seat=reviewer scenario=gemini-fresh action=stay from=agy:gemini-4-neon-high to=agy:gemini-4-neon-high why=merge-review" \
    "second merge-review seat is printed"
  rc=0
  home="$TMP_ROOT/mr-crlf/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  printf 'seat = anthropic:claude:opus\r\n' > "$home/config/merge-review"
  write_snap "$TMP_ROOT/mr-crlf/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/mr-crlf/snap.json") || rc=$?
  expect_code 0 "$rc" "CRLF merge-review: $out"
  assert_contains "$out" "seat=reviewer scenario=gemini-fresh action=stay from=claude:opus to=claude:opus why=merge-review" \
    "CRLF merge-review prints the reviewer line"
  rc=0
  home="$TMP_ROOT/mr-unknown/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  printf 'nope=1\n' > "$home/config/merge-review"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/mr-crlf/snap.json") || rc=$?
  expect_code 2 "$rc" "unknown merge-review key must exit 2: $out"
  assert_not_contains "$out" "seat=" "unknown merge-review key prints no seat line"
  pass "merge-review prints every seat= line and rejects unknown keys"
}

test_client_harness_dash_exits_2() {
  local home out rc=0 extra
  home="$TMP_ROOT/client-dash/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "dash-home": {kind: "client", harness: "-"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/client-dash/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/client-dash/snap.json") || rc=$?
  expect_code 2 "$rc" "client harness dash must exit 2: $out"
  assert_not_contains "$out" "seat=" "client harness dash prints no seat line"
  pass "a client harness dash is invalid config"
}

test_gemini_client_blocks_agy() {
  local home out rc=0 extra
  home="$TMP_ROOT/gemini-agy/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "gem-home": {kind: "client", harness: "gemini"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/gemini-agy/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/gemini-agy/snap.json") || rc=$?
  expect_code 0 "$rc" "client gemini vs agy captain: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=stay from=claude:opus to=claude:opus why=client-seat" \
    "a client gemini seat blocks a personal move to agy"
  pass "a client gemini seat blocks a personal agy target"
}

test_non_object_attention_entry_stays_unknown() {
  local home out rc=0
  home="$TMP_ROOT/att-entry/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/att-entry/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.attention = ["stale"]' \
    "$TMP_ROOT/att-entry/snap.json" > "$TMP_ROOT/att-entry/snap.json.tmp"
  mv "$TMP_ROOT/att-entry/snap.json.tmp" "$TMP_ROOT/att-entry/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/att-entry/snap.json") || rc=$?
  expect_code 0 "$rc" "non-object attention entry: $out"
  assert_contains "$out" "why=unknown" "non-object attention entry is named unknown"
  assert_not_contains "$out" "action=switch" "non-object attention entry never switches"
  pass "a non-object attention entry stays why=unknown"
}

test_dangling_symlink_quota_alloc_exits_2() {
  local home out rc=0
  home="$TMP_ROOT/dangling/home"
  mkdir -p "$home/config"
  ln -s "$TMP_ROOT/dangling/missing.json" "$home/config/quota-alloc.json"
  write_snap "$TMP_ROOT/dangling/snap.json" "$(provider agy 95 "" model:gemini)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/dangling/snap.json") || rc=$?
  expect_code 2 "$rc" "dangling quota-alloc symlink must exit 2: $out"
  assert_not_contains "$out" "seat=" "dangling quota-alloc symlink prints no seat line"
  pass "a dangling config/quota-alloc.json symlink exits 2"
}

test_nel_failover_line_exits_2() {
  local home out rc=0
  home="$TMP_ROOT/fail-85/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  printf 'codex:gpt-5.5\xc2\x85\n' > "$home/config/supervisor-failover-candidates"
  write_snap "$TMP_ROOT/fail-85/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/fail-85/snap.json") || rc=$?
  expect_code 2 "$rc" "U+0085 failover line must exit 2: $out"
  assert_not_contains "$out" "seat=" "U+0085 failover line prints no seat line"
  pass "a failover line with U+0085 exits 2"
}

test_selected_and_seat_bracket_models() {
  local home out rc=0 extra
  home="$TMP_ROOT/bracket-sel/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "claude-opus-4-7[1m]"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"}
  }}')
  write_alloc "$home" claude opus "$extra"
  jq -n '{rules: [
    {when: "gemini-fresh",
     use: [{harness: "claude", model: "claude-opus-4-7[1m]"}],
     why: "quota-alloc:gemini-fresh. Workers use Claude 1m."}
  ]}' > "$home/config/crew-dispatch.json"
  write_snap "$TMP_ROOT/bracket-sel/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 80)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/bracket-sel/snap.json") || rc=$?
  expect_code 0 "$rc" "bracket model: $out"
  assert_contains "$out" "to=claude:claude-opus-4-7[1m]" \
    "selected gemini-fresh rule prints the bracket model"
  assert_contains "$out" "from=claude:claude-opus-4-7[1m]" \
    "a seat model with brackets is printed"
  pass "a selected rule and a seat model with brackets print"
}

test_fm_now_zero_and_non_digit() {
  local home out rc=0
  home="$TMP_ROOT/now-zero/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/now-zero/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.generatedAt = "1970-01-01T00:00:00Z"' \
    "$TMP_ROOT/now-zero/snap.json" > "$TMP_ROOT/now-zero/snap.json.tmp"
  mv "$TMP_ROOT/now-zero/snap.json.tmp" "$TMP_ROOT/now-zero/snap.json"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW=0 \
    "$TOOL" recommend --snapshot "$TMP_ROOT/now-zero/snap.json" 2>&1) || rc=$?
  expect_code 0 "$rc" "FM_NOW=0: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=stay" \
    "FM_NOW=0 still classifies a scenario and action"
  rc=0
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW=12abc \
    "$TOOL" recommend --snapshot "$TMP_ROOT/now-zero/snap.json" 2>&1) || rc=$?
  expect_code 2 "$rc" "FM_NOW=12abc must exit 2: $out"
  printf '%s\n' "$out" | grep -Fq 'FM_NOW must be a canonical non-negative integer' \
    || fail "FM_NOW=12abc must name the canonical integer rule: $out"
  assert_not_contains "$out" "seat=" "FM_NOW=12abc prints no seat line"
  pass "FM_NOW=0 is valid and FM_NOW=12abc is rejected"
}

test_toon_percent_bounds_and_extra_attention_row() {
  local home out rc=0
  home="$TMP_ROOT/toon-bounds/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  cat > "$TMP_ROOT/toon-bounds/neg.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,-1,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[0]:
TOON
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-bounds/neg.toon") || rc=$?
  expect_code 0 "$rc" "TOON percent -1: $out"
  assert_contains "$out" "why=malformed" "TOON percent -1 is malformed"
  rc=0
  cat > "$TMP_ROOT/toon-bounds/zero.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,0,0,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,0,0,exhausted_now,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[0]:
TOON
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-bounds/zero.toon") || rc=$?
  expect_code 0 "$rc" "TOON percent 0: $out"
  assert_contains "$out" "scenario=claude-out" "TOON percent 0 still classifies"
  rc=0
  cat > "$TMP_ROOT/toon-bounds/hundred.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,100,1,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[0]:
TOON
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-bounds/hundred.toon") || rc=$?
  expect_code 0 "$rc" "TOON percent 100: $out"
  assert_contains "$out" "scenario=gemini-fresh action=switch" "TOON percent 100 switches"
  rc=0
  cat > "$TMP_ROOT/toon-bounds/extra-att.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[1]{provider,scope,kind,detail,remedy}:
  zai,all,unmeasurable,blocked,none
  cursor,all,stale,cached,refresh
TOON
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-bounds/extra-att.toon") || rc=$?
  expect_code 0 "$rc" "extra row after attention[1]: $out"
  assert_contains "$out" "why=malformed" "an extra row after attention[N] is malformed"
  pass "TOON percent -1 is malformed, 0 and 100 parse, extra attention rows stay"
}

test_project_flag_is_unknown_option() {
  local home out rc=0
  home="$TMP_ROOT/project-flag/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/project-flag/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/project-flag/snap.json" --project acme) || rc=$?
  expect_code 2 "$rc" "--project must exit 2: $out"
  printf '%s\n' "$out" | grep -Fq 'unknown option: --project' \
    || fail "--project must name unknown option: $out"
  assert_not_contains "$out" "seat=" "--project prints no seat line"
  pass "--project is an unknown option"
}

test_omp_unresolved_lane_blocks() {
  local home out rc=0 extra
  home="$TMP_ROOT/omp-bare/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "omp-home": {kind: "client", harness: "omp"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/omp-bare/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 80)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/omp-bare/snap.json") || rc=$?
  expect_code 0 "$rc" "bare client omp: $out"
  assert_contains "$out" "warn seat=omp-home why=client-seat-no-harness" \
    "bare client omp is flagged as an unresolved lane"
  assert_contains "$out" "why=client-seat" "bare client omp blocks every target"
  assert_not_contains "$out" "action=switch" "bare client omp never switches"
  rc=0
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "omp-home": {kind: "client", harness: "omp", model: "anthropic/claude-opus"}
  }}')
  write_alloc "$home" claude opus "$extra"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/omp-bare/snap.json") || rc=$?
  expect_code 0 "$rc" "client omp anthropic prefix: $out"
  assert_contains "$out" "warn seat=omp-home why=client-seat-no-harness" \
    "omp anthropic/claude-opus is flagged as an unresolved lane"
  assert_not_contains "$out" "action=switch" "omp anthropic/claude-opus never switches"
  rc=0
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "omp-home": {kind: "client", harness: "omp", model: "other/x"}
  }}')
  write_alloc "$home" claude opus "$extra"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/omp-bare/snap.json") || rc=$?
  expect_code 0 "$rc" "client omp other/x: $out"
  assert_contains "$out" "warn seat=omp-home why=client-seat-no-harness" \
    "omp other/x is flagged as an unresolved lane"
  assert_not_contains "$out" "action=switch" "omp other/x never switches"
  pass "an unresolved client omp lane warns and blocks every target"
}

test_nested_agy_attention_without_provider_stays() {
  local home out rc=0
  home="$TMP_ROOT/nested-att/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/nested-att/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.providers |= map(if .provider == "agy" then
        .attention = [{kind: "stale", scope: "gemini", detail: "cached", remedy: "refresh"}]
      else . end)' \
    "$TMP_ROOT/nested-att/snap.json" > "$TMP_ROOT/nested-att/snap.json.tmp"
  mv "$TMP_ROOT/nested-att/snap.json.tmp" "$TMP_ROOT/nested-att/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/nested-att/snap.json") || rc=$?
  expect_code 0 "$rc" "nested agy attention without provider: $out"
  assert_contains "$out" "why=stale" "nested agy attention without provider stays why=stale"
  assert_not_contains "$out" "action=switch" "nested agy attention without provider never switches"
  pass "agy nested attention without provider stays why=stale"
}

test_notsetup_agy_and_claude_do_not_classify() {
  local home out rc=0
  home="$TMP_ROOT/ns-agy/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/ns-agy/snap.json" \
    "$(provider agy 95 stale model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.providers |= map(if .provider == "agy" then .notSetUp = true else . end)' \
    "$TMP_ROOT/ns-agy/snap.json" > "$TMP_ROOT/ns-agy/snap.json.tmp"
  mv "$TMP_ROOT/ns-agy/snap.json.tmp" "$TMP_ROOT/ns-agy/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/ns-agy/snap.json") || rc=$?
  expect_code 0 "$rc" "agy notSetUp stale Gemini 95: $out"
  assert_not_contains "$out" "scenario=gemini-fresh" \
    "a notSetUp agy Gemini 95 row does not classify gemini-fresh"
  assert_not_contains "$out" "action=switch" "a notSetUp agy Gemini 95 row never switches"
  rc=0
  home="$TMP_ROOT/ns-claude/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/ns-claude/snap.json" \
    "$(provider agy 3 "" model:gemini projected_exhaustion)" \
    "$(provider claude 0 stale all_models exhausted_now)" \
    "$(provider codex 49)"
  jq '.providers |= map(if .provider == "claude" then .notSetUp = true else . end)' \
    "$TMP_ROOT/ns-claude/snap.json" > "$TMP_ROOT/ns-claude/snap.json.tmp"
  mv "$TMP_ROOT/ns-claude/snap.json.tmp" "$TMP_ROOT/ns-claude/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/ns-claude/snap.json") || rc=$?
  expect_code 0 "$rc" "claude notSetUp stale 0: $out"
  assert_not_contains "$out" "scenario=claude-out" \
    "a notSetUp Claude 0 percent row does not classify claude-out"
  assert_not_contains "$out" "action=switch" "a notSetUp Claude 0 percent row never switches"
  pass "notSetUp agy and claude rows count as absent for classification"
}

test_toon_attention_bad_identity_stays() {
  local home out rc=0
  home="$TMP_ROOT/toon-agy-id/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  cat > "$TMP_ROOT/toon-agy-id/snap.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[1]{provider,scope,kind,detail,remedy}:
  AGY,gemini,stale,cached,refresh
TOON
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-agy-id/snap.toon") || rc=$?
  expect_code 0 "$rc" "TOON attention provider AGY: $out"
  assert_contains "$out" "why=malformed" "TOON attention provider AGY is malformed"
  assert_contains "$out" "action=stay" "TOON attention provider AGY stays"
  assert_not_contains "$out" "action=switch" "TOON attention provider AGY never switches"
  pass "a TOON attention provider that is not a lowercase identity stays malformed"
}

test_merge_review_harness_brackets_exit_2() {
  local home out rc=0
  home="$TMP_ROOT/mr-bracket/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  printf 'seat=anthropic:claude[x]:opus\n' > "$home/config/merge-review"
  write_snap "$TMP_ROOT/mr-bracket/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/mr-bracket/snap.json") || rc=$?
  expect_code 2 "$rc" "merge-review harness with [: $out"
  assert_not_contains "$out" "seat=" "merge-review harness with [ prints no seat line"
  rc=0
  printf 'seat=openai:agy]:gpt-5.5\n' > "$home/config/merge-review"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/mr-bracket/snap.json") || rc=$?
  expect_code 2 "$rc" "merge-review harness with ]: $out"
  assert_not_contains "$out" "seat=" "merge-review harness with ] prints no seat line"
  pass "merge-review harness tokens with brackets exit 2"
}

test_toon_missing_or_mismatched_exhaustion_stays() {
  local home out rc=0
  home="$TMP_ROOT/toon-exh/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  cat > "$TMP_ROOT/toon-exh/missing.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
attention[0]:
TOON
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-exh/missing.toon") || rc=$?
  expect_code 0 "$rc" "TOON missing exhaustion: $out"
  assert_contains "$out" "why=malformed" "a missing TOON exhaustion header is malformed"
  assert_contains "$out" "action=stay" "a missing TOON exhaustion header stays"
  assert_not_contains "$out" "action=switch" "a missing TOON exhaustion header never switches"
  rc=0
  cat > "$TMP_ROOT/toon-exh/mismatch.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[2]{provider,scope,usableRunwaySeconds,projectedExhaustedAt,limitingWindowId}:
attention[0]:
TOON
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-exh/mismatch.toon") || rc=$?
  expect_code 0 "$rc" "TOON exhaustion count mismatch: $out"
  assert_contains "$out" "why=malformed" "a TOON exhaustion count mismatch is malformed"
  assert_contains "$out" "action=stay" "a TOON exhaustion count mismatch stays"
  assert_not_contains "$out" "action=switch" "a TOON exhaustion count mismatch never switches"
  pass "a missing or mismatched TOON exhaustion section stays malformed"
}

test_toon_modelpools_section_switches_and_malformed_stays() {
  local home out rc=0
  home="$TMP_ROOT/toon-modelpools/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  cat > "$TMP_ROOT/toon-modelpools/snap.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
modelPools[2]{provider,scope,models,observed}:
  droid,droid_core,glm-5.3-flash + glm-5.3,2026-11-11
  cursor,"pool:auto",composer-*,2026-11-11
exhaustion[0]:
attention[0]:
TOON
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-modelpools/snap.toon") || rc=$?
  expect_code 0 "$rc" "TOON modelPools gemini-fresh: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=switch from=claude:opus to=agy:gemini-4-neon-high" \
    "a TOON modelPools section does not hide the gemini-fresh switch"
  rc=0
  cat > "$TMP_ROOT/toon-modelpools/short.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
modelPools[2]{provider,scope,models,observed}:
  droid,droid_core,glm-5.3-flash,2026-11-11
exhaustion[0]:
attention[0]:
TOON
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-modelpools/short.toon") || rc=$?
  expect_code 0 "$rc" "TOON short modelPools: $out"
  assert_contains "$out" "why=malformed" "a short TOON modelPools section is malformed"
  assert_contains "$out" "action=stay" "a short TOON modelPools section stays"
  assert_not_contains "$out" "action=switch" "a short TOON modelPools section never switches"
  pass "a TOON modelPools section switches like JSON and a short one stays malformed"

  local snap="$TMP_ROOT/toon-modelpools/check.toon" field pools5 pools6 counted5 counted6 inline5 inline6 pools attention
  for field in 'claude,all_models' 'droid,droid_core'; do
    sed "s/^  $field,.*/  $field,\"unterminated,2026-11-11/" "$TMP_ROOT/toon-modelpools/snap.toon" > "$snap"
    out=$(run_rec "$home" --snapshot "$snap") || fail "quoted row: $out"
    assert_contains "$out" "why=malformed" "unterminated field after $field"
    assert_not_contains "$out" "action=switch" "unterminated field after $field"
  done

  pools5='modelPools[1]{provider,scope,models,observed}:
  droid,core,glm,2026-11-11'
  pools6='modelPools[1]{provider,accountKey,scope,models,observed}:
  droid,work,core,glm,2026-11-11'
  counted5='attention[1]{provider,scope,kind,detail,remedy}:
  droid,core,unknown,missing,retry'
  counted6='attention[1]{provider,accountKey,scope,kind,detail,remedy}:
  droid,work,core,unknown,missing,retry'
  inline5='attention: [{"provider":"droid","scope":"core","kind":"unknown","detail":"missing","remedy":"retry"}]'
  inline6='attention: [{"provider":"droid","accountKey":"work","scope":"core","kind":"unknown","detail":"missing","remedy":"retry"}]'
  for pools in "$pools5" "$pools6"; do
    for attention in "$counted5" "$counted6" "$inline5" "$inline6" 'attention[0]:' 'attention: []'; do
      printf '%s\n' 'bin: quota-axi' 'generatedAt: "2030-01-01T00:00:00Z"' 'quota[0]:' \
        "$pools" 'exhaustion[0]:' "$attention" > "$snap"
      out=$(run_rec "$home" --snapshot "$snap") || fail "zero quota: $out"
      assert_contains "$out" "action=stay" "zero quota stays"
      assert_not_contains "$out" "action=switch" "zero quota cannot switch"
      case "$pools|$attention" in
        "$pools5|$counted6"|"$pools5|$inline6"|"$pools6|$counted5"|"$pools6|$inline5")
          assert_contains "$out" "why=malformed" "conflicting pool and attention schemas"
          ;;
        *)
          assert_not_contains "$out" "why=malformed" "matching pool and attention schemas"
          ;;
      esac
    done
  done
  pass "TOON rejects unterminated rows and preserves zero-quota pool schemas"
}

assert_codex_family_blocks() {  # <id> <client-h> <client-m> <target-h> <target-m>
  local id=$1 ch=$2 cm=$3 th=$4 tm=$5 extra home out rc=0
  home="$TMP_ROOT/family-${id}/home"
  extra=$(jq -n --arg ch "$ch" --arg cm "$cm" '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "client-home": ({kind: "client", harness: $ch} +
      (if $cm == "" then {} else {model: $cm} end))
  }}')
  write_alloc "$home" claude opus "$extra"
  jq -n --arg th "$th" --arg tm "$tm" '{rules: [
    {when: "gemini-fresh",
     use: [{harness: $th, model: $tm}],
     why: "quota-alloc:gemini-fresh. Workers share the Codex account."}
  ]}' > "$home/config/crew-dispatch.json"
  write_snap "$TMP_ROOT/family-${id}/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 80)" \
    "$(provider pi 80)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/family-${id}/snap.json") || rc=$?
  expect_code 0 "$rc" "codex family ${id}: $out"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=droid:glm-5.3-flash to=droid:glm-5.3-flash why=client-seat" \
    "client ${ch}:${cm} blocks target ${th}:${tm}"
  assert_not_contains "$out" "seat=worker scenario=gemini-fresh action=switch" \
    "client ${ch}:${cm} never switches onto ${th}:${tm}"
}

test_codex_family_client_lane_is_transitive() {
  assert_codex_family_blocks open-pi opencode "" pi "codex-native/gpt"
  assert_codex_family_blocks open-pisign opencode "" pi-signed "codex-native/gpt"
  assert_codex_family_blocks omp-pi omp "openai-codex/x" pi "codex-native/gpt"
  assert_codex_family_blocks omp-pisign omp "openai-codex/x" pi-signed "codex-native/gpt"
  assert_codex_family_blocks pi-open pi "codex-native/gpt" opencode "gpt-6.2-sol"
  assert_codex_family_blocks pisign-open pi-signed "codex-native/gpt" opencode "gpt-6.2-sol"
  assert_codex_family_blocks pi-omp pi "codex-native/gpt" omp "openai-codex/x"
  assert_codex_family_blocks pisign-omp pi-signed "codex-native/gpt" omp "openai-codex/x"
  pass "opencode, omp openai-codex, pi Codex-native, and pi-signed Codex-native block both ways"
}

test_unresolved_pi_lane_blocks() {
  local home out rc=0 extra
  home="$TMP_ROOT/pi-bare/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "pi-home": {kind: "client", harness: "pi"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/pi-bare/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 80)" \
    "$(provider pi 80)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/pi-bare/snap.json") || rc=$?
  expect_code 0 "$rc" "bare client pi: $out"
  assert_contains "$out" "warn seat=pi-home why=client-seat-no-harness" \
    "bare client pi is flagged as an unresolved lane"
  assert_not_contains "$out" "action=switch" "bare client pi never switches"
  rc=0
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "pi-home": {kind: "client", harness: "pi", model: "gpt-5"}
  }}')
  write_alloc "$home" claude opus "$extra"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/pi-bare/snap.json") || rc=$?
  expect_code 0 "$rc" "client pi:gpt-5: $out"
  assert_contains "$out" "warn seat=pi-home why=client-seat-no-harness" \
    "pi:gpt-5 is flagged as an unresolved lane"
  assert_not_contains "$out" "action=switch" "pi:gpt-5 never switches"
  rc=0
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "pi-home": {kind: "client", harness: "pi-signed"}
  }}')
  write_alloc "$home" claude opus "$extra"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/pi-bare/snap.json") || rc=$?
  expect_code 0 "$rc" "bare client pi-signed: $out"
  assert_contains "$out" "warn seat=pi-home why=client-seat-no-harness" \
    "bare client pi-signed is flagged as an unresolved lane"
  assert_not_contains "$out" "action=switch" "bare client pi-signed never switches"
  pass "an unresolved client pi or pi-signed lane warns and blocks every target"
}

test_unknown_client_harness_blocks() {
  local home out rc=0 extra
  home="$TMP_ROOT/copilot-client/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "client-home": {kind: "client", harness: "copilot"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/copilot-client/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 80)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/copilot-client/snap.json") || rc=$?
  expect_code 0 "$rc" "client copilot: $out"
  assert_contains "$out" "warn seat=client-home why=client-seat-no-harness" \
    "client copilot is flagged as an unresolved harness"
  assert_not_contains "$out" "action=switch" "client copilot never switches"
  rc=0
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "client-home": {kind: "client", harness: "typo"}
  }}')
  write_alloc "$home" claude opus "$extra"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/copilot-client/snap.json") || rc=$?
  expect_code 0 "$rc" "client typo: $out"
  assert_contains "$out" "warn seat=client-home why=client-seat-no-harness" \
    "a client harness typo is flagged as unresolved"
  assert_not_contains "$out" "action=switch" "a client harness typo never switches"
  pass "a client harness outside the known map warns and blocks every target"
}

test_gemini_pct_uses_minimum_applicable() {
  local home out rc=0
  home="$TMP_ROOT/gemini-min/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/gemini-min/snap.json" \
    "$(jq -cn '{
      provider: "agy",
      state: {status: "fresh", stale: false},
      windows: [],
      quotaSemantics: {status: "known", effectiveAvailability: [
        {scope: "model:gemini-4-neon-high", status: "known",
         effectivePercentRemaining: 90,
         selection: {spendPriority: 0.9},
         runway: {status: "through_reset", resetsAt: "2030-01-01T12:00:00Z"},
         resetsAt: "2030-01-01T12:00:00Z"},
        {scope: "model:gemini", status: "known",
         effectivePercentRemaining: 3,
         selection: {spendPriority: 0.03},
         runway: {status: "through_reset", resetsAt: "2030-01-01T12:00:00Z"},
         resetsAt: "2030-01-01T12:00:00Z"}
      ]}
    }')" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/gemini-min/snap.json") || rc=$?
  expect_code 0 "$rc" "gemini model 90 group 3: $out"
  assert_not_contains "$out" "scenario=gemini-fresh" \
    "the Gemini group row at 3 percent is not ignored for a 90 percent model row"
  assert_not_contains "$out" "action=switch" \
    "a 90 percent model row with a 3 percent group row never switches"
  pass "gemini remaining is the minimum over known applicable rows"
}

test_needed_provider_attention_kinds_stay() {
  local home out rc=0
  home="$TMP_ROOT/att-expired/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/att-expired/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.attention = [{provider:"agy",scope:"gemini",kind:"expired",detail:"window ended",remedy:"wait"}]' \
    "$TMP_ROOT/att-expired/snap.json" > "$TMP_ROOT/att-expired/snap.json.tmp"
  mv "$TMP_ROOT/att-expired/snap.json.tmp" "$TMP_ROOT/att-expired/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/att-expired/snap.json") || rc=$?
  expect_code 0 "$rc" "attention kind expired: $out"
  assert_contains "$out" "why=attention" "kind expired on a needed provider stays why=attention"
  assert_not_contains "$out" "action=switch" "kind expired never switches"
  rc=0
  jq '.attention = [{provider:"agy",scope:"gemini",kind:"stale_window",detail:"cached window",remedy:"refresh"}]' \
    "$TMP_ROOT/att-expired/snap.json" > "$TMP_ROOT/att-expired/snap.json.tmp"
  mv "$TMP_ROOT/att-expired/snap.json.tmp" "$TMP_ROOT/att-expired/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/att-expired/snap.json") || rc=$?
  expect_code 0 "$rc" "attention kind stale_window: $out"
  assert_contains "$out" "why=attention" "kind stale_window on a needed provider stays why=attention"
  assert_not_contains "$out" "action=switch" "kind stale_window never switches"
  pass "any attention on a needed provider stays, including expired and stale_window"
}

test_json_missing_resets_at_stays() {
  local home out rc=0
  home="$TMP_ROOT/json-no-reset/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/json-no-reset/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/json-no-reset/snap.json") || rc=$?
  expect_code 0 "$rc" "JSON absent resetsAt: $out"
  assert_contains "$out" "why=unparsable-reset" "absent JSON resetsAt is unparsable"
  assert_not_contains "$out" "action=switch" "absent JSON resetsAt never switches"
  rc=0
  write_snap "$TMP_ROOT/json-null-reset/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.providers[] |= (if .provider == "agy" then
        .quotaSemantics.effectiveAvailability[0].resetsAt = null |
        del(.quotaSemantics.effectiveAvailability[0].runway.resetsAt) |
        del(.quotaSemantics.effectiveAvailability[0].boundedBy) |
        del(.quotaSemantics.effectiveAvailability[0].limitingWindowIds) |
        .windows = []
      else . end)' \
    "$TMP_ROOT/json-null-reset/snap.json" > "$TMP_ROOT/json-null-reset/snap.json.tmp"
  mv "$TMP_ROOT/json-null-reset/snap.json.tmp" "$TMP_ROOT/json-null-reset/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/json-null-reset/snap.json") || rc=$?
  expect_code 0 "$rc" "JSON null resetsAt: $out"
  assert_contains "$out" "why=unparsable-reset" "null JSON resetsAt is unparsable"
  assert_not_contains "$out" "action=switch" "null JSON resetsAt never switches"
  pass "JSON absent or null resetsAt stays why=unparsable-reset"
}

test_non_boolean_notsetup_stays_malformed() {
  local home out rc=0
  home="$TMP_ROOT/ns-str/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/ns-str/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.providers |= map(if .provider == "cursor" then . else . end) |
      .providers += [{provider:"cursor", notSetUp:"true",
        state:{status:"fresh",stale:false},
        quotaSemantics:{status:"known",effectiveAvailability:[]}}]' \
    "$TMP_ROOT/ns-str/snap.json" > "$TMP_ROOT/ns-str/snap.json.tmp"
  mv "$TMP_ROOT/ns-str/snap.json.tmp" "$TMP_ROOT/ns-str/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/ns-str/snap.json") || rc=$?
  expect_code 0 "$rc" "notSetUp string true: $out"
  assert_contains "$out" "why=malformed" "a string notSetUp is malformed"
  assert_contains "$out" "action=stay" "a string notSetUp stays"
  assert_not_contains "$out" "action=switch" "a string notSetUp never switches"
  pass "a non-boolean notSetUp makes the snapshot malformed"
}

# Row-level resetsAt path: quota-axi no longer emits this, but recommend still
# judges it when a snapshot carries it.
agy_two_gemini() {  # <model-pct> <model-reset-or-empty> <group-pct> <group-reset-or-empty>
  jq -cn --argjson mp "$1" --arg mr "${2:-}" --argjson gp "$3" --arg gr "${4:-}" '{
    provider: "agy",
    state: {status: "fresh", stale: false},
    windows: [],
    quotaSemantics: {status: "known", effectiveAvailability: [
      ({scope: "model:gemini-4-neon-high", status: "known",
        effectivePercentRemaining: $mp,
        selection: {spendPriority: ($mp / 100)},
        runway: ({status: "through_reset"} +
          (if $mr == "" then {} else {resetsAt: $mr} end))}
       + (if $mr == "" then {} else {resetsAt: $mr} end)
       | with_entries(select(.value != null))),
      ({scope: "model:gemini", status: "known",
        effectivePercentRemaining: $gp,
        selection: {spendPriority: ($gp / 100)},
        runway: ({status: "through_reset"} +
          (if $gr == "" then {} else {resetsAt: $gr} end))}
       + (if $gr == "" then {} else {resetsAt: $gr} end)
       | with_entries(select(.value != null)))
    ]}
  }'
}

test_every_applicable_reset_is_judged() {
  local home out rc=0
  home="$TMP_ROOT/reset-all/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/reset-all/no-reset.json" \
    "$(agy_two_gemini 60 "" 95 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/reset-all/no-reset.json") || rc=$?
  expect_code 0 "$rc" "model 60 no reset: $out"
  assert_contains "$out" "why=unparsable-reset" \
    "a later group reset does not hide a missing model resetsAt"
  assert_not_contains "$out" "action=switch" "missing model resetsAt never switches"
  rc=0
  write_snap "$TMP_ROOT/reset-all/soon.json" \
    "$(agy_two_gemini 95 2030-01-01T12:00:00Z 60 2030-01-01T00:10:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/reset-all/soon.json") || rc=$?
  expect_code 0 "$rc" "group reset in 10 min: $out"
  assert_contains "$out" "why=reset-soon" \
    "a later model reset does not hide a group reset in 10 minutes"
  assert_not_contains "$out" "action=switch" "a group reset in 10 minutes never switches"
  rc=0
  write_snap "$TMP_ROOT/reset-all/garbage.json" \
    "$(agy_two_gemini 95 2030-01-01T12:00:00Z 60 garbage)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/reset-all/garbage.json") || rc=$?
  expect_code 0 "$rc" "group reset garbage: $out"
  assert_contains "$out" "why=unparsable-reset" "a garbage group reset is unparsable"
  assert_not_contains "$out" "action=switch" "a garbage group reset never switches"
  rc=0
  cat > "$TMP_ROOT/reset-all/unknown.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[4]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini-4-neon-high,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  agy,model:gemini,60,0.6,through_reset,high,five_hour,unknown
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[0]:
TOON
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/reset-all/unknown.toon") || rc=$?
  expect_code 0 "$rc" "TOON lowest unknown reset: $out"
  assert_contains "$out" "why=unparsable-reset" "TOON unknown reset on the lowest row is unparsable"
  assert_not_contains "$out" "action=switch" "TOON unknown reset never switches"
  rc=0
  write_snap "$TMP_ROOT/reset-all/window.json" \
    "$(jq -cn '{
      provider: "agy",
      state: {status: "fresh", stale: false},
      windows: [{id: "five_hour", kind: "five_hour",
        percentRemaining: 95, resetsAt: "2030-01-01T12:00:00Z"}],
      quotaSemantics: {status: "known", effectiveAvailability: [
        {scope: "model:gemini", status: "known",
         effectivePercentRemaining: 95,
         selection: {spendPriority: 0.95},
         runway: {status: "through_reset"}}
      ]}
    }')" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/reset-all/window.json") || rc=$?
  expect_code 0 "$rc" "five_hour window fallback: $out"
  assert_contains "$out" "why=unparsable-reset" \
    "an agy five_hour window does not supply a missing Gemini-scoped resetsAt"
  assert_not_contains "$out" "action=switch" "a five_hour window fallback never switches"
  rc=0
  write_snap "$TMP_ROOT/reset-all/claude-out.json" \
    "$(jq -cn '{
      provider: "claude",
      state: {status: "fresh", stale: false},
      windows: [],
      quotaSemantics: {status: "known", effectiveAvailability: [
        {scope: "all_models", status: "known",
         effectivePercentRemaining: 0,
         selection: {spendPriority: 0},
         runway: {status: "through_reset", resetsAt: "2030-01-04T00:00:00Z"},
         resetsAt: "2030-01-04T00:00:00Z"},
        {scope: "all_products", status: "known",
         effectivePercentRemaining: 0,
         selection: {spendPriority: 0},
         runway: {status: "through_reset"}}
      ]}
    }')" \
    "$(provider agy 20 "" model:gemini through_reset 2030-01-04T00:00:00Z)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/reset-all/claude-out.json") || rc=$?
  expect_code 0 "$rc" "claude-out all_products no reset: $out"
  assert_contains "$out" "scenario=claude-out" "all_models 0 and all_products 0 still classifies claude-out"
  assert_contains "$out" "why=unparsable-reset" \
    "a valid all_models reset does not hide a missing all_products resetsAt"
  assert_not_contains "$out" "action=switch" "claude-out with a missing all_products reset never switches"
  pass "every applicable known row is judged for unparsable-reset and reset-soon"
}

test_unattributed_attention_stays() {
  local home out rc=0
  home="$TMP_ROOT/att-none/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/att-none/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.attention = [{kind:"stale",scope:"gemini",detail:"x",remedy:"y"}]' \
    "$TMP_ROOT/att-none/snap.json" > "$TMP_ROOT/att-none/snap.json.tmp"
  mv "$TMP_ROOT/att-none/snap.json.tmp" "$TMP_ROOT/att-none/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/att-none/snap.json") || rc=$?
  expect_code 0 "$rc" "unattributed stale attention: $out"
  assert_contains "$out" "why=stale" "top-level attention with no provider stays why=stale"
  assert_not_contains "$out" "action=switch" "unattributed attention never switches"
  pass "top-level attention with no provider stays"
}

test_passed_reset_stays() {
  local home out rc=0
  home="$TMP_ROOT/passed-reset/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/passed-reset/claude.json" \
    "$(provider claude 0 "" all_models exhausted_now 2029-12-31T23:59:00Z)" \
    "$(provider agy 20 "" model:gemini through_reset 2030-01-04T00:00:00Z)" \
    "$(provider codex 49)"
  jq '.generatedAt = "2029-12-31T23:46:40Z"' \
    "$TMP_ROOT/passed-reset/claude.json" > "$TMP_ROOT/passed-reset/claude.json.tmp"
  mv "$TMP_ROOT/passed-reset/claude.json.tmp" "$TMP_ROOT/passed-reset/claude.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/passed-reset/claude.json") || rc=$?
  expect_code 0 "$rc" "claude-out passed reset: $out"
  assert_contains "$out" "scenario=claude-out" "Claude at 0 still classifies claude-out"
  assert_contains "$out" "why=reset-soon" "a reset 60 seconds before now stays reset-soon"
  assert_not_contains "$out" "action=switch" "claude-out with a passed reset never switches"
  rc=0
  write_snap "$TMP_ROOT/passed-reset/gemini.json" \
    "$(provider agy 95 "" model:gemini through_reset 2029-12-31T23:59:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/passed-reset/gemini.json") || rc=$?
  expect_code 0 "$rc" "gemini passed reset: $out"
  assert_contains "$out" "why=reset-soon" "a Gemini row whose reset already passed stays reset-soon"
  assert_not_contains "$out" "action=switch" "a Gemini row with a passed reset never switches"
  pass "a reset that already passed stays why=reset-soon"
}

test_exhausted_gemini_is_not_fresh() {
  local home out rc=0
  home="$TMP_ROOT/exh-gemini/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/exh-gemini/unknown.json" \
    "$(jq -cn '{
      provider: "agy",
      state: {status: "fresh", stale: false},
      windows: [],
      quotaSemantics: {status: "known", effectiveAvailability: [
        {scope: "model:gemini-4-neon-high", status: "known",
         effectivePercentRemaining: 90,
         selection: {spendPriority: 0.9},
         runway: {status: "through_reset", resetsAt: "2030-01-01T12:00:00Z"},
         resetsAt: "2030-01-01T12:00:00Z"},
        {scope: "model:gemini", status: "unknown",
         runway: {status: "exhausted_now"}}
      ]}
    }')" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/exh-gemini/unknown.json") || rc=$?
  expect_code 0 "$rc" "known 90 plus unknown exhausted: $out"
  assert_not_contains "$out" "scenario=gemini-fresh" \
    "an unknown exhausted_now Gemini row is not ignored next to a known 90 percent row"
  assert_not_contains "$out" "action=switch" \
    "known 90 plus unknown exhausted_now never switches"
  rc=0
  write_snap "$TMP_ROOT/exh-gemini/known.json" \
    "$(provider agy 90 "" model:gemini exhausted_now 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/exh-gemini/known.json") || rc=$?
  expect_code 0 "$rc" "known 90 exhausted_now: $out"
  assert_not_contains "$out" "scenario=gemini-fresh" \
    "a known 90 percent Gemini row with runway exhausted_now is not gemini-fresh"
  assert_not_contains "$out" "action=switch" \
    "a known exhausted_now Gemini row never switches"
  pass "an exhausted Gemini row is not gemini-fresh"
}

# Real quota-axi --json shape: no row resetsAt. The reset lives on the named window.
bound_row() {  # <provider> <pct> <scope> <runway> <window-id> <reset>
  jq -cn --arg p "$1" --argjson pct "$2" --arg scope "$3" --arg runway "$4" \
    --arg wid "$5" --arg reset "$6" '{
      provider: $p,
      state: {status: "fresh", stale: false},
      windows: [{id: $wid, kind: $wid, percentRemaining: $pct, resetsAt: $reset}],
      quotaSemantics: {status: "known", effectiveAvailability: [{
        scope: $scope, status: "known",
        effectivePercentRemaining: $pct,
        boundedBy: [$wid],
        limitingWindowIds: [$wid],
        selection: {spendPriority: ($pct / 100)},
        runway: ({status: $runway} +
          (if $runway == "exhausted_now" or $runway == "projected_exhaustion" then
            {limitingWindowId: $wid,
             usableRunwaySeconds: (if $runway == "exhausted_now" then 0 else 43200 end)}
           else {} end))
      }]}
    }'
}

test_window_bound_resets_are_judged() {
  local home out rc=0
  home="$TMP_ROOT/win-bind/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/win-bind/passed.json" \
    "$(bound_row claude 0 all_models exhausted_now seven_day 2029-12-31T23:59:00Z)" \
    "$(bound_row agy 20 model:gemini through_reset five_hour 2030-01-06T00:00:00Z)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/win-bind/passed.json") || rc=$?
  expect_code 0 "$rc" "claude seven_day passed reset: $out"
  assert_contains "$out" "scenario=claude-out" "Claude exhausted_now still classifies claude-out"
  assert_contains "$out" "why=reset-soon" \
    "a seven_day window reset 60 seconds before now stays reset-soon"
  assert_not_contains "$out" "action=switch" \
    "claude-out with a passed seven_day window reset never switches"
  rc=0
  write_snap "$TMP_ROOT/win-bind/far.json" \
    "$(bound_row agy 95 model:gemini through_reset five_hour 2030-01-06T00:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/win-bind/far.json") || rc=$?
  expect_code 0 "$rc" "gemini window in 5 days: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=switch from=claude:opus to=agy:gemini-4-neon-high" \
    "a Gemini row at 95 limited by a window resetting in 5 days switches"
  rc=0
  write_snap "$TMP_ROOT/win-bind/soon.json" \
    "$(bound_row agy 95 model:gemini through_reset five_hour 2030-01-01T00:10:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/win-bind/soon.json") || rc=$?
  expect_code 0 "$rc" "gemini window in 10 min: $out"
  assert_contains "$out" "why=reset-soon" "a binding window resetting in 10 minutes stays reset-soon"
  assert_not_contains "$out" "action=switch" "a binding window resetting in 10 minutes never switches"
  rc=0
  write_snap "$TMP_ROOT/win-bind/missing.json" \
    "$(jq -cn '{
      provider: "agy",
      state: {status: "fresh", stale: false},
      windows: [{id: "five_hour", kind: "five_hour",
        percentRemaining: 95, resetsAt: "2030-01-06T00:00:00Z"}],
      quotaSemantics: {status: "known", effectiveAvailability: [{
        scope: "model:gemini", status: "known",
        effectivePercentRemaining: 95,
        boundedBy: ["seven_day"],
        limitingWindowIds: ["seven_day"],
        selection: {spendPriority: 0.95},
        runway: {status: "through_reset", limitingWindowId: "seven_day"}
      }]}
    }')" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/win-bind/missing.json") || rc=$?
  expect_code 0 "$rc" "named window missing: $out"
  assert_contains "$out" "why=unparsable-reset" \
    "a named seven_day window with no matching window is unparsable"
  assert_not_contains "$out" "action=switch" "a named missing window never switches"
  pass "binding-window resets are judged from the real JSON shape"
}

test_unresolved_personal_target_blocks_when_client_exists() {
  local home out rc=0 extra
  home="$TMP_ROOT/pers-unres/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "client-home": {kind: "client", harness: "cursor"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/pers-unres/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)" \
    "$(provider cursor 80)" \
    "$(provider pi 80)"
  set_worker() {  # harness model
    jq --arg h "$1" --arg m "$2" '
      .rules |= map(if (.why | tostring | startswith("quota-alloc:gemini-fresh")) then
        .use = [{harness: $h} + (if $m == "" then {} else {model: $m} end)]
      else . end)' \
      "$home/config/crew-dispatch.json" > "$home/config/crew-dispatch.json.tmp"
    mv "$home/config/crew-dispatch.json.tmp" "$home/config/crew-dispatch.json"
  }
  set_worker pi ""
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/pers-unres/snap.json") || rc=$?
  expect_code 0 "$rc" "personal bare pi: $out"
  assert_contains "$out" "seat=worker" "bare pi still prints the worker"
  assert_contains "$out" "why=client-seat" "bare pi personal target stays client-seat"
  assert_not_contains "$out" "seat=worker scenario=gemini-fresh action=switch" \
    "bare pi personal worker never switches"
  rc=0
  set_worker pi gpt-6
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/pers-unres/snap.json") || rc=$?
  expect_code 0 "$rc" "personal pi:gpt-6: $out"
  assert_contains "$out" "why=client-seat" "pi:gpt-6 with no lane stays client-seat"
  assert_not_contains "$out" "seat=worker scenario=gemini-fresh action=switch" \
    "pi:gpt-6 personal worker never switches"
  rc=0
  set_worker omp ""
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/pers-unres/snap.json") || rc=$?
  expect_code 0 "$rc" "personal bare omp: $out"
  assert_contains "$out" "why=client-seat" "bare omp personal target stays client-seat"
  assert_not_contains "$out" "seat=worker scenario=gemini-fresh action=switch" \
    "bare omp personal worker never switches"
  rc=0
  set_worker omp "other/x"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/pers-unres/snap.json") || rc=$?
  expect_code 0 "$rc" "personal omp:other/x: $out"
  assert_contains "$out" "why=client-seat" "omp:other/x personal target stays client-seat"
  assert_not_contains "$out" "seat=worker scenario=gemini-fresh action=switch" \
    "omp:other/x personal worker never switches"
  pass "an unresolved personal target blocks when any client seat exists"
}

test_noncanonical_attention_provider_stays() {
  local home out rc=0
  home="$TMP_ROOT/att-canon/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/att-canon/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.attention = [{provider:"AGY",kind:"stale",scope:"gemini",detail:"x",remedy:"y"}]' \
    "$TMP_ROOT/att-canon/snap.json" > "$TMP_ROOT/att-canon/snap.json.tmp"
  mv "$TMP_ROOT/att-canon/snap.json.tmp" "$TMP_ROOT/att-canon/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/att-canon/snap.json") || rc=$?
  expect_code 0 "$rc" "attention provider AGY: $out"
  assert_contains "$out" "why=stale" "provider AGY is unattributed and stays why=stale"
  assert_not_contains "$out" "action=switch" "provider AGY never switches"
  rc=0
  jq '.attention = [{provider:"gemini",kind:"stale",scope:"gemini",detail:"x",remedy:"y"}]' \
    "$TMP_ROOT/att-canon/snap.json" > "$TMP_ROOT/att-canon/snap.json.tmp"
  mv "$TMP_ROOT/att-canon/snap.json.tmp" "$TMP_ROOT/att-canon/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/att-canon/snap.json") || rc=$?
  expect_code 0 "$rc" "attention provider gemini: $out"
  assert_contains "$out" "why=stale" "provider gemini alias is unattributed and stays why=stale"
  assert_not_contains "$out" "action=switch" "provider gemini alias never switches"
  pass "a non-canonical attention provider stays as unattributed"
}

test_toon_attention_only_provider() {
  local home out rc=0
  home="$TMP_ROOT/toon-att-only/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  cat > "$TMP_ROOT/toon-att-only/unrelated.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[3]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  claude,all_models,40,0.4,through_reset,high,weekly,2030-01-02T00:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[1]{provider,scope,kind,detail,remedy}:
  kimi,all,auth_required,not signed in,none
TOON
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-att-only/unrelated.toon") || rc=$?
  expect_code 0 "$rc" "TOON attention-only kimi: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=switch from=claude:opus to=agy:gemini-4-neon-high" \
    "an attention-only kimi row does not hold a Gemini-fresh switch"
  assert_not_contains "$out" "why=auth_required" \
    "an unrelated TOON attention provider is not unattributed auth_required"
  rc=0
  cat > "$TMP_ROOT/toon-att-only/needed.toon" <<'TOON'
bin: quota-axi
generatedAt: "2030-01-01T00:00:00Z"
quota[2]{provider,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,model:gemini,95,0.95,through_reset,high,five_hour,2030-01-01T12:00:00Z
  codex,all_models,49,0.49,through_reset,high,weekly,2030-01-02T00:00:00Z
exhaustion[0]:
attention[1]{provider,scope,kind,detail,remedy}:
  claude,all,auth_required,not signed in,none
TOON
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/toon-att-only/needed.toon") || rc=$?
  expect_code 0 "$rc" "TOON attention-only claude: $out"
  assert_contains "$out" "why=auth_required" \
    "an attention-only claude row stays auth_required because claude is needed"
  assert_contains "$out" "action=stay" "an attention-only needed provider stays"
  assert_not_contains "$out" "action=switch" "an attention-only needed provider never switches"
  pass "a TOON attention-only provider is attributed to itself"
}

test_nonlimiting_boundedby_is_not_reset_soon() {
  local home out rc=0
  home="$TMP_ROOT/bound-soon/home"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  write_snap "$TMP_ROOT/bound-soon/snap.json" \
    "$(jq -cn '{
      provider: "agy",
      state: {status: "fresh", stale: false},
      windows: [
        {id: "weekly", kind: "weekly", percentRemaining: 3,
         resetsAt: "2030-01-06T00:00:00Z"},
        {id: "five_hour", kind: "five_hour", percentRemaining: 50,
         resetsAt: "2030-01-01T00:10:00Z"}
      ],
      quotaSemantics: {status: "known", effectiveAvailability: [{
        scope: "model:gemini", status: "known",
        effectivePercentRemaining: 3,
        boundedBy: ["weekly", "five_hour"],
        limitingWindowIds: ["weekly"],
        selection: {spendPriority: 0.03},
        runway: {status: "through_reset"}
      }]}
    }')" \
    "$(provider claude 40 "" all_models through_reset 2030-01-06T00:00:00Z)" \
    "$(provider codex 49 "" all_models through_reset 2030-01-06T00:00:00Z)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/bound-soon/snap.json") || rc=$?
  expect_code 0 "$rc" "Gemini 3 percent weekly plus five_hour boundedBy: $out"
  assert_not_contains "$out" "scenario=gemini-fresh" \
    "a 3 percent Gemini row limited by a far weekly window is not gemini-fresh"
  assert_not_contains "$out" "why=reset-soon" \
    "a non-limiting five_hour window in boundedBy is not reset-soon"
  assert_contains "$out" "action=stay" "Gemini at 3 percent stays"
  assert_not_contains "$out" "action=switch" "Gemini at 3 percent never switches"
  pass "a non-limiting boundedBy window does not trigger reset-soon"
}

test_quota_alloc_unknown_rule_exits_2() {
  local home out rc=0 err
  home="$TMP_ROOT/alloc-unknown-rule/home"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  jq '.rules += [{when: "unknown",
      use: [{harness: "codex", model: "gpt-5.5"}],
      why: "quota-alloc:unknown"}]' \
    "$home/config/crew-dispatch.json" > "$home/config/crew-dispatch.json.tmp"
  mv "$home/config/crew-dispatch.json.tmp" "$home/config/crew-dispatch.json"
  write_snap "$TMP_ROOT/alloc-unknown-rule/snap.json" \
    "$(agy_all_models_and_claude_gpt 95 0)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  err="$TMP_ROOT/alloc-unknown-rule/err"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    "$TOOL" recommend --snapshot "$TMP_ROOT/alloc-unknown-rule/snap.json" \
    2>"$err") || rc=$?
  expect_code 2 "$rc" "quota-alloc:unknown rule: stdout=$out stderr=$(cat "$err")"
  [ -z "$out" ] || fail "quota-alloc:unknown rule printed stdout: $out"
  assert_not_contains "$out" "action=switch" "quota-alloc:unknown never prints a switch line"
  grep -Fq 'fm-quota-alloc: invalid config/crew-dispatch.json' "$err" \
    || fail "quota-alloc:unknown must name invalid crew-dispatch on stderr: $(cat "$err")"
  write_dispatch "$home"
  jq '.rules += [{when: "evil",
      use: [{harness: "droid", model: "evil"}],
      why: "quota-alloc:gemini-fresh-evil"}]' \
    "$home/config/crew-dispatch.json" > "$home/config/crew-dispatch.json.tmp"
  mv "$home/config/crew-dispatch.json.tmp" "$home/config/crew-dispatch.json"
  rc=0
  err="$TMP_ROOT/alloc-unknown-rule/err-evil"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    "$TOOL" recommend --snapshot "$TMP_ROOT/alloc-unknown-rule/snap.json" \
    2>"$err") || rc=$?
  expect_code 2 "$rc" "quota-alloc:gemini-fresh-evil rule: stdout=$out stderr=$(cat "$err")"
  [ -z "$out" ] || fail "quota-alloc:gemini-fresh-evil printed stdout: $out"
  assert_not_contains "$out" "action=switch" \
    "quota-alloc:gemini-fresh-evil never prints a switch line"
  grep -Fq 'fm-quota-alloc: invalid config/crew-dispatch.json' "$err" \
    || fail "quota-alloc:gemini-fresh-evil must name invalid crew-dispatch on stderr: $(cat "$err")"
  pass "a quota-alloc:unknown or gemini-fresh-evil rule is invalid crew-dispatch"
}

agy_gemini_bucket() {  # remaining percentUsed
  jq -cn --arg rem "$1" --arg used "$2" '{
    provider: "agy",
    state: {status: "fresh", stale: false},
    windows: [
      {id: "gemini_5h", kind: "five_hour",
       percentRemaining: ($rem | tonumber), percentUsed: ($used | tonumber)},
      {id: "gemini_weekly", kind: "weekly",
       percentRemaining: ($rem | tonumber), percentUsed: ($used | tonumber)}
    ],
    quotaSemantics: {status: "known", effectiveAvailability: [{
      scope: "gemini", status: "known",
      effectivePercentRemaining: ($rem | tonumber),
      boundedBy: ["gemini_5h", "gemini_weekly"],
      limitingWindowIds: ["gemini_5h", "gemini_weekly"],
      selection: {spendPriority: (($rem | tonumber) / 100)},
      runway: {status: "unknown",
        unmeasurableWindowIds: ["gemini_5h", "gemini_weekly"]}
    }]}
  }'
}

test_untouched_gemini_bucket_is_fresh() {
  local home out rc=0
  home="$TMP_ROOT/agy-untriggered/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/agy-untriggered/full.json" \
    "$(agy_gemini_bucket 100 0)" \
    "$(provider claude 40 "" all_models through_reset 2030-01-06T00:00:00Z)" \
    "$(provider codex 49 "" all_models through_reset 2030-01-06T00:00:00Z)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/agy-untriggered/full.json") || rc=$?
  expect_code 0 "$rc" "untouched Gemini bucket: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=switch from=claude:opus to=agy:gemini-4-neon-high" \
    "an untouched full Gemini bucket with no resetsAt still switches"
  assert_not_contains "$out" "why=unparsable-reset" \
    "an untouched full Gemini bucket is not unparsable-reset"
  rc=0
  write_snap "$TMP_ROOT/agy-untriggered/used.json" \
    "$(agy_gemini_bucket 99 1)" \
    "$(provider claude 40 "" all_models through_reset 2030-01-06T00:00:00Z)" \
    "$(provider codex 49 "" all_models through_reset 2030-01-06T00:00:00Z)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/agy-untriggered/used.json") || rc=$?
  expect_code 0 "$rc" "Gemini bucket 1 percent used: $out"
  assert_contains "$out" "why=unparsable-reset" \
    "a Gemini window with 1 percent used and no resetsAt stays unparsable-reset"
  assert_not_contains "$out" "action=switch" \
    "a used Gemini window with no resetsAt never switches"
  rc=0
  write_snap "$TMP_ROOT/agy-untriggered/used150.json" \
    "$(agy_gemini_bucket 100 150)" \
    "$(provider claude 40 "" all_models through_reset 2030-01-06T00:00:00Z)" \
    "$(provider codex 49 "" all_models through_reset 2030-01-06T00:00:00Z)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/agy-untriggered/used150.json") || rc=$?
  expect_code 0 "$rc" "Gemini bucket percentUsed 150: $out"
  assert_contains "$out" "why=unparsable-reset" \
    "a Gemini window with percentUsed 150 and no resetsAt stays unparsable-reset"
  assert_not_contains "$out" "action=switch" \
    "percentUsed 150 with no resetsAt never switches"
  rc=0
  write_snap "$TMP_ROOT/agy-untriggered/used-neg.json" \
    "$(agy_gemini_bucket 100 -5)" \
    "$(provider claude 40 "" all_models through_reset 2030-01-06T00:00:00Z)" \
    "$(provider codex 49 "" all_models through_reset 2030-01-06T00:00:00Z)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/agy-untriggered/used-neg.json") || rc=$?
  expect_code 0 "$rc" "Gemini bucket percentUsed -5: $out"
  assert_contains "$out" "why=unparsable-reset" \
    "a Gemini window with percentUsed -5 and no resetsAt stays unparsable-reset"
  assert_not_contains "$out" "action=switch" \
    "percentUsed -5 with no resetsAt never switches"
  rc=0
  write_snap "$TMP_ROOT/agy-untriggered/claude.json" \
    "$(jq -cn '{
      provider: "claude",
      state: {status: "fresh", stale: false},
      windows: [{id: "five_hour", kind: "five_hour",
        percentRemaining: 100, percentUsed: 0}],
      quotaSemantics: {status: "known", effectiveAvailability: [{
        scope: "all_models", status: "known",
        effectivePercentRemaining: 100,
        boundedBy: ["five_hour"],
        limitingWindowIds: ["five_hour"],
        selection: {spendPriority: 1},
        runway: {status: "through_reset"}
      }]}
    }')" \
    "$(agy_all_models_and_claude_gpt 95 0)" \
    "$(provider codex 49 "" all_models through_reset 2030-01-06T00:00:00Z)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/agy-untriggered/claude.json") || rc=$?
  expect_code 0 "$rc" "untouched Claude bucket: $out"
  assert_contains "$out" "action=stay" "a full Claude bucket with no resetsAt stays"
  assert_not_contains "$out" "scenario=gemini-fresh" \
    "a full Claude bucket with no resetsAt is not gemini-fresh"
  assert_not_contains "$out" "action=switch" \
    "a full Claude bucket with no resetsAt never switches"
  pass "an untouched full Gemini bucket is fresh; used Gemini and full Claude stay"
}

fm_test_run \
  test_absent_config_prints_nothing \
  test_gemini_fresh_stay_when_already_there \
  test_gemini_fresh_switch_from_claude_captain \
  test_claude_out_on_fresh_zero \
  test_stale_cursor_stays \
  test_keychain_prompt_stays \
  test_untagged_codex_is_not_client \
  test_client_tagged_seat_not_for_other_work \
  test_client_non_codex_seats_stay \
  test_hysteresis_no_flip_flop \
  test_dwell_not_elapsed_stays \
  test_omitted_setup_since_epoch_prints_lines \
  test_reset_soon_prefers_stay \
  test_claude_out_switches_captain_only_from_claude \
  test_missing_codex_row_worker_stays \
  test_unknown_current_never_switches \
  test_unparsable_reset_does_not_switch \
  test_fractional_and_offset_reset_stay \
  test_fm_now_leading_zeros_rejected \
  test_live_read_is_refresh_free \
  test_live_read_keeps_json_when_quota_axi_exits_1 \
  test_agy_all_models_without_gemini_scope_does_not_switch \
  test_unparsable_reset_unknown_or_non_string \
  test_missing_json_state_stays \
  test_quota_semantics_partial_stays \
  test_live_read_closes_stdin \
  test_unknown_scenario_is_named \
  test_malformed_snapshot_prints_the_normal_seat_set \
  test_client_seat_without_harness_blocks \
  test_exhausted_all_models_with_model_headroom_stays \
  test_non_object_provider_state_stays \
  test_snapshot_age_old_stays_fresh_switches \
  test_empty_use_stays_no_target \
  test_malformed_use_prints_no_seat_lines \
  test_toon_snapshot_matches_json_gemini_fresh_switch \
  test_toon_snapshot_keeps_resets_at \
  test_toon_attention_stale_or_keychain_stays \
  test_toon_old_generated_at_stays \
  test_future_generated_at_stays \
  test_client_codex_blocks_opencode_target \
  test_personal_never_moves_onto_client_harness \
  test_malformed_state_and_attention_kind_stays \
  test_truncated_toon_attention_stays \
  test_zero_read_secs_falls_back \
  test_newline_in_seat_model_fails_config \
  test_quota_alloc_id_is_exact \
  test_already_on_target_not_client_seat \
  test_exhausted_now_still_switches_on_claude_out \
  test_non_array_attention_stays_unknown \
  test_cursor_pool_floor_pair \
  test_printed_token_allowlist \
  test_non_digit_read_secs_falls_back \
  test_pi_codex_native_blocked_by_client_codex \
  test_dispatch_dash_and_client_harness_case \
  test_toon_bad_percent_or_second_attention_stays \
  test_client_pi_harness_blocks_pi_codex_native \
  test_client_pi_codex_native_blocks_codex \
  test_trailing_newline_tokens_fail \
  test_unrelated_bracket_model_does_not_break \
  test_unparsable_crew_dispatch_exits_2 \
  test_toon_extra_rows_stay \
  test_merge_review_and_failover_parse \
  test_project_flag_is_unknown_option \
  test_unrelated_notsetup_and_stale_still_switch \
  test_renderer_toon_and_live_json_fixtures \
  test_omp_prefix_blocks_both_ways \
  test_two_doc_configs_exit_2 \
  test_merge_review_every_seat_and_crlf \
  test_client_harness_dash_exits_2 \
  test_gemini_client_blocks_agy \
  test_non_object_attention_entry_stays_unknown \
  test_dangling_symlink_quota_alloc_exits_2 \
  test_nel_failover_line_exits_2 \
  test_selected_and_seat_bracket_models \
  test_fm_now_zero_and_non_digit \
  test_toon_percent_bounds_and_extra_attention_row \
  test_omp_unresolved_lane_blocks \
  test_nested_agy_attention_without_provider_stays \
  test_notsetup_agy_and_claude_do_not_classify \
  test_toon_attention_bad_identity_stays \
  test_merge_review_harness_brackets_exit_2 \
  test_toon_missing_or_mismatched_exhaustion_stays \
  test_toon_modelpools_section_switches_and_malformed_stays \
  test_codex_family_client_lane_is_transitive \
  test_unresolved_pi_lane_blocks \
  test_unknown_client_harness_blocks \
  test_gemini_pct_uses_minimum_applicable \
  test_needed_provider_attention_kinds_stay \
  test_json_missing_resets_at_stays \
  test_non_boolean_notsetup_stays_malformed \
  test_every_applicable_reset_is_judged \
  test_unattributed_attention_stays \
  test_passed_reset_stays \
  test_exhausted_gemini_is_not_fresh \
  test_window_bound_resets_are_judged \
  test_unresolved_personal_target_blocks_when_client_exists \
  test_noncanonical_attention_provider_stays \
  test_toon_attention_only_provider \
  test_nonlimiting_boundedby_is_not_reset_soon \
  test_quota_alloc_unknown_rule_exits_2 \
  test_untouched_gemini_bucket_is_fresh
