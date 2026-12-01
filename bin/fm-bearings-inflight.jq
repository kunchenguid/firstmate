# Projection only: canonical snapshot owns dependency and current-state truth.
# Payload and presentation thresholds belong to fm-bearings-board.sh's header.
def epoch:
  if type == "number" then .
  elif type == "string" then try (if length == 10 then . + "T00:00:00Z" else . end | fromdateiso8601) catch null
  else null end;
# Hold options share the recorded question text (e.g. "A. Trial it B. Wait").
# An unlabelled question stays freeform; never manufacture a choice.
def recorded_options:
  [match("(?:^|\\s)(?<key>[A-Z]|[0-9]+)[.):]\\s+(?<label>.+?)(?=\\s+(?:[A-Z]|[0-9]+)[.):]\\s+|$)"; "gs")
   | (.captures | map(.string)) as $o | {value:($o[0] | ascii_downcase),label:$o[1]}];
def task_title:
  (.title // "") | if length == 0 then "Work awaiting a description" else . end;
# $merge_access maps "host/owner/repo" to the authenticated user's repository
# permission (fm-bearings-board.sh owns the lookup). Only a recorded read-only
# permission withholds the merge card; an unlisted repository keeps it.
def owner_merge_only:
  ([capture("^https://(?<h>[^/]+)/(?<o>[^/]+)/(?<r>[^/]+)/pull/[0-9]+")] | first) as $pr
  | $pr != null and ($merge_access["\($pr.h)/\($pr.o)/\($pr.r)" | ascii_downcase] | IN("READ", "TRIAGE", "NONE"));
. as $snapshot
| (.generated | fromdateiso8601) as $now
# The board's day is the home's local date, the same date tasks-axi holds use.
| (.today // .generated[:10]) as $today
| [.backlog.records[]? | select(.structured)] as $records
| (reduce $records[] as $r ({}; .[$r.id] = $r)) as $by_id
| (reduce .tasks[]? as $t ({}; .[$t.id] = $t)) as $workers
# Translate references using recorded titles, never expose routing identifiers.
| def plain:
    # Replace identifier tokens once, never substrings or newly inserted titles.
    # A bare word such as "service" is already plain language, not a slug, and
    # an id inside a branch name or path (fm/<id>, data/<id>/) stays as written.
    [scan("[A-Za-z0-9._/-]+|[^A-Za-z0-9._/-]+")
      | if test("[._-]") and (test("/") | not) and $by_id[.] != null then ($by_id[.] | task_title) else . end]
    | join("")
    | gsub("https?://[^[:space:]]+"; "the linked work")
    | gsub("\\bneeds-decision\\b"; "needs your decision")
    | gsub("\\bblocked\\b"; "waiting")
    | gsub("\\bpaused\\b"; "waiting")
    | gsub("\\bworktree\\b"; "local copy")
    | gsub("\\bcrewmate\\b"; "worker");
# Keep current work, today's completions, and every recorded predecessor so a
# finished prerequisite remains attached to the chain it enabled.
# Visit each id once in each direction, including shared prerequisites and cycles.
def reachable($roots; $edges):
    {frontier:($roots | unique), seen:{}}
    | until(.frontier == [];
        .seen += (.frontier | INDEX(.))
        | .seen as $seen
        | .frontier = ([.frontier[] as $id | $edges[$id][]? | select($seen[.] == null)] | unique))
    | .seen | keys;
(reduce $records[] as $r ({}; .[$r.id] = ($r.blocked_by_ids // []))) as $parents
| (reduce $records[] as $r ({}; reduce $r.blocked_by_ids[]? as $id (.; .[$id] += [$r.id]))) as $children
| [$records[] | select(.state == "in_flight" or .hold_kind != null or
    ((.completion.date // .done // .merged // .reported // "")[:10] == $today)) | .id] as $roots
| reachable(reachable($roots; $children); $parents) as $included
| [$included[] as $id
    | ($by_id[$id] // {id:$id,title:"Earlier work (details unavailable)",state:"unknown"}) as $r
    | ($workers[$id] // {}) as $t
    | ($t.current_state.state // "unknown") as $current
    | ($t.paths.status_log.state_period // {}) as $period
    | ($r.state == "done") as $finished
    | (($r.unresolved_blocker_ids // []) | length > 0) as $dependent
    | (($r.hold_until // "") > $today) as $dated
    | (if $finished then "finished"
       elif $dated then "dated"
       elif $dependent then "dependent"
       elif $r.hold_kind != null then "waiting"
       elif $current == "working" then "working"
       elif $r.state == "unknown" or ($r.state == "in_flight" and $current == "unknown") then "unknown"
       else "waiting" end) as $state
    | (if $finished then (if $period.state == "done" then $period.since else ($r.completion.date // $r.done // $r.merged // $r.reported) end)
       elif $r.hold_kind != null then $r.hold_set
       elif ($state == "working" and $period.state == "working")
         or ($state == "waiting" and (["paused","blocked","needs-decision","done","failed"] | index($period.state)) != null
             and ($current == $period.state or ($current == "parked" and $period.state == "needs-decision")))
       then $period.since
       elif $r.state == "queued" then $r.since
       else null end) as $stamp
    | ($stamp | epoch) as $since
    | {id:$id,title:($r | task_title | plain),repo:($r.repo // null),state:$state,
       deps:($r.blocked_by_ids // []),until:(if $dated and ($finished | not) then $r.hold_until else null end),
       since_precision:(if ($stamp | type) == "string" and ($stamp | length) == 10 then "day" else "second" end),
       since:(if $since != null and $since <= $now then $since else null end),
       detail:(if $current == "done" and ($finished | not) then "Work finished; awaiting close-out"
               elif $current == "failed" then "Work needs attention"
               elif $state == "unknown" then "Current progress is unavailable"
               elif $r.state == "queued" and ($dependent or $dated | not) and $r.hold_kind == null then "Waiting to start"
               else "" end)}] as $items
# A live hold is the captain's decision only when its recorded question carries
# at least two answer choices; any other live hold is Firstmate's own recheck.
| [$records[] | select(.hold_bucket == "live")
    | {id, title:(task_title | plain), question:((.hold_reason // "What should happen next?") | plain), until:(.hold_until // null),
       choices:((.hold_reason // "") | recorded_options | length)}] as $live
| [$live[] | select(.choices >= 2) | del(.choices)] as $needs
| [$live[] | select(.choices < 2) | {id,title,reason:.question}] as $rechecks
| ([$snapshot.tasks[]? as $t
    | $by_id[$t.id] as $r
    | $t.paths.status_log as $log
    | select($t.kind == "ship" and $t.yolo != "on" and $r.state == "in_flight"
             and $r.hold_bucket == "live"
             and $t.pr.source == "meta"
             and ($t.pr.url // "" | startswith("https://"))
             and $t.current_state.state == "done"
             and $log.state_period.state == "done"
             and ($log.activity.note == ("PR " + $t.pr.url + " checks green")))
    | {id:$t.id,key:("merge." + $t.id),type:"merge",repo:$r.repo,title:($r | task_title | plain),
       question:"Merge this pull request?",detail:"Worker reported green checks",pr_url:$t.pr.url,
       since:$log.activity.at,options:[{value:"merge",label:"Merge now"},{value:"hold",label:"Hold for now"},
         {value:"tomorrow",label:"Not now, ask tomorrow"}]}]) as $green
# A merge card needs a live captain hold, which the merge ruling's
# `answer --release` records, and a reconciled current state of done; an old
# green report alone is history. A green PR only the repository owner can
# merge stays in Underway, never a card.
| [$green[] | select(.pr_url | owner_merge_only) | .id] as $owner_merges
| [$green[] | select(.pr_url | owner_merge_only | not)] as $merges
| ($merges + [$needs[] as $q | $by_id[$q.id] as $r
    | select(all($merges[]; .id != $q.id))
    | {id:$q.id,key:$q.id,type:"decision",repo:($r.repo // null),title:$q.title,question:$q.question,
       since:($r.hold_set | epoch),options:(($r.hold_reason // $q.question) | recorded_options),
       close:(if $r.kind == "captain" then "done" else "release" end)}]) as $calls
| [.tasks[]? as $t
   | ($by_id[$t.id] // {}) as $r
   | select($t.kind != "secondmate" and $r.state != "done")
   | ($t.paths.status_log // {}) as $log
   | ($t.current_state.state // "unknown") as $current
   | ($log.state_period.state // "") as $reported
   | (if $current == "unknown" then $reported else $current end) as $state
   | ($owner_merges | index($t.id) != null) as $owner_merge
   | {id:$t.id,title:(($r.title // ($t.id | gsub("[-_]"; " "))) | plain),
      repo:($r.repo // ($t.project | if type == "string" then split("/") | map(select(length > 0)) | last else null end)),
      model:($t.model // null),harness:$t.harness,
      state:(if any($calls[]; .id == $t.id) then "Needs you"
             elif $owner_merge then "Waiting"
             elif $state == "working" then "Working"
             elif $state == "paused" then "Paused"
             elif $state == "done" then "Ready"
             elif $state == "failed" then "Failed"
             elif $state == "blocked" or $state == "parked" or $state == "needs-decision" then "Waiting"
             else "Checking status" end),
      last_reported:($current == "unknown" and $reported != ""),
      doing:(if $owner_merge then "Checks green; waiting on the repository owner to merge"
             else ($log.activity.note // $log.last_event.note // "") | plain end),
      at:($log.activity.at // null), promised:(if $state == "paused" then $log.promised else null end),
      answered:$log.answered,lines:($log.lines // []),
      pr_url:($t.pr.url | if type == "string" and startswith("https://") then . else null end)}] as $tiles
# The backlog keeps its most recent completions; list them newest first.
| ([$records | to_entries[] | .value as $r | select($r.state == "done")
    | {order:.key,id:$r.id,title:($r | task_title | plain),repo:($r.repo // null),
       verb:$r.completion.verb,date:(($r.completion.date // "")[:10] | if length == 10 then . else null end),
       pr_url:($r.pr_url | if type == "string" and startswith("https://") then . else null end)}]
   | sort_by([(.date // ""), -.order]) | reverse | map(del(.order))) as $landed
# Charted Next lists queued work that can start: not held, nothing unfinished
# before it. Every other open queued or held row without an Underway worker
# stays listed once, not dispatchable, with its recorded wait: unfinished
# predecessors, a future hold date, an aged deferral, or the hold reason.
| [$tiles[].id] as $tile_ids
| [$records[] | .id as $id | select(.state != "done" and (.state == "queued" or .hold_kind != null)
      and ($tile_ids | index($id) | not))
    | ((.unresolved_blocker_ids // []) | length == 0) as $clear
    | ($clear and .state == "queued" and .hold_kind == null) as $ready
    | {id,repo:(.repo // null),title:(task_title | plain),dispatchable:$ready,
       reason:(if $ready then ""
               elif ($clear | not) then "Waiting on " + ([.unresolved_blocker_ids[] | ($by_id[.] // {title:"earlier work"}) | task_title | plain] | join(", "))
               elif (.hold_until // "") > $today then "Until " + .hold_until + ((.hold_reason // "") | if . == "" then "" else ": " + plain end)
               elif .hold_bucket == "aged" then "Parked: " + ((.hold_reason // "no reason recorded") | plain)
               else (.hold_reason // "Held") | plain end),
       filed:(.since | if type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$") then . else null end)}] as $charted
| {generated:$snapshot.generated,today:$today,items:$items,needs_you:$needs,rechecks:$rechecks,
   workers:$tiles,calls:$calls,landed:$landed,charted:$charted,
   local_ids:([$records[].id] + [.tasks[]? | select(.kind != "secondmate") | .id] | unique)}
