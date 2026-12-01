# Projection for fm-contributions.sh; its header owns the record contract.
def supported_url:
  type == "string" and test("^https://github[.]com/[A-Za-z0-9-]+/[A-Za-z0-9._-]+/(pull|issues)/[1-9][0-9]*$");
# Preserve legacy ownership and saved-record compatibility, including lookalike
# hosts accepted by the historical regex; supported_url alone gates observation.
# tests/fm-contributions.test.sh covers fresh, retained and mixed saved ownership.
def canonical_url:
  type == "string" and (test("^https://github.com/[A-Za-z0-9-]+/[A-Za-z0-9._-]+/(pull|issues)/[1-9][0-9]*$")
    or test("^https://[A-Za-z0-9.-]+/[A-Za-z0-9._/-]+/-/merge_requests/[1-9][0-9]*$"));
def sha: type == "string" and test("^[a-fA-F0-9]{40}$");
def valid_record:
  try (.schema == "fm-contributions.v1" and (.task | type == "string")
  and (.records | type == "array")
  and all(.records[]; (.url | canonical_url) and (.kind == "pr" or .kind == "issue")
    and (.pending | type == "array") and (.seen | type == "array")
    and all(.pending[]; (.token | type == "string" and length > 0))
    and all(.seen[]; type == "string")
    and ((.notified // []) | type == "array" and all(.[]; type == "string"))
    and ((.threads // []) | type == "array" and all(.[]; (.key | type == "string")
      and (.raised == null or (.raised | fromdateiso8601 | type == "number"))))
    and (.error == null or (.error | type == "string"))
    and (.checked_at == null or (.checked_at | fromdateiso8601 | type == "number"))
    and (.retired == null or (.retired | (.actor == "captain")
      and (.reason | type == "string" and length > 0) and (.at | fromdateiso8601 | type == "number")))
    and (.verdict == null or (.verdict | (.head | sha) and (.source | type == "string")
      and (.actor | IN("captain","fleet","maintainer","nobody")) and (.summary | type == "string")))
    and (.observation == null or (.kind as $kind | .observation |
      (.state | IN("open","closed","merged")) and (.checks | type == "array")
      and (.reviews | type == "array") and (.events | type == "array")
      and all(.checks[]; (.name | type == "string" and length > 0)
        and (.status | type == "string") and (.conclusion == null or (.conclusion | type == "string")))
      and (if $kind == "pr" then (.head | sha) and (.draft | type == "boolean")
        and ((.readiness // null) == null or (.readiness | IN("bound","refused","unverified")))
        and ((.body_head_sha // null) == null or (.body_head_sha | sha))
        and (.mergeable | IN("mergeable","conflicting","unknown")) and (.can_merge | type == "boolean")
        and (.review_decision | IN("","APPROVED","CHANGES_REQUESTED","REVIEW_REQUIRED"))
        else (.ready | type == "boolean") end))))) catch false;
def duration_text($seconds):
  if $seconds < 3600 then "\($seconds / 60 | floor)m" else "\($seconds / 3600 | floor)h" end;
# Unanswered pull-request threads of one observation, keyed by event kind and id
# so an edited comment stays one thread. A signal raised in this poll counts as
# the thread's first raise.
def tracked_threads($previous; $events; $new_tokens; $now_iso):
  [$events[] | select(.unanswered == true)
    | (.token | split(":") | .[:2] | join(":")) as $key
    | {key:$key,type,source,author,at:(.at // null),
       raised:(([$previous[]? | select(.key == $key) | .raised] | first)
         // (if .token | IN($new_tokens[]) then $now_iso else null end))}
      + (if .review_bot == true then {review_bot:true} else {} end)];
def due_threads($threads; $now; $age):
  [$threads[] | (.at | try fromdateiso8601 catch null) as $at
    | select($at != null and ($now - $at) >= $age
      and (.raised == null or ($now - (.raised | fromdateiso8601)) >= $age))];
def reraise_event($thread; $now; $now_iso):
  duration_text($now - ($thread.at | fromdateiso8601)) as $age
  | {token:("unanswered:" + $thread.key + ":" + $now_iso),type:"unanswered",thread:$thread.key,
     source:$thread.source,head:null,author:$thread.author,age:$age,
     body:("no reply from the contribution author for " + $age)}
    + (if $thread.review_bot == true then {review_bot:true} else {} end);
def known($input; $saved):
  ([($input.tasks // [])[] | select(.kind != "secondmate")
     | select(.pr.url | canonical_url) | {task:.id,url:.pr.url}]
   + [($input.backlog.records // [])[] | select(.structured == true) as $task
      | ($task.links // [])[] | select(canonical_url) | {task:$task.id,url:.}]
   + [$saved[] | .task as $task | .records[] | {task:$task,url}])
  | unique_by([.task,.url])
  # A retired record ends that task's ownership even while a backlog link remains.
  | [$saved[] | .task as $task | .records[] | select(.retired != null) | {task:$task,url}] as $retired
  | map(select(. as $pair | any($retired[]; . == $pair) | not));
def latest_checks:
  group_by(.name) | map(sort_by([(.started_at // ""),(.id // 0)]) | last);
def projected($input; $saved; $now; $max_age):
  known($input; $saved) as $known
  | [$known[] as $k
    | ([$saved[] | select(.task == $k.task) | .records[] | select(.url == $k.url)] | first) as $record
    | ([$input.backlog.records[]? | select(.structured and
         (.id == $k.task or ((.links // []) | index($k.url)) != null))
         | select(.hold_bucket == "live")] | first) as $hold
    | ([$input.tasks[]? | select(.id == $k.task and .pr.url == $k.url)
       | {head:(.pr.head | select(. != null and . != "")), merge_authority:(.merge_authority // "unknown")}] | first) as $task
    # The lane's own delivery posture, read apart from $task: a lane whose
    # recorded head is empty leaves $task empty, and its posture must still be
    # known. Only a no-mistakes lane whose pipeline writes the pull request body
    # carries a pipeline attestation, so only that lane's readiness can be
    # unbound; a direct-PR or pr=manual delivery keeps its previous reading, and
    # a record saved before the posture was carried here reads as before too. An
    # absent mode is no-mistakes, the unregistered-project default the shell
    # guard (bin/fm-pr-lib.sh fm_pr_nm_attestation_applies) also resolves.
    | ([$input.tasks[]? | select(.id == $k.task and .pr.url == $k.url) | .mode // ""] | first // "") as $lane_mode
    | ([$input.tasks[]? | select(.id == $k.task and .pr.url == $k.url) | .pr_text // ""] | first // "") as $lane_pr_text
    | (($lane_mode | IN("no-mistakes", "")) and $lane_pr_text != "manual") as $pipeline_managed
    | ($task.head // null) as $recorded_head
    | ($task.merge_authority // "unknown") as $merge_authority
    | ($record.observation // {}) as $o
    | (if $record.error == null and $record.observation != null and ($o.head | sha) then $o.head else null end) as $observed_head
    | (($record.checked_at // "") | try fromdateiso8601 catch null) as $checked
    # On supported URLs, a merged or closed observation never needs another read.
    | ($record.error == null and ($o.state | IN("merged","closed"))) as $final
    | (($final or ($checked != null and ($now - $checked) >= 0 and ($now - $checked) <= $max_age))
       and (if $record.kind == "pr" then $observed_head != null
            else $record.error == null and $record.observation != null end)
       and ($k.url | supported_url)) as $fresh
    | (($o.checks // []) | latest_checks) as $checks
    | [$checks[] | select(.status == "completed" and (.conclusion == null or .conclusion == ""))] as $no_verdict
    | [$checks[] | select(.status != "completed")] as $pending
    | [$checks[] | select(.status == "completed" and .conclusion != null
        and .conclusion != "" and (.conclusion | IN("success","skipped","neutral") | not))] as $failed
    | (($record.verdict != null) and $observed_head != null and ($record.verdict.head != $observed_head)) as $stale
    # A row whose readiness is not bound can never be green here: a pipeline
    # record that attests some other head than the one this observation holds
    # can never pass the repository's own check there, and a body that binds no
    # record at all proves nothing about this head. Both say so instead of
    # reporting the delivery as merely awaiting the maintainer or as mergeable.
    # The verdict was computed by bin/fm-dod-lib.sh during the read, and the
    # lane's own carried posture decides which rows can be unbound at all: only
    # a pipeline-managed no-mistakes lane has a body its pipeline wrote.
    | ($pipeline_managed and ($o.readiness // null) == "refused" and $observed_head != null) as $unbound_refused
    | ($pipeline_managed and ($o.readiness // null) == "unverified" and $observed_head != null) as $unbound_unverified
    | (if $record.verdict == null then null
       else $record.verdict + {freshness:(if $stale then "STALE" elif $fresh then "current" else "unverified" end)} end) as $verdict
    | ([$o.reviews[]? | select(.state != "COMMENTED")] | group_by(.user.login)
       | map(sort_by([.submitted_at,.id]) | last)
       | map(. + {freshness:(if $observed_head != null and .commit_id != $observed_head then "STALE" elif $fresh then "current" else "unverified" end)})) as $reviews
    | (if ($k.url | supported_url | not) then
         {actor:"unmeasured",reason:"unsupported forge; coverage is unmeasured"}
       elif $o.state == "merged" or $o.state == "closed" then
         if $fresh then {actor:"nobody",reason:("forge reports " + $o.state)}
         else {actor:"fleet",reason:"terminal observation needs refresh"} end
       elif $hold != null then {actor:"captain",reason:$hold.hold_reason,hold:$hold.id}
       elif $fresh | not then {actor:"fleet",reason:($record.error // "contribution not recently checked")}
       elif $stale then {actor:"fleet",reason:"STALE maintainer verdict; reassess the current head"}
       elif ($record.pending | length) > 0 then {actor:"fleet",reason:(if all($record.pending[]; .review_bot == true)
         then "incoming review-bot finding needs triage" else "incoming maintainer signal needs triage" end)}
       elif $record.kind == "issue" then
         if $o.ready then {actor:"fleet",reason:"filed issue is ready-for-pr"}
         else {actor:"maintainer",reason:"awaiting issue triage"} end
       elif $o.draft then {actor:"fleet",reason:"draft delivery"}
       elif $unbound_refused then
         {actor:"fleet",reason:("readiness unbound: the pipeline record attests "
           + ($o.body_head_sha[0:12]) + " but the pull request head is " + ($observed_head[0:12]))}
       elif $unbound_unverified then
         {actor:"fleet",reason:("readiness unverified: no pipeline record binds the pull request head "
           + ($observed_head[0:12]))}
       elif $o.mergeable != "mergeable" then {actor:"fleet",reason:("mergeability " + ($o.mergeable // "unknown"))}
       elif ($failed | length) > 0 then {actor:"fleet",reason:"checks failed"}
       elif ($no_verdict | length) > 0 or (($o.absent_checks // []) | length) > 0 then
         {actor:"fleet",reason:"check lane has no verdict"}
       elif ($checks | length) == 0 then {actor:"fleet",reason:"no reported checks; readiness unconfirmed"}
       elif ($pending | length) > 0 then {actor:"fleet",reason:"checks still running"}
       elif $o.review_decision == "CHANGES_REQUESTED" then {actor:"fleet",reason:"forge requests changes"}
       elif $verdict != null and $verdict.actor == "fleet" then {actor:"fleet",reason:$verdict.summary}
       elif $verdict != null and $verdict.actor == "captain" then
         {actor:"fleet",reason:"record the unresolved arbitration as a captain hold"}
       elif $o.review_decision == "REVIEW_REQUIRED" then {actor:"maintainer",reason:"review required"}
       elif $o.can_merge == true and $merge_authority == "away" then
         {actor:"fleet",reason:"checks green; merge is authorized by delivery posture"}
       elif $o.can_merge == true then {actor:"captain",reason:"checks green; merge approval needed"}
       else {actor:"maintainer",reason:"delivery awaits the maintainer"} end) as $action
    | $k + {kind:($record.kind // (if ($k.url | contains("/issues/")) then "issue" else "pr" end)),
         checked_at:$record.checked_at,checked:$fresh,final:$final,head:($observed_head // $recorded_head // $o.head),verdict:$verdict,reviews:$reviews,
         distinct_checks:($checks | length),missing_verdicts:(($no_verdict | length) + (($o.absent_checks // []) | length)),
         pending_checks:($pending | length),failed_checks:($failed | length),
         stale_verdicts:((if $stale then 1 else 0 end) + ([$reviews[] | select(.freshness == "STALE")] | length)),
         signals:($record.pending // [])} + $action]
  # Multiple filed tasks may own the same URL. Retain every owner but count a
  # contribution once; any live arbitration wins over action-free duplicates.
  | group_by(.url)
  | map(. as $owners | sort_by(if .actor == "captain" then 0 elif .actor == "fleet" then 1 else 2 end) | first
      | . + {tasks:($owners | map(.task) | unique)});
def summary($rows; $errors):
  {known:($rows | length),checked:([$rows[] | select(.checked)] | length),
   counts:{captain:([$rows[] | select(.actor == "captain")] | length),
     fleet:([$rows[] | select(.actor == "fleet")] | length),
     maintainer:([$rows[] | select(.actor == "maintainer")] | length),
     nobody:([$rows[] | select(.actor == "nobody")] | length)},
   unmeasured:([$rows[] | select(.actor == "unmeasured")] | length),
   complete:($errors == 0 and all($rows[]; .checked)),
   proven_clear:($errors == 0 and all($rows[]; .checked and .actor != "captain")),
   stale_verdicts:([$rows[].stale_verdicts] | add // 0),
   missing_verdicts:([$rows[].missing_verdicts] | add // 0),
   unreadable_records:$errors,
   valid_until:([$rows[] | select(.final | not) | .checked_at | try (fromdateiso8601) catch 0] | min // 0),
   captain:[$rows[] | select(.actor == "captain") | {task,url,kind,head,reason:(.reason[:240]),hold,
     verdict_freshness:.verdict.freshness,verdict_head:.verdict.head,verdict_source:.verdict.source,checked_at}]};
