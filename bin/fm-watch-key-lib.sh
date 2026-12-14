#!/usr/bin/env bash
# Shared watcher marker identity. Source this library, then call window_key
# with one backend endpoint to obtain its filename suffix.
#
# Every per-window watcher marker consumes this ONE derivation. SHA-256 of the
# endpoint bytes with a `v3.` prefix bounds the suffix to 67 ASCII bytes, leaving
# room for marker prefixes within a 255-byte filename. The dot cannot occur in a
# legacy key; legacy and v2 evidence is ignored, never migrated or revived.
# Identity depends only on endpoint bytes, never on other recorded windows.
# docs/configuration.md's watcher-marker upgrade note owns the intentional
# one-time cache reset and its notification-only effects.
#
# watcher_endpoint_marker_families is the single owner of which marker families
# belong to an endpoint; watcher_endpoint_markers and
# watcher_endpoint_markers_clear consume it. A family is endpoint state, so it
# leaves the ledger with the task record that named the endpoint:
# bin/fm-backlog-transition-lib.sh retires it when that record is removed, and
# fm-watch.sh drops it for an endpoint whose record is gone. Task-keyed markers
# (every .subsuper-* filename and .paused-overdue-*) and non-marker STATE files
# are outside these families and are never cleared by them.
#
# Obsolete markers are not garbage-collected automatically. For optional cleanup,
# stop both the watcher and away daemon, then archive the obsolete files outside
# STATE (or remove the reviewed files). Limit this to the families
# watcher_endpoint_marker_families prints. Preserve every current filename
# containing -v3.; only legacy/v2 suffixes in those families are obsolete.
# Do not bulk-clear STATE: task records, wake queues, and task-keyed markers - the
# .subsuper-* family and the watcher's pause-episode .signal-paused-<task> - are
# outside this cleanup. Leaving obsolete files in place is safe.
window_key() {  # <window>
  local digest
  if command -v shasum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | shasum -a 256)
  else
    digest=$(printf '%s' "$1" | sha256sum)
  fi
  printf 'v3.%s' "${digest%% *}"
}

# watcher_endpoint_marker_families: every per-endpoint watcher marker family, as
# bare `.<family>-` prefixes, one per line.
watcher_endpoint_marker_families() {
  cat <<'EOF'
.hash-
.count-
.stale-
.stale-since-
.churn-since-
.dead-reported-
.wedge-escalations-
.wedge-permanent-
.wedge-terminal-queued-
.wedge-rollback-failed-
.paused-
.paused-rechecked-
.paused-resurfaced-
.waiting-resurfaced-
.writing-since-
.writing-resurfaced-
.validating-since-
.validating-resurfaced-
.guard-deferrals-
.model-stream-episode-
EOF
}

# watcher_endpoint_markers: every marker path this state directory holds for one
# endpoint, one per line, whether or not the file exists.
watcher_endpoint_markers() {  # <state> <endpoint>
  local state=$1 endpoint=$2 key family
  [ -n "$endpoint" ] || return 0
  key=$(window_key "$endpoint")
  while IFS= read -r family; do
    [ -n "$family" ] || continue
    printf '%s/%s%s\n' "${state%/}" "$family" "$key"
  done < <(watcher_endpoint_marker_families)
}

# watcher_endpoint_markers_clear: retire every per-endpoint marker for one
# endpoint. Best effort by contract: a marker that cannot be removed is left for
# the next attempt and reported through the return status, so a caller's own
# cleanup never fails on marker hygiene. Task-keyed markers are never touched.
watcher_endpoint_markers_clear() {  # <state> <endpoint>
  local path rc=0
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    rm -f -- "$path" 2>/dev/null || rc=1
  done < <(watcher_endpoint_markers "$1" "$2")
  return "$rc"
}
