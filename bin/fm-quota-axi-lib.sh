# shellcheck shell=bash
# Shared quota-axi compatibility floor for the bootstrap diagnostic, the
# --json snapshot validator, and the provider-row join dispatch consumers use.
# Usage: . bin/fm-quota-axi-lib.sh
#
# FM_QUOTA_AXI_MIN follows the axi-family floor policy owned beside the floor
# constants in bin/fm-bootstrap.sh.
#
# This file is the single owner of that version number. bin/fm-bootstrap.sh
# turns an absent binary into the operator-facing MISSING diagnostic and an
# incompatible installed build into OUTDATED, which keeps an older build from
# reaching a dispatch intake at all.
#
# Snapshot schemas: fm_quota_json_valid accepts quota-axi schema 5 (one row per
# provider, no accountKey) and schema 6 (every row carries accountKey, unique on
# provider + accountKey; quota-axi emits it once any provider expands to more
# than one account). Schema 5 keeps its exact pre-schema-6 rules so an older
# quota-axi keeps working unchanged. FM_QUOTA_ROW_JQ is the one join used to
# bind a candidate to its row under either schema.

# shellcheck source=bin/fm-bash-compat-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; CDPATH='' cd -- "${d:-/}" && pwd)/fm-bash-compat-lib.sh"
FM_QUOTA_AXI_MIN=0.1.51
FM_QUOTA_PROVIDER_ID_RE='^[a-z0-9]+(-[a-z0-9]+)*\z'

# The eligibility section of .agents/skills/quota-array-dispatch/SKILL.md
# owns the account-matching contract these jq definitions implement.
# Prepend them to a consumer's program:
#   quota_lane($harness; $model)   the candidate's account key, or "" when none
#                                  is identified by the contract.
#   quota_row($snapshot; $provider; $lane)
#                                  the one provider row the candidate binds to,
#                                  or null; schema 5 ignores $lane.
#   quota_applicable($provider_row; $model)
#                                  the effective-availability rows that bound a
#                                  model. AGY reads by group: claude-* and
#                                  gpt-oss-* bind to the claude_gpt scope,
#                                  gemini-* to the gemini scope, and
#                                  gemini-4-argon-* / gemini-4-carbon-* to a
#                                  dedicated argon / carbon scope when
#                                  quota-axi emits one (for example
#                                  model:gemini_argon), else an explicit
#                                  unknown row, never the shared gemini row.
#                                  A grouped AGY model is not bounded by a
#                                  collapsed all_models or all_products row.
#                                  Cursor splits its all_models minimum
#                                  into pools (auto/composer by auto_usage and
#                                  included_usage, named API models by
#                                  api_usage) so api_usage does not bound auto.
#                                  Cursor's included pool covers Grok 4.7,
#                                  Grok 4.6, Grok 4.5, and Composer 2.5
#                                  (https://cursor.com/docs/account/pricing),
#                                  so grok-4.7-*, cursor-grok-4.6-*, and
#                                  cursor-grok-4.5-* take the auto pool;
#                                  every other grok-* spelling, including
#                                  unknown future ids, takes the
#                                  conservative api pool unless quota-axi
#                                  emits pool:grok (grok_bot is the separate
#                                  Grok Bot meter); an unrecognized model
#                                  keeps the all_models minimum. A real
#                                  pool:<name> row from quota-axi wins.
#                                  Deriving a row from windows, ranked by its
#                                  own remaining percent, is the fallback for
#                                  quota-axi builds without pool rows, and
#                                  needs a known all_models row so stale
#                                  windows never read as capacity; the
#                                  default TOON has no windows, so it stays
#                                  collapsed until those builds are gone. A
#                                  Cursor model outside the auto pool has
#                                  poolFloor set on its pool or all_models row.
#   quota_scope_rows($provider_row; $model; $scope)
#                                  the rows a floor on $scope reads for a model:
#                                  on Cursor, all_models means the model's pool
#                                  and pool:<name> resolves real or derived.
#   quota_provider_rows($provider_row)
#                                  the rows a provider-wide reader judges with
#                                  no model in hand: on Cursor, the rows that
#                                  apply to its default model, so the other
#                                  pools and grok_bot never judge it.
#   quota_below_pool_floor($row)   true when a known row from quota_applicable
#                                  sits under its poolFloor.
# shellcheck disable=SC2016,SC2034  # jq program text, not shell expansion; read by the sourcing consumers
FM_QUOTA_ROW_JQ='
  def quota_lane($harness; $model):
    if $harness == "codex" then "codex-home"
    elif ($harness == "pi" or $harness == "pi-signed") and (($model // "") | contains("/"))
    then ($model | split("/") | first | if . == "codex-native" then "codex-home" else . end)
    else "" end;
  def quota_row($snapshot; $provider; $lane):
    ([$snapshot.providers[]? | select(.provider == $provider)]) as $rows |
    if $snapshot.schemaVersion == 6 then
      (([$rows[] | select(.accountKey == $lane)] | first) //
       ([$rows[] | select(.accountKey == "default")] | first) // null)
    else ($rows | first) // null
    end;
  def cursor_pool($model):
    ($model | sub("^model:"; "") | ascii_downcase) as $t |
    if $t == "" or $t == "default" or $t == "auto" or $t == "composer" or ($t | startswith("composer-")) then "auto"
    elif ($t | test("^grok-4\\.7(-|$)|^cursor-grok-4\\.[56](-|$)")) then "auto"
    elif ($t | test("^(cursor-)?grok-")) then "grok"
    elif ($t | test("^(claude|gpt|gemini|o[0-9])")) then "api"
    else null end;
  def agy_group($model):
    (($model // "") | sub("^model:"; "") | ascii_downcase) as $t |
    if ($t | test("^gemini-4-argon(-|$)")) then "argon"
    elif ($t | test("^gemini-4-carbon(-|$)")) then "carbon"
    elif ($t | startswith("gemini-")) then "gemini"
    elif ($t | startswith("claude-")) or ($t | test("^gpt-oss(-|$)")) then "claude_gpt"
    else null end;
  def quota_scope_name($scope):
    ($scope | ascii_downcase | sub("^(model|product):"; ""));
  def cursor_api_pool_floor: 5;
  def cursor_pool_row($p; $pool):
    ([($p.quotaSemantics.effectiveAvailability // [])[]
      | select(.scope == "pool:\($pool)")] | first) as $explicit |
    if $explicit != null then $explicit
    elif ([($p.quotaSemantics.effectiveAvailability // [])[]
      | select(.scope == "all_models" and .status == "known")] | length) == 0 then null
    elif $pool == "grok" then cursor_pool_row($p; "api")
    else
      ({auto: ["auto_usage", "included_usage"], api: ["api_usage"]}[$pool // ""] // []) as $ids |
      [($p.windows // [])[] | select(.id as $id | $ids | index($id)) | select((.percentRemaining | type) == "number")] as $ws |
      if ($ws | map(select(.id == $ids[0])) | length) == 0 then null
      else ($ws | map(.percentRemaining) | min) as $min |
        {scope: ("pool:" + $pool), status: "known", effectivePercentRemaining: $min,
         selection: {spendPriority: ($min / 100)},
         runway: {status: (if $min <= 0 then "exhausted_now" else "unknown" end)},
         limitingWindowIds: ($ws | map(select(.percentRemaining == $min) | .id))}
      end
    end;
  def quota_applicable($p; $model):
    (($model // "") | sub("^model:"; "")) as $model_token |
    [($p.quotaSemantics.effectiveAvailability // [])[] | select(.scope as $scope |
      $scope == "all_models" or $scope == "all_products" or
      ($model_token != "" and $model_token != "default" and
       (($scope | startswith("model:")) or ($scope | startswith("product:"))) and
       ($model_token == ($scope | sub("^(model|product):"; ""))))
    )] as $base |
    if $p.provider == "agy" then
      agy_group($model_token) as $group |
      if $group == null then $base
      else
        ($base | map(select(.scope != "all_models" and .scope != "all_products"))) as $group_base |
        if $group == "argon" or $group == "carbon" then
          ([($p.quotaSemantics.effectiveAvailability // [])[]
            | select(quota_scope_name(.scope) as $n | $n == ("gemini_" + $group) or $n == $group)]) as $dedicated |
          if (($group_base + $dedicated) | length) > 0 then $group_base + $dedicated
          else [{scope: ("model:gemini_" + $group), status: "unknown"}]
          end
        else
          $group_base + [($p.quotaSemantics.effectiveAvailability // [])[]
            | select(quota_scope_name(.scope) == $group)
            | select(.scope as $s | ($group_base | map(.scope) | index($s)) == null)]
        end
      end
    elif $p.provider != "cursor" then $base
    else cursor_pool($model_token) as $pool |
      cursor_pool_row($p; $pool) as $pr |
      (if $pr == null then $base
       else ($base | map(select(.scope != "all_models"))) + [$pr]
       end) |
      if $pool == "auto" then .
      else map(if .scope == "all_models" or (.scope | startswith("pool:"))
               then . + {poolFloor: cursor_api_pool_floor} else . end)
      end
    end;
  def quota_scope_rows($p; $model; $scope):
    (if $p.provider != "cursor" then null
     elif $scope == "all_models" then cursor_pool_row($p; cursor_pool($model))
     elif ($scope | startswith("pool:")) then cursor_pool_row($p; $scope | ltrimstr("pool:"))
     else null end) as $pr |
    if $pr != null then [$pr]
    else [($p.quotaSemantics.effectiveAvailability // [])[] | select(.scope == $scope)]
    end;
  def quota_provider_rows($p):
    if $p.provider == "cursor" then quota_applicable($p; "default")
    else $p.quotaSemantics.effectiveAvailability // []
    end;
  def quota_below_pool_floor($r):
    $r.poolFloor != null and $r.status == "known" and $r.effectivePercentRemaining < $r.poolFloor;
'

# fm_quota_axi_version_compatible <version-output>
# True when the printed `quota-axi --version` text meets FM_QUOTA_AXI_MIN.
# Callers that already captured a bounded --version pass that text here so they
# do not launch a second, unbounded version probe.
fm_quota_axi_version_compatible() {
  local output=${1-} line major='' minor='' patch='' re='([0-9]+)\.([0-9]+)\.([0-9]+)'
  local min_major min_minor min_patch min_extra
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ $line =~ $re ]]; then
      major=${BASH_REMATCH[1]}
      minor=${BASH_REMATCH[2]}
      patch=${BASH_REMATCH[3]}
      break
    fi
  done <<EOF
$output
EOF
  # An unparseable version is incompatible, never assumed current, so a
  # development or vendored build cannot pass a floor it was never checked against.
  [ -n "$major" ] && [ -n "$minor" ] && [ -n "$patch" ] || return 1
  # The floor is compared from FM_QUOTA_AXI_MIN so bumping it needs one edit.
  IFS='.' read -r min_major min_minor min_patch min_extra <<< "$FM_QUOTA_AXI_MIN"
  [ -n "$min_major" ] && [ -n "$min_minor" ] && [ -n "$min_patch" ] && [ -z "$min_extra" ] || return 1
  [ "$major" -gt "$min_major" ] && return 0
  [ "$major" -eq "$min_major" ] || return 1
  [ "$minor" -gt "$min_minor" ] && return 0
  [ "$minor" -eq "$min_minor" ] || return 1
  [ "$patch" -ge "$min_patch" ]
}

fm_quota_axi_compatible() {
  local timeout=${1:-} output
  command -v quota-axi >/dev/null 2>&1 || return 1
  if [ -n "$timeout" ]; then
    case "$timeout" in
      ''|*[!0-9]*|0) return 1 ;;
    esac
    [ "$(type -t fm_run_timed)" = function ] || return 1
    output=$(fm_run_timed "$timeout" quota-axi --version 2>/dev/null </dev/null) || return 1
  else
    output=$(quota-axi --version 2>/dev/null </dev/null) || return 1
  fi
  fm_quota_axi_version_compatible "$output"
}

fm_quota_json_valid() {
  jq -se --arg provider_re "$FM_QUOTA_PROVIDER_ID_RE" '
    length == 1 and
    (.[0] | type) == "object" and
    (.[0] |
      (.providers | type) == "array" and
      (if .schemaVersion == 5 then
         (([.providers[].provider] | length) == ([.providers[].provider] | unique | length))
       elif .schemaVersion == 6 then
         all(.providers[];
           (.accountKey | type) == "string" and
           (.accountKey | length) > 0 and
           ((.accountKey | test("\\s")) | not)) and
         (([.providers[] | [.provider, .accountKey]] | length) ==
          ([.providers[] | [.provider, .accountKey]] | unique | length))
       else false
       end) and
      all(.providers[];
      (.provider | type) == "string" and
      (.provider | test($provider_re)) and
      (.quotaSemantics | type) == "object" and
      (.quotaSemantics.status as $semantics_status |
        (["known", "partial", "unknown"] | index($semantics_status)) != null and
        (.quotaSemantics.effectiveAvailability | type) == "array" and
        (if $semantics_status == "known" then
           ((.quotaSemantics.effectiveAvailability | length) > 0 and
            all(.quotaSemantics.effectiveAvailability[];
              .status == "known" or .status == "unknown"
            ))
         elif $semantics_status == "unknown" then
           all(.quotaSemantics.effectiveAvailability[]; .status == "unknown")
         else true
         end) and
        all(.quotaSemantics.effectiveAvailability[];
          type == "object" and
          (.scope | type) == "string" and
          (.scope | length) > 0 and
          ((.scope | test("^\\s|\\s$")) | not) and
          ((.status == "known" and
            (.runway.status as $runway_status |
            ((.effectivePercentRemaining | type) == "number" and
             .effectivePercentRemaining >= 0 and
             .effectivePercentRemaining <= 100 and
             (.runway | type) == "object" and
             ($runway_status | type) == "string" and
             (["through_reset", "projected_exhaustion", "exhausted_now", "unknown"] |
               index($runway_status)) != null))) or
           (.status == "unknown" and
            (has("effectivePercentRemaining") | not) and
            ((has("runway") | not) or
             ((.runway | type) == "object" and
              (.runway.status as $unknown_runway_status |
               (["unknown", "exhausted_now"] | index($unknown_runway_status)) != null)))))
        )
      )
    )
    )
  ' >/dev/null 2>&1
}

fm_quota_single_provider_table() {
  printf '%s\n' \
    'claude claude' \
    'codex codex' \
    'grok grok' \
    'kimi kimi' \
    'cursor cursor' \
    'agy agy' \
    'muse meta'
}

# Reads the whole table before answering: leaving the loop early closes the
# pipe mid-write, and where SIGPIPE is ignored the writer prints a broken-pipe
# error on stderr.
fm_quota_single_provider_for_harness() {
  local harness provider found=''
  while read -r harness provider; do
    [ -z "$found" ] && [ "$harness" = "$1" ] && found=$provider || :
  done < <(fm_quota_single_provider_table)
  [ -n "$found" ] || return 1
  printf '%s\n' "$found"
}

fm_quota_provider_for_harness() {
  case "$1" in
    omp)
      case "${2:-}" in
        openai-codex/*)  printf 'codex\n' ;;
        claude-bridge/*) printf 'claude\n' ;;
        *)               return 1 ;;
      esac
      ;;
    claude)       printf 'claude\n' ;;
    codex)        printf 'codex\n' ;;
    opencode)     printf 'codex\n' ;;
    pi|pi-signed) printf 'pi\n' ;;
    grok)         printf 'grok\n' ;;
    kimi)         printf 'kimi\n' ;;
    cursor)       printf 'cursor\n' ;;
    muse)         printf 'meta\n' ;;
    *)            return 1 ;;
  esac
}

# Decode the default TOON envelope on stdin, preserving attention and exhaustion
# for supervisor checks as well as the schema-5/6 provider join for dispatch.
# The optional modelPools block quota-axi prints between quota and exhaustion
# names each scope's model matchers; it carries no headroom, so the decoder
# validates its shape and skips it. Any other unrecognized section still
# invalidates the envelope.
fm_quota_toon_to_json() {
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
    def decoded_row:
      sub("^  "; "") | decoded_fields;
    def valid_rows($field_count):
      all(.[];
        startswith("  ") and
        ((decoded_row | length) == $field_count) and
        all(decoded_row[]; length > 0)
      );
    # Schema 6 TOON adds accountKey right after provider in every block; $k is
    # that column offset (0 or 1) and keyed_row folds it into the record.
    def key_col($k): if $k == 1 then "accountKey," else "" end;
    def keyed_row($k): if $k == 1 then {provider: .[0], accountKey: .[1]} else {provider: .[0]} end;
    def account_of: if has("accountKey") then {accountKey} else {} end;
    def schema_of($k): if $k == 1 then 6 else 5 end;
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
    def attention_availability:
      if .kind == "headroom_unknown" and (.detail | contains("exhausted_now")) then
        if (.detail | test("(^| · )exhausted_now limited by .+$")) then
          {scope: .scope, status: "unknown", runway: {status: "exhausted_now"}}
        else error("invalid exhausted headroom attention")
        end
      else empty
      end;
    def unknown_providers($entries):
      $entries |
      group_by([.provider, .accountKey]) |
      map((.[0] | {provider} + account_of) + {
        quotaSemantics: {
          status: "unknown",
          effectiveAvailability: [.[] | attention_availability]
        }
      });
    def unknown_snapshot($entries):
      {schemaVersion: (if any($entries[]; has("accountKey")) then 6 else 5 end), providers: unknown_providers($entries)};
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
            {schemaVersion: 5, providers: [], attention: [], exhaustion: []}
          elif ($tail[1] | test("^attention\\[[1-9][0-9]*\\]\\{provider,(accountKey,)?scope,kind,detail,remedy\\}:$")) then
            (if ($tail[1] | contains("{provider,accountKey,")) then 1 else 0 end) as $k |
            ($tail[1] | attention_count($k)) as $attention_count |
            ($tail[2:(2 + $attention_count)]) as $attention_rows |
            if ($attention_rows | length) == $attention_count and
               ($attention_rows | valid_rows(5 + $k)) and
               ($tail[(2 + $attention_count):] | valid_help_tail) then
              ($attention_rows | attention_entries($k)) as $entries |
              if ($entries | valid_attention_entries) then
                unknown_snapshot($entries) + {attention: $entries, exhaustion: []}
              else error("invalid zero-row attention identities")
              end
            else error("invalid zero-row attention section")
            end
          elif ($tail[1] | startswith("attention: ")) then
            ($tail[1] | sub("^attention: "; "") | fromjson) as $entries |
            if ($entries | valid_attention_entries) and
               ($tail[2:] | valid_help_tail) then
              unknown_snapshot($entries) + {attention: $entries, exhaustion: []}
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
          ($quota_lines | map(decoded_row)) as $rows |
          ($attention_rows | attention_entries($k)) as $attention_entries |
          if (($attention_entries | valid_attention_entries) | not) then error("invalid attention identities")
          elif any($rows[]; length != 8 + $k) then error("invalid quota rows")
          else
            {
              schemaVersion: schema_of($k),
              attention: $attention_entries,
              exhaustion: ($exhaustion_rows | map(decoded_row | keyed_row($k) + {
                scope: .[1 + $k], usableRunwaySeconds: .[2 + $k],
                projectedExhaustedAt: .[3 + $k], limitingWindowId: .[4 + $k]
              })),
              providers: (($rows |
                map(keyed_row($k) + {
                  availability: {
                    scope: .[1 + $k],
                    status: "known",
                    effectivePercentRemaining: (.[2 + $k] | tonumber),
                    runway: {status: .[4 + $k]}
                  }
                })) +
                ($attention_entries | map(. as $entry | ($entry | {provider} + account_of) + {
                  availability: ([$entry | attention_availability] | first // null)
                })) |
                group_by([.provider, .accountKey]) |
                map((.[0] | {provider} + account_of) + {
                  quotaSemantics: {
                    status: (if any(.[]; .availability.status == "known") then "known" else "unknown" end),
                    effectiveAvailability: [.[].availability | select(. != null)]
                  }
                })
              )
            }
          end
        end
      end
    end
  ' 2>/dev/null
}
