#!/usr/bin/env bash
# fm-quota-alloc.sh - recommend-only quota setup classifier.
#
# Usage: FM_HOME=<home> fm-quota-alloc.sh recommend [--snapshot FILE]
#
# Opt-in. Absent config/quota-alloc.json prints nothing and exits 0, the same
# silence as an unconfigured usage-warner check. Present config is the only
# thing that turns the command on. This command never writes state, never
# launches or relaunches, and never calls handoff or failover.
#
# Recommend reads one quota-axi snapshot and prints one line per seat:
#   seat=… scenario=… action=stay|switch from=… to=… why=… stale=…
# `from` is the seat's current harness:model in config/quota-alloc.json.
# `to` is the harness:model that scenario wants. Worker `to` values come from
# this home's config/crew-dispatch.json rules whose why equals quota-alloc:<id>
# or that prefix plus a non-identifier delimiter, else the first-worked-case
# constants in the scenario table. Worker lookup runs only for gemini-fresh
# and claude-out. A quota-alloc:* why whose scenario is not one of those two
# is invalid config and exits 2 before the live read. Recommend does not
# read a primary home's crew-dispatch.json. Copying quota-alloc:* rules into
# the live file is an operator opt-in that changes dispatch. Recommend may
# print every
# config/merge-review seat= value and the first
# config/supervisor-failover-candidates line. It never edits those files.
# A non-object crew-dispatch rule is invalid config and exits 2.
#
# Snapshot. --snapshot FILE is a captured quota-axi default TOON or --json
# document, a regular file, not a symlink. With the flag omitted, one live
# read is quota-axi --json --no-credential-refresh, bounded by
# FM_QUOTA_ALLOC_READ_SECS (default 60; empty, any non-digit, or
# 0/leading-zero falls back to 60). This script never passes
# --allow-keychain-prompt. A non-zero quota-axi exit still classifies
# stdout. Classification uses that snapshot as quota-axi emitted it. It
# does not run fm_quota_toon_to_json, which drops spendPriority,
# confidence, limitedBy, and resetsAt.
#
# Scenario table, first worked case:
#   gemini-fresh  AGY gemini remaining, the minimum over applicable rows,
#                 >= switchBackPercent on a fresh row. An applicable row
#                 whose runway is exhausted_now counts as 0, known or
#                 unknown. Does not fall back to all_models. Captains on
#                 agy:gemini-4-neon-high. Workers on Codex gpt-6.2-sol, then
#                 Droid. Helper on Droid glm-5.3-flash. Droid is crew and
#                 scout only.
#   claude-out    Every Claude row's all_models remaining is 0 or
#                 exhausted_now on fresh data, and gemini-fresh did not match.
#                 Captains leave Claude only for AGY when Gemini remaining is
#                 above switchAwayPercent. Otherwise stay why=no-headroom-target.
#                 A claude-out switch is only for a seat currently on Claude.
# gemini-fresh wins when both could apply.
#
# Unknown never authorizes a switch. action=stay when any of these hold:
#   a needed provider is known only when .state.status is exactly "fresh" and
#   .state.stale is exactly false, .state is missing on a JSON provider row,
#   quotaSemantics.status is partial, attention is present and not an array,
#   a non-object attention entry, any attention entry on a needed provider
#   (why=attention, or why=stale|headroom_unknown|auth_required when the
#   kind is one of those), an attention entry with no provider or whose
#   provider is not a canonical lowercase provider id from the snapshot
#   (on TOON input, an attention provider matching
#   ^[a-z0-9]+(-[a-z0-9]+)*$ is a known id, so it only stays when that
#   provider is needed),
#   detail contains keychain_prompt_required, a needed provider row is
#   missing,
#   the snapshot is malformed, a notSetUp field is present and not a
#   boolean, dwell has not elapsed, setupSinceEpoch is omitted
#   (why=dwell-unknown), remaining sits between switch-away and switch-back,
#   any applicable known row's reset is at or before now plus
#   resetStaySeconds (this bound applies to every switch; exhausted_now
#   skips a future reset-soon stay but a passed reset still stays), from
#   is "-", any
#   applicable known row has no collectible reset or any collected reset
#   is unparsable (including absent, null, the string unknown, a
#   non-string, or a named window id with no matching window) unless that
#   row's runway is exhausted_now, scenario is unknown (why=unknown-scenario), or
#   claude-out has no AGY Gemini-scoped headroom above switchAwayPercent.
#   Collectible resets for unparsable-reset are the row resetsAt,
#   runway.resetsAt, and windows[].resetsAt for each window id in
#   boundedBy, limitingWindowIds, or runway.limitingWindowId.
#   On an AGY Gemini row, a named window with no resetsAt and zero use
#   (percentRemaining 100 and percentUsed absent, null, or 0) is skipped,
#   not unparsable. The per-window skip matches quota-axi
#   computeEffectiveRunway, and treating an all-windows-untouched full row
#   as fresh when quota-axi reports runway unknown is a deliberate
#   divergence. Every other missing or unparsable
#   reset still stays, including a Gemini window with use greater than 0
#   and no resetsAt, and every non-Gemini provider.
#   reset-soon and hold_gemini use only row resetsAt, runway.resetsAt, and
#   windows named in limitingWindowIds or runway.limitingWindowId.
#   Unnamed windows are not a fallback.
#   generatedAt missing, unparsable, older
#   than maxSnapshotAgeSeconds (default 900), or more than 60 seconds ahead
#   of now stays why=stale-snapshot. A wanted target of "-" stays
#   why=no-target. A target provider with any applicable known row at 0
#   percent or exhausted_now, or below the Cursor pool floor, stays
#   why=exhausted-target. A switch target needs at least one known applicable
#   row above 0 percent.
# Freshness, Gemini/Claude classification, and attention are judged only on
# providers that matter for the scenario and the seat targets: agy, claude,
# and each target's provider. Rows with notSetUp exactly true count as
# absent. A needed provider that is absent still stays via missing-provider.
# TOON input still synthesizes state.status=fresh. TOON staleness comes
# only from attention rows. TOON generatedAt is taken from the preamble.
# Section headers and declared row counts are parsed as
# fm_quota_toon_to_json in bin/fm-quota-axi-lib.sh does, including a required
# exhaustion header, an optional modelPools block that is validated and
# skipped, and an optional help[N] tail. Rows beyond a declared
# count, a missing required section, a TOON percent outside 0-100 or
# non-numeric, or a second attention section, are unknown, so stay.
# Non-numeric spendPriority becomes null.
#
# Printed lines match the fixed key sequence
# seat= scenario= action= from= to= why= stale= or warn seat= why=.
#
# Tokens. Seat keys, harness, model, merge-review seat value, first
# supervisor-failover-candidates line, and selected quota-alloc:*
# crew-dispatch harness and model match ^[A-Za-z0-9._:/@+[\]-]+\z.
# Model tokens may include [ and ]. Harness tokens may not. Harness "-" is
# invalid config. Otherwise exit 2 with no output.
#
# Client seats. The seats map is the only client tag. A kind=client captain,
# worker, or helper never gets a switch recommendation. Personal captain,
# worker, and helper never switch onto a client seat's harness or account.
# A personal target is blocked when its harness equals the client's literal
# harness, or when both sides share one account id: quota_lane if non-empty,
# else codex-home when provider_of is codex, else provider_of. provider_of
# matches fm_quota_provider_for_harness in bin/fm-quota-axi-lib.sh, and maps
# gemini to agy because that function does not. quota_lane is
# FM_QUOTA_ROW_JQ's. A kind=client seat needs a resolvable harness and lane:
# the harness field, else a map key that is a harness name. A client omp
# seat needs openai-codex/* or claude-bridge/*. A client pi or pi-signed
# seat needs a model with a "/" lane prefix. A client harness outside
# agy|claude|codex|droid|cursor|muse|opencode|grok|kimi|pi|pi-signed|omp|gemini
# is unresolved. Without a resolvable harness or lane, recommend prints
# warn seat=… why=client-seat-no-harness and treats that seat as matching
# every target. When any client seat exists, a personal target that fails
# that same resolvable-lane rule stays why=client-seat.
# The command never infers client status from paths, pane text, or /status.
#
# Config schema is owned by docs/configuration.md "Quota allocation".
# This header owns flags, the live read, the printed line, the classifier,
# the quota-alloc:* opt-in contract, and the token and harness "-" rules.
#
# Test seam: FM_TEST_SEAM=1 with FM_NOW fixes the clock (bin/fm-clock-lib.sh).
# FM_NOW must be a canonical non-negative integer with no leading zeros.
#
# Exit status: 0 on recommend, including silence; 2 for usage or invalid
# config, including a quota-alloc:* crew-dispatch why whose scenario is not
# gemini-fresh or claude-out; 1 for any other failure.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
ALLOC_CONF="$CONFIG/quota-alloc.json"
READ_SECS=${FM_QUOTA_ALLOC_READ_SECS:-60}
case "$READ_SECS" in
  *[!0-9]*|''|0*) READ_SECS=60 ;;
esac

# shellcheck source=bin/fm-clock-lib.sh
. "$SCRIPT_DIR/fm-clock-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"

die() { printf 'fm-quota-alloc: %s\n' "$1" >&2; exit "${2:-2}"; }
usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"
}

# Decode quota-axi default TOON on stdin, keeping spendPriority, limitedBy,
# and resetsAt on each availability row. Section walking matches
# fm_quota_toon_to_json. That helper is not used because it drops those fields.
alloc_toon_keep_fields() {
  jq -Rse '
    def valid_preamble:
      ((length == 2) and
       (.[0] | test("^bin: (quota-axi|.*/quota-axi)$")) and
       (.[1] | test("^generatedAt: .+$"))) or
      ((length == 3) and
       (.[0] | test("^bin: (quota-axi|.*/quota-axi)$")) and
       (.[1] | test("^description: .+$")) and
       (.[2] | test("^generatedAt: .+$")));
    def valid_zero_head:
      (length == 0) or valid_preamble;
    def valid_help_tail:
      if length == 0 then true
      else
        (.[0] | capture("^help\\[(?<count>[0-9]+)\\]:$").count | tonumber) as $count |
        (.[1:] | length) == $count and all(.[1:][]; startswith("  "))
      end;
    def decoded_fields:
      def parse($remaining; $fields):
        if $remaining == "" then $fields
        elif ($remaining | startswith("\"")) then
          ($remaining | capture("^(?<field>\"(?:\\\\.|[^\"])*\")(?<rest>,.*|)$")) as $match |
          ($match.field | fromjson) as $field |
          if $match.rest == "," then $fields + [$field, ""]
          else parse(($match.rest | sub("^,"; "")); $fields + [$field])
          end
        else
          ($remaining | capture("^(?<field>[^,\"]*)(?<rest>,.*|)$")) as $match |
          if $match.rest == "," then $fields + [$match.field, ""]
          else parse(($match.rest | sub("^,"; "")); $fields + [$match.field])
          end
        end;
      parse(.; []);
    def decoded_row: sub("^  "; "") | decoded_fields;
    def valid_rows($field_count):
      all(.[];
        startswith("  ") and
        ((decoded_row | length) == $field_count) and
        all(decoded_row[]; length > 0)
      );
    def key_col($k): if $k == 1 then "accountKey," else "" end;
    def keyed_row($k): if $k == 1 then {provider: .[0], accountKey: .[1]} else {provider: .[0]} end;
    def pct($v):
      (try ($v | tonumber) catch error("non-numeric percent")) as $n |
      if ($n < 0 or $n > 100) then error("percent out of range") else $n end;
    def spend($v): try ($v | tonumber) catch null;
    def gen_at($head):
      ($head | map(select(startswith("generatedAt: "))) | first // "") as $genline |
      $genline | sub("^generatedAt: "; "") |
        if startswith("\"") then (try fromjson catch .) else . end;
    def exhaustion_count($k):
      if . == "exhaustion[0]:" or . == "exhaustion: []" then 0
      else
        capture("^exhaustion\\[(?<count>[1-9][0-9]*)\\]\\{provider," + key_col($k) + "scope,usableRunwaySeconds,projectedExhaustedAt,limitingWindowId\\}:$").count |
        tonumber
      end;
    def attention_count($k):
      if . == "attention[0]:" or . == "attention: []" then 0
      else
        capture("^attention\\[(?<count>[1-9][0-9]*)\\]\\{provider," + key_col($k) + "scope,kind,detail,remedy\\}:$").count |
        tonumber
      end;
    def model_pools_count($k):
      if . == "modelPools[0]:" or . == "modelPools: []" then 0
      else
        capture("^modelPools\\[(?<count>[1-9][0-9]*)\\]\\{provider," + key_col($k) + "scope,models,observed\\}:$").count |
        tonumber
      end;
    def model_pools_header($k):
      . == "modelPools[0]:" or . == "modelPools: []" or
      test("^modelPools\\[[1-9][0-9]*\\]\\{provider," + key_col($k) + "scope,models,observed\\}:$");
    # A zero-row envelope derives $k from its attention header, which follows
    # modelPools, so the zero-row skip probes either column shape and then
    # validates the rows against the shape its own header declares.
    def model_pools_header_any:
      . == "modelPools[0]:" or . == "modelPools: []" or
      test("^modelPools\\[[1-9][0-9]*\\]\\{provider,(accountKey,)?scope,models,observed\\}:$");
    def attention_entries($k):
      map(decoded_row | keyed_row($k) + {
        scope: .[1 + $k], kind: .[2 + $k], detail: .[3 + $k], remedy: .[4 + $k]
      });
    def valid_attention_entries:
      type == "array" and
      all(.[];
        type == "object" and
        (.provider | type) == "string" and
        (.provider | test("^[a-z0-9]+(-[a-z0-9]+)*$")) and
        ((has("accountKey") | not) or
         ((.accountKey | type) == "string" and (.accountKey | length) > 0 and ((.accountKey | test("\\s")) | not))) and
        (.scope | type) == "string" and
        (.scope | length) > 0 and
        ((.scope | test("^\\s|\\s$")) | not) and
        (.kind | type) == "string" and (.kind | length) > 0 and
        (.detail | type) == "string" and (.detail | length) > 0 and
        (.remedy | type) == "string" and (.remedy | length) > 0
      );
    def snapshot($generatedAt; $k; $rows; $attention):
      if ($attention | valid_attention_entries | not) then error("invalid attention identities")
      else
      {
        generatedAt: $generatedAt,
        schemaVersion: (if $k == 1 then 6 else 5 end),
        attention: $attention,
        providers: ($rows | group_by([.provider, .accountKey]) | map(
          (.[0] | {provider} + (if has("accountKey") then {accountKey} else {} end)) + {
            state: {status: "fresh", stale: false},
            quotaSemantics: {
              status: "known",
              effectiveAvailability: [.[] | {
                scope, status: "known",
                effectivePercentRemaining,
                selection: {spendPriority},
                runway: {status: .runway, resetsAt: .resetsAt},
                limitedBy, resetsAt, confidence
              }]
            }
          }
        ))
      }
      end;
    (split("\n") | map(select(length > 0))) as $lines |
    ($lines | map(. == "quota[0]:" or . == "quota: []") | index(true)) as $zero_index |
    if $zero_index != null then
      ($lines[:$zero_index]) as $head |
      if ($head | valid_zero_head) then
        ($lines[($zero_index + 1):]) as $tail |
        ((($tail[0] // "") as $pools_header |
          if ($pools_header | model_pools_header_any) then
            (if ($pools_header | contains("{provider,accountKey,")) then 1 else 0 end) as $pk |
            ($pools_header | model_pools_count($pk)) as $pcount |
            ($tail[1:(1 + $pcount)]) as $pools_rows |
            if ($pools_rows | length) == $pcount and ($pools_rows | valid_rows(4 + $pk)) then
              $tail[(1 + $pcount):]
            else error("invalid zero-row modelPools section")
            end
          else $tail end)) as $tail |
        if ($tail | length) >= 2 and
             ($tail[0] == "exhaustion[0]:" or $tail[0] == "exhaustion: []") then
          if ($tail[1] == "attention[0]:" or $tail[1] == "attention: []") and
             ($tail[2:] | valid_help_tail) then
            {generatedAt: gen_at($head), schemaVersion: 5, providers: [], attention: []}
          elif ($tail[1] | test("^attention\\[[1-9][0-9]*\\]\\{provider,(accountKey,)?scope,kind,detail,remedy\\}:$")) then
            (if ($tail[1] | contains("{provider,accountKey,")) then 1 else 0 end) as $k |
            ($tail[1] | attention_count($k)) as $attention_count |
            ($tail[2:(2 + $attention_count)]) as $attention_rows |
            if ($attention_rows | length) == $attention_count and
               ($attention_rows | valid_rows(5 + $k)) and
               ($tail[(2 + $attention_count):] | valid_help_tail) then
              snapshot(gen_at($head); $k; []; ($attention_rows | attention_entries($k)))
            else error("invalid zero-row attention section")
            end
          elif ($tail[1] | startswith("attention: ")) then
            ($tail[1] | sub("^attention: "; "") | fromjson) as $entries |
            if ($entries | type) == "array" and ($tail[2:] | valid_help_tail) then
              snapshot(gen_at($head); 0; []; $entries)
            else error("invalid zero-row attention array")
            end
          else error("invalid zero-row attention section")
          end
        else error("invalid zero-row quota sections")
        end
      else error("invalid zero-row quota header")
      end
    else
      ($lines | map(test("^quota\\[[1-9][0-9]*\\]\\{provider,(accountKey,)?scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt\\}:$")) | index(true)) as $quota_index |
      if $quota_index == null then error("missing quota section")
      else
        (if ($lines[$quota_index] | contains("{provider,accountKey,")) then 1 else 0 end) as $k |
        ($lines[:$quota_index]) as $head |
        ($lines[$quota_index] | capture("^quota\\[(?<count>[1-9][0-9]*)\\]").count | tonumber) as $quota_count |
        ($lines[($quota_index + 1):($quota_index + 1 + $quota_count)]) as $quota_lines |
        ($quota_index + 1 + $quota_count) as $pools_index |
        ((($lines[$pools_index] // "") as $pools_header |
          if ($pools_header | model_pools_header($k)) then
            ($pools_header | model_pools_count($k)) as $pcount |
            {count: $pcount,
             rows: $lines[($pools_index + 1):($pools_index + 1 + $pcount)],
             next: ($pools_index + 1 + $pcount)}
          else {count: 0, rows: [], next: $pools_index} end)) as $pools |
        ($pools.next) as $exhaustion_index |
        ($lines[$exhaustion_index] | exhaustion_count($k)) as $exhaustion_count |
        ($lines[($exhaustion_index + 1):($exhaustion_index + 1 + $exhaustion_count)]) as $exhaustion_rows |
        ($exhaustion_index + 1 + $exhaustion_count) as $attention_index |
        ($lines[$attention_index] | attention_count($k)) as $attention_count |
        ($lines[($attention_index + 1):($attention_index + 1 + $attention_count)]) as $attention_rows |
        ($lines[($attention_index + 1 + $attention_count):]) as $tail |
        if (($head | valid_preamble) | not) or
           ($quota_lines | length) != $quota_count or
           (($quota_lines | valid_rows(8 + $k)) | not) or
           ($pools.rows | length) != $pools.count or
           (($pools.rows | valid_rows(4 + $k)) | not) or
           ($exhaustion_rows | length) != $exhaustion_count or
           (($exhaustion_rows | valid_rows(5 + $k)) | not) or
           ($attention_rows | length) != $attention_count or
           (($attention_rows | valid_rows(5 + $k)) | not) or
           (($tail | valid_help_tail) | not) then
          error("invalid quota-axi TOON envelope")
        else
          snapshot(gen_at($head); $k;
            ($quota_lines | map(decoded_row | keyed_row($k) + {
              scope: .[1 + $k],
              effectivePercentRemaining: pct(.[2 + $k]),
              spendPriority: spend(.[3 + $k]),
              runway: .[4 + $k],
              confidence: .[5 + $k],
              limitedBy: .[6 + $k],
              resetsAt: .[7 + $k]
            }));
            ($attention_rows | attention_entries($k)))
        end
      end
    end
  ' 2>/dev/null
}

# shellcheck disable=SC2016
ALLOC_CLASSIFY_JQ="$FM_QUOTA_ROW_JQ"'
  $cfgfile[0] as $cfg | $snapfile[0] as $snap | $dispatchfile[0] as $dispatch |
  def pair($h; $m):
    if ($h // "") == "" then "-"
    elif ($m // "") == "" then $h
    else "\($h):\($m)" end;
  def seat_pair($name):
    ($cfg.seats[$name] // {}) as $s |
    pair($s.harness; $s.model);
  def cfg_num($k):
    $cfg[$k] | numbers // null;
  def epoch($s):
    if ($s | type) != "string" or $s == "" or $s == "unknown" then null
    else
      ($s | sub("\\.[0-9]+"; "")) as $n |
      try (
        if ($n | test("Z$")) then
          ($n | fromdateiso8601)
        elif ($n | test("[+-][0-9]{2}:[0-9]{2}$")) then
          ($n | capture("^(?<t>.*)(?<sign>[+-])(?<hh>[0-9]{2}):(?<mm>[0-9]{2})$")) as $c |
          ((($c.t + "Z") | fromdateiso8601)
            - ((if $c.sign == "+" then 1 else -1 end)
               * ((($c.hh | tonumber) * 3600) + (($c.mm | tonumber) * 60))))
        elif ($n | test("[+-][0-9]{4}$")) then
          ($n | capture("^(?<t>.*)(?<sign>[+-])(?<hh>[0-9]{2})(?<mm>[0-9]{2})$")) as $c |
          ((($c.t + "Z") | fromdateiso8601)
            - ((if $c.sign == "+" then 1 else -1 end)
               * ((($c.hh | tonumber) * 3600) + (($c.mm | tonumber) * 60))))
        else null end
      ) catch null
    end;
  def att_kind:
    ((.kind // "") | tostring | ascii_downcase | gsub("^\\s+|\\s+$"; ""));
  def att_list($a):
    if ($a | type) == "array" then $a[] else empty end;
  def att_entries:
    [att_list($snap.attention),
     ($snap.providers[]? | . as $p |
       att_list($p.attention) |
       if type == "object" then . + {provider: (.provider // $p.provider)} else . end)];
  def attention_bad($obj):
    ($obj | has("attention")) and (($obj.attention | type) != "array");
  def set_up_row($p):
    $p != null and ($p.notSetUp == true | not);
  def agy_row:
    quota_row($snap; "agy"; "") as $p |
    if set_up_row($p) then $p else null end;
  def attach_windows($p):
    . + {windows: ($p.windows // [])};
  def gemini_rows:
    agy_row as $p |
    if $p == null then []
    else [quota_applicable($p; "gemini-4-neon-high")[] | attach_windows($p)]
    end;
  def gemini_pct:
    ([gemini_rows[] |
      if ((.runway.status // "") == "exhausted_now") then 0
      elif .status == "known" then (.effectivePercentRemaining | numbers)
      else empty end]) as $n |
    if ($n | length) == 0 then null else ($n | min) end;
  def claude_rows:
    [$snap.providers[]? | select(.provider == "claude" and set_up_row(.))];
  def claude_avail:
    [claude_rows[] | . as $p | quota_applicable($p; "default")[] | attach_windows($p)];
  def claude_out:
    (claude_rows | length) > 0 and
    all(claude_rows[];
      quota_applicable(.; "default") as $rows |
      ($rows | length) > 0 and
      all($rows[];
        .status == "known" and
        (.runway.status == "exhausted_now" or
         ((.effectivePercentRemaining | type) == "number" and .effectivePercentRemaining == 0))));
  def rule_matches($why; $id):
    ($why | tostring) as $w |
    ("quota-alloc:" + $id) as $p |
    ($w == $p) or
    (($w | startswith($p)) and
      (($w[($p | length):(($p | length) + 1)] | test("[^A-Za-z0-9_-]"))));
  def worker_for($id):
    if $id == "gemini-fresh" or $id == "claude-out" then
      ([($dispatch.rules // [])[] |
        select(rule_matches(.why // ""; $id))] | first) as $rule |
      if $rule == null then "codex:gpt-6.2-sol"
      elif ($rule.use | type) != "array" then error("malformed quota-alloc use")
      else
        ($rule.use[0]) as $p |
        if $p == null then "-"
        elif ($p | type) != "object" then error("malformed quota-alloc use")
        else pair($p.harness; $p.model)
        end
      end
    else "-" end;
  def helper_for($id):
    if $id == "gemini-fresh" or $id == "claude-out" then "droid:glm-5.3-flash" else "-" end;
  def captain_for($id):
    if $id == "gemini-fresh" then "agy:gemini-4-neon-high"
    elif $id == "claude-out" then
      if (gemini_pct != null and gemini_pct > (cfg_num("switchAwayPercent") // 0)) then
        "agy:gemini-4-neon-high"
      else "-" end
    else seat_pair("captain") end;
  def seat_client_blocks($seat):
    (($cfg.seats[$seat] // {}).kind // "") == "client";
  def known_harness($h):
    ($h | type) == "string" and $h != "" and
    ($h | test("^(agy|claude|codex|droid|cursor|muse|opencode|grok|kimi|pi|pi-signed|omp|gemini)$"));
  def want_parts($want):
    ($want | split(":")) as $parts |
    {h: ($parts[0] // ""), m: (($parts[1:] | join(":")) // "")};
  def provider_of($want):
    want_parts($want) as $w |
    if $w.h == "omp" then
      if ($w.m | startswith("openai-codex/")) then "codex"
      elif ($w.m | startswith("claude-bridge/")) then "claude"
      else $w.h end
    elif $w.h == "muse" then "meta"
    elif $w.h == "opencode" then "codex"
    elif $w.h == "pi" or $w.h == "pi-signed" then "pi"
    elif $w.h == "gemini" then "agy"
    else $w.h end;
  def client_lane_ok($want):
    want_parts($want) as $w |
    if $w.h == "" or $w.h == "-" then false
    elif known_harness($w.h) | not then false
    elif $w.h == "omp" then
      ($w.m | startswith("openai-codex/")) or ($w.m | startswith("claude-bridge/"))
    elif $w.h == "pi" or $w.h == "pi-signed" then
      ($w.m | contains("/"))
    else true end;
  def account_id($want):
    want_parts($want) as $w |
    quota_lane($w.h; $w.m) as $lane |
    if $lane != "" then $lane
    elif provider_of($want) == "codex" then "codex-home"
    else provider_of($want) end;
  def needed_providers:
    (["agy", "claude"] +
     [provider_of(captain_for("gemini-fresh")),
      provider_of(captain_for("claude-out")),
      provider_of(worker_for("gemini-fresh")),
      provider_of(worker_for("claude-out")),
      provider_of(helper_for("gemini-fresh")),
      provider_of(helper_for("claude-out"))]
     | map(select(. != null and . != "" and . != "-")) | unique);
  def provider_needed:
    needed_providers as $need |
    (.notSetUp == true | not) and ((.provider as $p | ($need | index($p))) != null);
  def relevant_providers:
    [$snap.providers[]? | select(provider_needed)];
  def snap_provider_ids:
    (
      [$snap.providers[]? | .provider | select(type == "string" and . != "")]
      +
      (if ($from_toon // false) then
        [att_entries[] | select(type == "object") |
          .provider |
          select(type == "string" and test("^[a-z0-9]+(-[a-z0-9]+)*$"))]
       else [] end)
    ) | unique;
  def relevant_attention:
    needed_providers as $need |
    snap_provider_ids as $ids |
    [att_entries[] |
      select(type == "object" and
        ((.provider | type) != "string" or .provider == "" or
         ((.provider as $p | ($ids | index($p)) == null)) or
         ((.provider as $p | ($need | index($p))) != null)))];
  def notsetup_typed:
    all($snap.providers[]?;
      (has("notSetUp") | not) or ((.notSetUp | type) == "boolean"));
  def why_unknown:
    (relevant_attention | map(select((.detail // "") | tostring | test("keychain_prompt_required"))) | first) as $kc |
    (relevant_attention | map(select(att_kind == "auth_required")) | first) as $ar |
    (relevant_attention | map(select(att_kind == "headroom_unknown")) | first) as $hu |
    (relevant_attention | map(select(att_kind == "stale")) | first) as $st |
    if (notsetup_typed | not) then "malformed"
    elif (att_entries | any(type != "object")) then "unknown"
    elif $kc != null then "keychain_prompt_required"
    elif $ar != null then "auth_required"
    elif $hu != null then "headroom_unknown"
    elif $st != null then "stale"
    elif (relevant_attention | length) > 0 then "attention"
    elif any(relevant_providers[];
      ((.state | type) == "object") and
      ((.state.status == "fresh" and .state.stale == false) | not)) then "stale"
    else "unknown" end;
  def snapshot_unknown:
    ($snap.providers | type) != "array" or
    (notsetup_typed | not) or
    attention_bad($snap) or
    (att_entries | any(type != "object")) or
    any(relevant_providers[];
      (has("state") | not) or
      (.state | type) != "object" or
      .state.status != "fresh" or
      .state.stale != false or
      ((.quotaSemantics.status // "") == "partial") or
      attention_bad(.)) or
    (relevant_attention | length) > 0;
  def client_harness_of($ent):
    (($ent.value.harness // "") | if type == "string" then . else "" end) as $h |
    if $h != "" then $h
    elif known_harness($ent.key) then $ent.key
    else "" end;
  def client_want($ent):
    client_harness_of($ent) as $h |
    (($ent.value.model // "") | if type == "string" then . else "" end) as $m |
    if $h == "" then "" else pair($h; $m) end;
  def has_client_seat:
    any($cfg.seats | to_entries[]?; (.value.kind // "") == "client");
  def target_client_blocks($target):
    want_parts($target) as $t |
    ($t.h != "" and $t.h != "-") and
    (
      any($cfg.seats | to_entries[]?;
        ((.value.kind // "") == "client") and
        (client_want(.) as $cw |
          if $cw == "" or (client_lane_ok($cw) | not) then true
          else
            want_parts($cw) as $c |
            ($c.h == $t.h or account_id($cw) == account_id($target))
          end))
      or (has_client_seat and (client_lane_ok($target) | not))
    );
  def client_blocks($seat; $target):
    seat_client_blocks($seat) or target_client_blocks($target);
  def dwell_known:
    ($cfg | has("setupSinceEpoch")) and (($cfg.setupSinceEpoch | numbers // null) != null);
  def dwell_ok:
    dwell_known and
    ($now - ($cfg.setupSinceEpoch | numbers)) >= (cfg_num("minDwellSeconds") // 0);
  def reset_stay($reset; $runway):
    $reset != null and
    ($reset - $now) <= (cfg_num("resetStaySeconds") // 0) and
    ($runway != "exhausted_now" or ($reset - $now) <= 0);
  def known_limit_rows($sc):
    if $sc == "gemini-fresh" then [gemini_rows[] | select(.status == "known")]
    elif $sc == "claude-out" then [claude_avail[] | select(.status == "known")]
    else [] end;
  def window_ids($r; $bounded):
    [
      (if $bounded and (($r.boundedBy | type) == "array") then $r.boundedBy[] else empty end),
      (if ($r.limitingWindowIds | type) == "array" then $r.limitingWindowIds[] else empty end),
      (if (($r.runway | type) == "object") then $r.runway.limitingWindowId else empty end)
    ] | map(select(type == "string" and . != "")) | unique;
  def window_of($r; $id):
    [$r.windows[]? | select((.id // "") == $id)] | first;
  def window_reset($r; $id):
    window_of($r; $id) as $w |
    if $w == null then null
    elif ($w | has("resetsAt")) then $w.resetsAt
    else null end;
  def finite_pct($v):
    ($v | type) == "number" and $v >= 0 and $v <= 100;
  def resets_at_missing($w):
    $w != null and (
      ($w | has("resetsAt") | not) or
      ($w.resetsAt == null) or
      ($w.resetsAt == false) or
      ($w.resetsAt == "") or
      ($w.resetsAt == 0)
    );
  def is_zero_use($w):
    $w != null and
    finite_pct($w.percentRemaining) and $w.percentRemaining == 100 and
    (
      ($w | has("percentUsed") | not) or
      $w.percentUsed == null or
      (($w.percentUsed | type) == "number" and $w.percentUsed == 0)
    );
  def skip_untriggered($w):
    resets_at_missing($w) and is_zero_use($w);
  def collected_resets($r; $skip_gemini_untriggered):
    window_ids($r; true) as $ids |
    [
      (if ($r | has("resetsAt")) then $r.resetsAt else empty end),
      (if (($r.runway | type) == "object") and ($r.runway | has("resetsAt")) then
         $r.runway.resetsAt else empty end),
      ($ids[] as $id |
        window_of($r; $id) as $w |
        if $skip_gemini_untriggered and skip_untriggered($w) then empty
        else window_reset($r; $id) end)
    ];
  def gemini_untriggered_full($r):
    finite_pct($r.effectivePercentRemaining) and
    $r.effectivePercentRemaining == 100 and
    (window_ids($r; true) | length) > 0 and
    all(window_ids($r; true)[]; skip_untriggered(window_of($r; .)));
  def soon_resets($r):
    window_ids($r; false) as $ids |
    [
      (if ($r | has("resetsAt")) then $r.resetsAt else empty end),
      (if (($r.runway | type) == "object") and ($r.runway | has("resetsAt")) then
         $r.runway.resetsAt else empty end),
      ($ids[] as $id | window_reset($r; $id))
    ];
  def row_runway($r):
    $r.runway.status // "";
  def reset_unparsable($raw; $runway):
    if $runway == "exhausted_now" then false
    elif $raw == null then true
    elif ($raw | type) != "string" then true
    elif $raw == "" or $raw == "unknown" then true
    else epoch($raw) == null
    end;
  def any_reset_unparsable($sc):
    any(known_limit_rows($sc)[];
      ($sc == "gemini-fresh") as $gemini |
      collected_resets(.; $gemini) as $vals |
      row_runway(.) as $rw |
      if ($vals | length) == 0 then
        if $gemini and gemini_untriggered_full(.) then false
        else reset_unparsable(null; $rw) end
      else any($vals[]; reset_unparsable(.; $rw)) end);
  def any_reset_soon($sc):
    any(known_limit_rows($sc)[];
      row_runway(.) as $rw |
      any(soon_resets(.)[];
        reset_stay(epoch(if type == "string" then . else null end); $rw)));
  def usable_row($r; $model):
    $r != null and
    (($r.state | type) == "object") and
    ($r.state.stale != true) and
    (($r.state.status // "fresh") == "fresh") and
    (quota_applicable($r; $model) as $app |
      ($app | map(select(.status == "known"))) as $known |
      ($app | length) > 0 and
      ($known | length) > 0 and
      (any($app[]; (.runway.status // "") == "exhausted_now") | not) and
      (any($known[]; .effectivePercentRemaining == 0) | not) and
      (any($known[]; quota_below_pool_floor(.)) | not) and
      any($known[];
        (.effectivePercentRemaining | type) == "number" and
        .effectivePercentRemaining > 0));
  def target_provider_rows($want):
    provider_of($want) as $p |
    [$snap.providers[]? | select(.provider == $p and (.notSetUp == true | not))];
  def missing_target($want):
    ($want | split(":")) as $parts |
    ($parts[0] // "") as $h |
    if $h == "" or $h == "-" then false
    else (target_provider_rows($want) | length) == 0 end;
  def exhausted_target($want):
    ($want | split(":")) as $parts |
    ($parts[0] // "") as $h |
    (($parts[1:] | join(":")) | if . == "" then "default" else . end) as $model |
    if $h == "" or $h == "-" then false
    else
      target_provider_rows($want) as $rows |
      ($rows | length) > 0 and (any($rows[]; usable_row(.; $model)) | not)
    end;
  def snapshot_stale:
    (epoch(($snap.generatedAt // "") | tostring) as $g |
      $g == null or
      ($now - $g) > (cfg_num("maxSnapshotAgeSeconds") // 900) or
      ($g - $now) > 60);
  def on_claude($from):
    $from == "claude" or ($from | startswith("claude:"));
  def classify:
    (gemini_pct) as $gp |
    if $gp != null and $gp >= (cfg_num("switchBackPercent") // 0) then "gemini-fresh"
    elif claude_out then "claude-out"
    else "unknown" end;
  def hold_gemini:
    (seat_pair("captain") == "agy:gemini-4-neon-high") as $on |
    (gemini_pct) as $gp |
    $on and $gp != null and (
      $gp > (cfg_num("switchAwayPercent") // 0) or
      any_reset_soon("gemini-fresh")
    );
  def scenario:
    if hold_gemini then "gemini-fresh" else classify end;
  def line($seat; $sc; $from; $to; $action; $why; $stale):
    "seat=\($seat) scenario=\($sc) action=\($action) from=\($from) to=\($to) why=\($why) stale=\($stale)";
  def decide($seat; $sc; $to):
    seat_pair($seat) as $from |
    ($to // "-") as $want |
    snapshot_unknown as $unk |
    (if $unk then why_unknown else "ok" end) as $unk_why |
    if $unk then line($seat; $sc; $from; $from; "stay"; $unk_why; "true")
    elif snapshot_stale then line($seat; $sc; $from; $from; "stay"; "stale-snapshot"; "true")
    elif $from == "-" then line($seat; $sc; $from; $from; "stay"; "unknown-current"; "false")
    elif $sc == "unknown" then line($seat; $sc; $from; $from; "stay"; "unknown-scenario"; "false")
    elif $from == $want then line($seat; $sc; $from; $want; "stay"; "already-on-scenario"; "false")
    elif client_blocks($seat; $want) then line($seat; $sc; $from; $from; "stay"; "client-seat"; "false")
    elif (dwell_known | not) then line($seat; $sc; $from; $from; "stay"; "dwell-unknown"; "false")
    elif (dwell_ok | not) then line($seat; $sc; $from; $from; "stay"; "dwell"; "false")
    elif $sc == "claude-out" and $seat == "captain" and $want == "-" then
      line($seat; $sc; $from; $from; "stay"; "no-headroom-target"; "false")
    elif $want == "-" then line($seat; $sc; $from; $from; "stay"; "no-target"; "false")
    elif $sc == "claude-out" and (on_claude($from) | not) then
      line($seat; $sc; $from; $from; "stay"; "not-on-claude"; "false")
    elif missing_target($want) then line($seat; $sc; $from; $from; "stay"; "missing-provider"; "false")
    elif exhausted_target($want) then line($seat; $sc; $from; $from; "stay"; "exhausted-target"; "false")
    elif any_reset_unparsable($sc) then line($seat; $sc; $from; $from; "stay"; "unparsable-reset"; "true")
    elif any_reset_soon($sc) then
      line($seat; $sc; $from; $from; "stay"; "reset-soon"; "false")
    else line($seat; $sc; $from; $want; "switch"; "switch-to-scenario"; "false")
    end;
  def extra_lines($sc):
    (($reviewers // [])[] |
      line("reviewer"; $sc; .; .; "stay"; "merge-review"; "false")),
    (if ($successor // "") != "" then
      line("captain-successor"; $sc; $successor; $successor; "stay"; "supervisor-failover-candidates"; "false")
     else empty end);
  def warn_lines:
    ($cfg.seats | to_entries[]? |
      select((.value.kind // "") == "client" and
        (client_harness_of(.) == "" or (client_lane_ok(client_want(.)) | not))) |
      "warn seat=\(.key) why=client-seat-no-harness");
  (($snap | type) == "object" and (($snap.providers | type) == "array")) as $ok |
  if ($ok | not) then
    line("captain"; "unknown"; seat_pair("captain"); seat_pair("captain"); "stay"; "malformed"; "true"),
    line("worker"; "unknown"; seat_pair("worker"); seat_pair("worker"); "stay"; "malformed"; "true"),
    line("helper"; "unknown"; seat_pair("helper"); seat_pair("helper"); "stay"; "malformed"; "true"),
    extra_lines("unknown"),
    warn_lines
  else
    scenario as $sc |
    decide("captain"; $sc; captain_for($sc)),
    decide("worker"; $sc; worker_for($sc)),
    decide("helper"; $sc; helper_for($sc)),
    extra_lines($sc),
    warn_lines
  end
'

CMD=
SNAPSHOT=

while [ $# -gt 0 ]; do
  case "$1" in
    recommend) CMD=recommend; shift ;;
    --snapshot)
      [ -n "${2-}" ] || die "--snapshot needs a path"
      SNAPSHOT=$2
      shift 2
      ;;
    -h|--help|help) usage; exit 0 ;;
    --) shift; break ;;
    -*) die "unknown option: $1" ;;
    *)
      [ -z "$CMD" ] || die "unexpected argument: $1"
      CMD=$1
      shift
      ;;
  esac
done

[ -n "$CMD" ] || die "missing command"
[ "$CMD" = recommend ] || die "unknown command: $CMD"

# Absent config keeps current behavior: nothing printed, exit 0.
# A dangling symlink is present and invalid.
if [ -e "$ALLOC_CONF" ] || [ -L "$ALLOC_CONF" ]; then
  [ -f "$ALLOC_CONF" ] && [ ! -L "$ALLOC_CONF" ] \
    || die "config/quota-alloc.json is not a regular file"
else
  exit 0
fi

command -v jq >/dev/null 2>&1 || die "jq is required" 1

WORK=
DISP_WORK=
ALLOC_WORK=
trap 'rm -f "$WORK" "$DISP_WORK" "$ALLOC_WORK"' EXIT
WORK=$(mktemp "${TMPDIR:-/tmp}/fm-quota-alloc.XXXXXX") || die "cannot create a scratch file" 1
DISP_WORK=$(mktemp "${TMPDIR:-/tmp}/fm-quota-alloc.XXXXXX") || die "cannot create a scratch file" 1
ALLOC_WORK=$(mktemp "${TMPDIR:-/tmp}/fm-quota-alloc.XXXXXX") || die "cannot create a scratch file" 1
cat -- "$ALLOC_CONF" > "$ALLOC_WORK" || die "cannot read config/quota-alloc.json" 1

if ! jq -se '
  def token: type == "string" and test("^[A-Za-z0-9._:/@+-]+\\z");
  def model_token: type == "string" and test("^[A-Za-z0-9._:/@+[\\]-]+\\z");
  length == 1 and (.[0] |
  type == "object" and
  (.switchAwayPercent | type) == "number" and
  (.switchBackPercent | type) == "number" and
  .switchAwayPercent >= 0 and .switchAwayPercent <= 100 and
  .switchBackPercent >= 0 and .switchBackPercent <= 100 and
  .switchAwayPercent < .switchBackPercent and
  (.minDwellSeconds | type) == "number" and .minDwellSeconds >= 0 and
  (.resetStaySeconds | type) == "number" and .resetStaySeconds >= 0 and
  ((has("setupSinceEpoch") | not) or ((.setupSinceEpoch | type) == "number")) and
  ((has("maxSnapshotAgeSeconds") | not) or
    ((.maxSnapshotAgeSeconds | type) == "number" and .maxSnapshotAgeSeconds >= 0)) and
  (.seats | type) == "object" and
  all(.seats | keys_unsorted[]; test("^[A-Za-z0-9._:/@+-]+\\z")) and
  all(.seats | to_entries[];
    (.value | type) == "object" and
    ((.value.kind == "personal") or (.value.kind == "client")) and
    ((.value | has("harness") | not) or (
      (.value.harness | token) and
      .value.harness != "-" and
      (.value.kind != "client" or (
        (.value.harness == (.value.harness | ascii_downcase)) and
        (.value.harness == (.value.harness | gsub("^\\s+|\\s+$"; ""))))))) and
    ((.value | has("model") | not) or (.value.model | model_token)))
  )
' "$ALLOC_WORK" >/dev/null 2>&1; then
  die "invalid config/quota-alloc.json"
fi

DISP="$CONFIG/crew-dispatch.json"
if [ -e "$DISP" ] || [ -L "$DISP" ]; then
  [ -f "$DISP" ] && [ ! -L "$DISP" ] || die "config/crew-dispatch.json is not a regular file"
  cat -- "$DISP" > "$DISP_WORK" || die "cannot read config/crew-dispatch.json" 1
  if ! jq -se '
    def token: type == "string" and test("^[A-Za-z0-9._:/@+-]+\\z");
    def model_token: type == "string" and test("^[A-Za-z0-9._:/@+[\\]-]+\\z");
    def rule_matches($why; $id):
      ($why | tostring) as $w |
      ("quota-alloc:" + $id) as $p |
      ($w == $p) or
      (($w | startswith($p)) and
        (($w[($p | length):(($p | length) + 1)] | test("[^A-Za-z0-9_-]"))));
    def alloc_rule:
      rule_matches(.why // ""; "gemini-fresh") or rule_matches(.why // ""; "claude-out");
    def extra_alloc:
      ((.why // "") | tostring | startswith("quota-alloc:")) and (alloc_rule | not);
    length == 1 and (.[0] |
      type == "object" and
      (
        (has("rules") | not) or (
          (.rules | type) == "array" and
          all(.rules[]; type == "object") and
          all(.rules[]; extra_alloc | not) and
          all(.rules[] | select(alloc_rule);
            (.use | type) == "array" and
            all(.use[]; type == "object") and
            (
              (.use | length) == 0 or (
                ((.use[0] | has("harness") | not) or ((.use[0].harness | token) and .use[0].harness != "-")) and
                ((.use[0] | has("model") | not) or (.use[0].model | model_token))
              )
            ) and
            all(.use[];
              ((has("harness") | not) or ((.harness | token) and .harness != "-")) and
              ((has("model") | not) or (.model | model_token))
            )
          )
        )
      )
    )
  ' "$DISP_WORK" >/dev/null 2>&1; then
    die "invalid config/crew-dispatch.json"
  fi
else
  printf '{}\n' > "$DISP_WORK"
fi

RAW=
if [ -n "$SNAPSHOT" ]; then
  [ -f "$SNAPSHOT" ] && [ ! -L "$SNAPSHOT" ] || die "snapshot is not a regular file: $SNAPSHOT"
  RAW=$(cat -- "$SNAPSHOT") || die "cannot read snapshot: $SNAPSHOT" 1
else
  if command -v quota-axi >/dev/null 2>&1; then
    # quota-axi --json still prints a document when providers are not signed in
    # and then exits 1. Keep stdout and let the snapshot parser decide.
    RAW=$(fm_run_timed "$READ_SECS" quota-axi --json --no-credential-refresh 2>/dev/null </dev/null) || true
  fi
fi

SNAP_JSON=
FROM_TOON=false
if [ -n "$RAW" ] && printf '%s\n' "$RAW" | jq -se 'length == 1 and (.[0] | type == "object")' >/dev/null 2>&1; then
  schema=$(printf '%s\n' "$RAW" | jq -r '.schemaVersion // empty' 2>/dev/null) || schema=
  case "$schema" in
    5|6)
      if printf '%s\n' "$RAW" | fm_quota_json_valid; then
        SNAP_JSON=$RAW
      fi
      ;;
  esac
elif [ -n "$RAW" ]; then
  SNAP_JSON=$(printf '%s\n' "$RAW" | alloc_toon_keep_fields) || SNAP_JSON=
  if [ -n "$SNAP_JSON" ]; then
    FROM_TOON=true
  fi
fi

if [ -n "$SNAP_JSON" ]; then
  printf '%s\n' "$SNAP_JSON" > "$WORK"
else
  printf '{"providers":null}\n' > "$WORK"
fi

alloc_trim() {
  local s=$1
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

alloc_token_ok() {
  case "$1" in
    ''|*[!]A-Za-z0-9._:/@+[-]*) return 1 ;;
  esac
  return 0
}

alloc_harness_ok() {
  case "$1" in
    ''|*[!A-Za-z0-9._:/@+-]*) return 1 ;;
  esac
  return 0
}

REVIEWERS=()
if [ -e "$CONFIG/merge-review" ] || [ -L "$CONFIG/merge-review" ]; then
  [ -f "$CONFIG/merge-review" ] && [ ! -L "$CONFIG/merge-review" ] \
    || die "config/merge-review is not a regular file"
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(alloc_trim "$line")
    case "$line" in
      ''|'#'*) continue ;;
      *=*) ;;
      *) die "invalid config/merge-review" ;;
    esac
    key=$(alloc_trim "${line%%=*}")
    val=$(alloc_trim "${line#*=}")
    case "$key" in
      seat)
        rest=${val#*:}
        [ "$rest" != "$val" ] || die "invalid config/merge-review"
        case "$rest" in
          *:*) ;;
          *) die "invalid config/merge-review" ;;
        esac
        harness=${rest%%:*}
        model=${rest#*:}
        model=${model%%:*}
        [ -n "$harness" ] && [ -n "$model" ] || die "invalid config/merge-review"
        alloc_harness_ok "$harness" || die "invalid config/merge-review"
        pair="${harness}:${model}"
        alloc_token_ok "$pair" || die "invalid config/merge-review"
        REVIEWERS+=("$pair")
        ;;
      spare|require|post|timeout|council-config) ;;
      *) die "invalid config/merge-review" ;;
    esac
  done < "$CONFIG/merge-review"
fi

SUCCESSOR=
if [ -e "$CONFIG/supervisor-failover-candidates" ] || [ -L "$CONFIG/supervisor-failover-candidates" ]; then
  [ -f "$CONFIG/supervisor-failover-candidates" ] && [ ! -L "$CONFIG/supervisor-failover-candidates" ] \
    || die "config/supervisor-failover-candidates is not a regular file"
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in ''|'#'*) continue ;; esac
    SUCCESSOR=$line
    break
  done < "$CONFIG/supervisor-failover-candidates"
fi

if [ -n "$SUCCESSOR" ] && ! alloc_token_ok "$SUCCESSOR"; then
  die "invalid config/supervisor-failover-candidates"
fi

if [ "${FM_TEST_SEAM:-}" = 1 ]; then
  case "${FM_NOW:-}" in
    ''|*[!0-9]*|0[0-9]*) die "FM_NOW must be a canonical non-negative integer" 2 ;;
  esac
fi
NOW=$(fm_now)
case "$NOW" in
  ''|*[!0-9]*|0[0-9]*)
    if [ "${FM_TEST_SEAM:-}" = 1 ]; then
      die "FM_NOW must be a canonical non-negative integer" 2
    fi
    die "clock epoch must be a canonical non-negative integer" 1
    ;;
esac

REVIEWERS_JSON='[]'
if [ "${#REVIEWERS[@]}" -gt 0 ]; then
  REVIEWERS_JSON=$(printf '%s\n' "${REVIEWERS[@]}" | jq -R . | jq -s .) \
    || die "invalid config/merge-review"
fi

OUT=
if ! OUT=$(jq -n -r --slurpfile cfgfile "$ALLOC_WORK" --slurpfile snapfile "$WORK" \
  --slurpfile dispatchfile "$DISP_WORK" \
  --argjson now "$NOW" \
  --argjson from_toon "$FROM_TOON" \
  --argjson reviewers "$REVIEWERS_JSON" --arg successor "${SUCCESSOR:-}" \
  "$ALLOC_CLASSIFY_JQ" 2>/dev/null); then
  die "classifier failed" 1
fi
if [ -n "$OUT" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    case "$line" in
      seat=*\ scenario=*\ action=*\ from=*\ to=*\ why=*\ stale=*)
        case "$line" in
          'seat='*' scenario='*' action='*' from='*' to='*' why='*' stale='*) ;;
          *) die "invalid printed token" ;;
        esac
        ;;
      'warn seat='*' why='*) ;;
      *) die "invalid printed token" ;;
    esac
    set -f
    # Word-split detects spaces in a printed token.
    # shellcheck disable=SC2086
    set -- $line
    set +f
    case "$1" in
      seat=*)
        [ $# -eq 7 ] || die "invalid printed token"
        [ "$1" = "${1#seat=}" ] && die "invalid printed token"
        case "$2" in scenario=*) ;; *) die "invalid printed token" ;; esac
        case "$3" in action=stay|action=switch) ;; *) die "invalid printed token" ;; esac
        case "$4" in from=*) ;; *) die "invalid printed token" ;; esac
        case "$5" in to=*) ;; *) die "invalid printed token" ;; esac
        case "$6" in why=*) ;; *) die "invalid printed token" ;; esac
        case "$7" in stale=true|stale=false) ;; *) die "invalid printed token" ;; esac
        ;;
      warn)
        [ $# -eq 3 ] || die "invalid printed token"
        case "$2" in seat=*) ;; *) die "invalid printed token" ;; esac
        case "$3" in why=*) ;; *) die "invalid printed token" ;; esac
        ;;
      *) die "invalid printed token" ;;
    esac
    seen=
    for field in "$@"; do
      case "$field" in
        *=*)
          key=${field%%=*}
          case " $seen " in
            *" $key "*) die "invalid printed token" ;;
          esac
          seen="$seen $key"
          alloc_token_ok "${field#*=}" || die "invalid printed token"
          ;;
        warn) ;;
        *) die "invalid printed token" ;;
      esac
    done
  done < <(printf '%s\n' "$OUT")
  printf '%s\n' "$OUT"
fi
