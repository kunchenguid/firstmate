#!/usr/bin/env bash
# fm-host-reclaim.sh - report what the Treehouse pools, the no-mistakes
# validation copies and Docker hold on this host, and apply the few removals
# the owner approved for them (decision D5 of the self-cleanup plan).
# It uses no model and no agent session.
#
# Usage:
#   fm-host-reclaim.sh [report]
#       Read-only. One line per area, then one line per Treehouse pool.
#   fm-host-reclaim.sh apply
#       The actions below, one line per removal or refusal, then the report.
#   fm-host-reclaim.sh --help
#
# Report lines (key=value, one physical line each):
#   reclaim area=treehouse state=<ok|unknown|absent> pools=<n> slots=<n>
#     idle=<n> over_keep=<n> bytes=<n|unknown> [reason=<token>]
#   reclaim area=treehouse_pool pool=<dir> state=<ok|unknown> slots=<n>
#     idle=<n> over_keep=<n> [reason=<token>]
#   reclaim area=no_mistakes state=<ok|unknown|absent> bytes=<n|unknown>
#   reclaim area=docker state=<ok|unknown|absent> images=<size> containers=<size>
#     build_cache=<size> volumes=<size>
# Docker sizes are its own reclaimable figures, for example 1.2GB, as
# "docker system df" prints them. state=unknown means a probe failed or ran
# out of time and is never reported as ok; absent means the tool or folder is
# not on this host.
#
# Idle Treehouse copy: Treehouse's own status reads it as available, unleased
# (empty lease_id and lease_holder), with no process inside, inside its real
# two-level <pool>/<slot>/<repo> folder, and its slot carries no Firstmate
# claim (.fm-slot-owner, see fm_treehouse_slot_owner_marker in
# bin/fm-wake-lib.sh). over_keep counts the idle copies beyond the two kept
# per pool.
#
# apply does only this, and nothing else:
#   - Treehouse: in each pool, keeps the two lowest-numbered idle copies and
#     hands each other idle copy to "treehouse destroy <path> --yes", Treehouse's
#     safe removal, which itself refuses a dirty, unmerged, unverified, in-use
#     or leased copy. It never passes --include-unlanded, --include-in-use or
#     --include-leased. Treehouse forces the git worktree removal internally, so
#     immediately before each destroy apply proves, in this order, and keeps the
#     copy on any doubt:
#       1. safe in-pool worktree: canonical non-symlink <pool>/<slot>/<repo>
#          with a regular .git file sharing the pool repo's common git dir
#          (reason=unsafe_path);
#       2. unclaimed: the slot has no .fm-slot-owner file or symlink
#          (reason=claimed);
#       3. clean: "git status --porcelain --untracked-files=all" prints nothing,
#          so only Git-ignored files may remain (reason=dirty, or
#          reason=status_unreadable when the status cannot be read);
#       4. landed: for each remote except one named no-mistakes,
#          "git ls-remote --heads -- <remote>" lists a branch whose hex sha is
#          HEAD or is a local commit HEAD is an ancestor of. Nothing is fetched.
#          A remote that cannot be read is reason=remote_unreadable unless
#          another remote proves HEAD landed; no remote, or no branch reaching
#          HEAD, is reason=not_landed;
#       5. idle: a fresh "treehouse status --json" read still shows the copy
#          available, not leased (no lease_id or lease_holder), with no process
#          (reason=not_idle, or reason=claimed when leased, or
#          reason=status_failed when the read fails);
#       6. post-network re-check: re-verifies path safety, absence of
#          .fm-slot-owner, and clean git status right before destroy.
#     Each copy prints "removed area=treehouse path=<path> forced_by=treehouse"
#     or "kept area=treehouse path=<path> reason=<token>", reason=treehouse_refused
#     when the copy is still on disk after destroy.
#   - Docker: "docker container prune -f" (stopped containers) and
#     "docker builder prune -f" (build cache), each printing
#     "removed area=docker what=<containers|build_cache> reclaimed=<size>".
#     Volumes and images are never removed.
#   - ~/.no-mistakes is report only; its copies are owned separately.
#
# Locations: Treehouse pools are read from ${TREEHOUSE_ROOT:-$HOME}/.treehouse
# (normalized and canonicalized when present) and no-mistakes from
# $HOME/.no-mistakes/worktrees, which FM_RECLAIM_NO_MISTAKES_DIR overrides.
#
# Exit status: 0 the report printed and every apply step that ran finished,
# whatever it found; 1 a Docker prune failed, or an apply-path tool call
# (treehouse status, git status, git ls-remote, treehouse destroy, docker info
# or a Docker prune) ran out of time; 2 usage error. Report-only probes (du,
# docker system df, the report's treehouse status) read unknown and still
# exit 0.
set -u

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

usage() {
  sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

[ "$#" -le 1 ] || { echo "usage: fm-host-reclaim.sh [report|apply] | --help" >&2; exit 2; }
MODE=report
case "${1-report}" in
  --help|-h) usage; exit 0 ;;
  report) ;;
  apply) MODE=apply ;;
  *) echo "usage: fm-host-reclaim.sh [report|apply] | --help" >&2; exit 2 ;;
esac

KEEP=2
TH_ROOT=${TREEHOUSE_ROOT:-$HOME}
while [ "$TH_ROOT" != "/" ] && [ "${TH_ROOT%/}" != "$TH_ROOT" ]; do
  TH_ROOT=${TH_ROOT%/}
done
if [ -n "$TH_ROOT" ] && [ -d "$TH_ROOT" ]; then
  _th_real=$(CDPATH='' cd -- "$TH_ROOT" 2>/dev/null && pwd -P) && TH_ROOT=$_th_real
fi
if [ "$TH_ROOT" = "/" ]; then
  TH_POOLS="/.treehouse"
else
  TH_POOLS="$TH_ROOT/.treehouse"
fi
NM_DIR=${FM_RECLAIM_NO_MISTAKES_DIR:-$HOME/.no-mistakes/worktrees}
RC=0

# bytes_of <dir>: the folder's size in bytes, or unknown.
bytes_of() {
  local kb
  kb=$(fm_run_timed 120 du -sk -- "$1" 2>/dev/null | awk 'NR == 1 { print $1 }') || kb=
  case "$kb" in ''|*[!0-9]*) echo unknown ;; *) echo $((kb * 1024)) ;; esac
}

# timed_rc <pass> <rc>: an apply-path call that ran out of time fails the run.
timed_rc() {
  [ "$1" = apply ] && [ "$2" -eq 124 ] && RC=1
  return 0
}

# slot_claimed <copy-path>: 0 when the slot has a .fm-slot-owner file or symlink.
slot_claimed() {
  local marker
  marker="$(dirname -- "$1")/.fm-slot-owner"
  [ -e "$marker" ] || [ -L "$marker" ]
}

# valid_pool_copy_path <pool-real> <path>: 0 when <path> is a real, non-symlink
# linked-worktree directory at exact two-level <pool-real>/<slot>/<repo> depth
# with no traversal segments or control newlines. Sets VALID_COPY_REAL.
valid_pool_copy_path() {
  local pool_real=$1 p=$2 slot p_real
  VALID_COPY_REAL=''
  [ -n "$pool_real" ] && [ -n "$p" ] || return 1
  case "$p" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$p" in
    *$'\n'*|*$'\r'*) return 1 ;;
  esac
  case "/$p/" in
    */../*|*/./*) return 1 ;;
  esac
  [ -d "$p" ] && [ ! -L "$p" ] || return 1
  slot=$(dirname -- "$p")
  [ -d "$slot" ] && [ ! -L "$slot" ] || return 1
  # A Treehouse copy is a linked git worktree (.git is a regular file, never a
  # directory or symlink), which also prevents targeting a main repo checkout.
  [ -f "$p/.git" ] && [ ! -L "$p/.git" ] || return 1
  p_real=$(CDPATH='' cd -- "$p" 2>/dev/null && pwd -P) || return 1
  [ "$(dirname -- "$(dirname -- "$p_real")")" = "$pool_real" ] || return 1
  case "$p_real" in
    "$pool_real"/*/*) ;;
    *) return 1 ;;
  esac
  VALID_COPY_REAL=$p_real
  return 0
}

# th_status <repo>: sets TH_JSON from "treehouse status --json", run from the
# project's own checkout, never from a slot, so no copy reads as the caller's
# own. Returns the call's status.
th_status() {
  TH_JSON=$(CDPATH='' cd -- "$1" && fm_run_timed 60 treehouse status --json --root "$TH_ROOT" 2>/dev/null)
}

# copy_landed <path>: 0 when a remote other than no-mistakes has a branch that
# is HEAD or contains it; otherwise sets GUARD_REASON and returns 1.
copy_landed() {
  local p=$1 head remotes remote out rc sha _rest unreadable=0
  head=$(fm_run_timed 60 git -C "$p" rev-parse --verify -q HEAD 2>/dev/null)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    timed_rc apply "$rc"
    GUARD_REASON=not_landed
    return 1
  fi
  case "$head" in ''|*[!0-9a-fA-F]*) GUARD_REASON=not_landed; return 1 ;; esac
  [ "${#head}" -eq 40 ] || [ "${#head}" -eq 64 ] || { GUARD_REASON=not_landed; return 1; }
  remotes=$(fm_run_timed 60 git -C "$p" remote 2>/dev/null)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    timed_rc apply "$rc"
    GUARD_REASON=remote_unreadable
    return 1
  fi
  while IFS= read -r remote; do
    [ -n "$remote" ] && [ "$remote" != no-mistakes ] || continue
    out=$(GIT_TERMINAL_PROMPT=0 fm_run_timed 60 git -C "$p" ls-remote --heads -- "$remote" 2>/dev/null)
    rc=$?
    if [ "$rc" -ne 0 ]; then
      timed_rc apply "$rc"
      unreadable=1
      continue
    fi
    while IFS=' '$'\t' read -r sha _rest; do
      case "$sha" in ''|*[!0-9a-fA-F]*) continue ;; esac
      [ "${#sha}" -eq 40 ] || [ "${#sha}" -eq 64 ] || continue
      [ "$sha" = "$head" ] && return 0
      fm_run_timed 60 git -C "$p" cat-file -e "${sha}^{commit}" 2>/dev/null
      rc=$?
      if [ "$rc" -eq 124 ]; then timed_rc apply "$rc"; unreadable=1; continue; fi
      [ "$rc" -eq 0 ] || continue
      fm_run_timed 60 git -C "$p" merge-base --is-ancestor "$head" "$sha" 2>/dev/null
      rc=$?
      [ "$rc" -eq 0 ] && return 0
      if [ "$rc" -eq 124 ]; then timed_rc apply "$rc"; unreadable=1; fi
    done <<< "$out"
  done <<< "$remotes"
  if [ "$unreadable" -eq 1 ]; then GUARD_REASON=remote_unreadable; else GUARD_REASON=not_landed; fi
  return 1
}

# removal_guard <pool-real> <path> <repo> <repo-common>: 0 when the copy is
# proved in-pool, unclaimed, clean, landed, still idle, and still safe,
# unclaimed and clean after network calls; otherwise sets GUARD_REASON and
# returns 1.
removal_guard() {
  local pool_real=$1 p=$2 repo=$3 repo_common=$4 copy_common out rc
  GUARD_REASON=''
  if ! valid_pool_copy_path "$pool_real" "$p"; then GUARD_REASON=unsafe_path; return 1; fi
  copy_common=$(fm_run_timed 60 git -C "$p" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
  rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$copy_common" ]; then timed_rc apply "$rc"; GUARD_REASON=unsafe_path; return 1; fi
  copy_common=$(CDPATH='' cd -- "$copy_common" 2>/dev/null && pwd -P) || { GUARD_REASON=unsafe_path; return 1; }
  if [ "$copy_common" != "$repo_common" ]; then GUARD_REASON=unsafe_path; return 1; fi
  if slot_claimed "$p"; then GUARD_REASON=claimed; return 1; fi
  out=$(fm_run_timed 60 git -C "$p" status --porcelain --untracked-files=all 2>/dev/null)
  rc=$?
  if [ "$rc" -ne 0 ]; then timed_rc apply "$rc"; GUARD_REASON=status_unreadable; return 1; fi
  if [ -n "$out" ]; then GUARD_REASON=dirty; return 1; fi
  copy_landed "$p" || return 1
  th_status "$repo"
  rc=$?
  if [ "$rc" -ne 0 ]; then timed_rc apply "$rc"; GUARD_REASON=status_failed; return 1; fi
  if [ -z "$TH_JSON" ]; then GUARD_REASON=status_failed; return 1; fi
  out=$(printf '%s' "$TH_JSON" | jq -r --arg p "$p" --arg pr "$VALID_COPY_REAL" '
    if type != "array" then "status_failed"
    else
      [.[] | select((.path | type == "string") and (.path == $p or .path == $pr))]
      | if length != 1 then "not_idle"
        else .[0]
          | if .status == "leased" or ((.lease_id // "") != "") or ((.lease_holder // "") != "") then "claimed"
            elif .status == "available" and ((.processes // []) | (type == "array" and length == 0)) then "ok"
            else "not_idle" end
        end
    end' 2>/dev/null) || out=status_failed
  if [ "$out" != ok ]; then
    GUARD_REASON=${out:-status_failed}
    return 1
  fi
  if ! valid_pool_copy_path "$pool_real" "$p"; then GUARD_REASON=unsafe_path; return 1; fi
  if slot_claimed "$p"; then GUARD_REASON=claimed; return 1; fi
  out=$(fm_run_timed 60 git -C "$p" status --porcelain --untracked-files=all 2>/dev/null)
  rc=$?
  if [ "$rc" -ne 0 ]; then timed_rc apply "$rc"; GUARD_REASON=status_unreadable; return 1; fi
  if [ -n "$out" ]; then GUARD_REASON=dirty; return 1; fi
  return 0
}

# pool_idle <pool-dir> <pass>: sets POOL_STATE, POOL_REASON, POOL_REPO,
# POOL_REPO_COMMON, POOL_REAL, POOL_SLOTS and POOL_IDLE (newline list of idle
# copy paths, lowest slot number first).
pool_idle() {
  local pool=$1 pass=$2 pool_real state_paths first repo common json rc candidates raw_idle slot_count=0 kept='' p
  POOL_STATE=unknown POOL_REASON='' POOL_REPO='' POOL_REPO_COMMON='' POOL_REAL='' POOL_SLOTS=0 POOL_IDLE=''
  pool_real=$(CDPATH='' cd -- "$pool" 2>/dev/null && pwd -P) || {
    POOL_REASON=no_readable_slot
    return 0
  }
  POOL_REAL=$pool_real
  if ! jq -e 'type == "object" and (.worktrees | type == "array")' "$pool/treehouse-state.json" >/dev/null 2>&1; then
    POOL_REASON=state_unreadable
    return 0
  fi
  state_paths=$(jq -r '.worktrees[]? | select(.path | (type == "string") and (test("[\r\n]") | not)) | .path' "$pool/treehouse-state.json" 2>/dev/null) || state_paths=''
  first=''
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if valid_pool_copy_path "$pool_real" "$p"; then
      first=$p
      break
    fi
  done <<< "$state_paths"
  if [ -z "$first" ]; then
    if jq -e '(.worktrees | length) == 0' "$pool/treehouse-state.json" >/dev/null 2>&1; then
      POOL_STATE=ok
    else
      POOL_REASON=no_readable_slot
    fi
    return 0
  fi
  common=$(fm_run_timed 60 git -C "$first" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
  rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$common" ]; then
    timed_rc "$pass" "$rc"
    POOL_REASON=repo_missing
    return 0
  fi
  common=$(CDPATH='' cd -- "$common" 2>/dev/null && pwd -P) || common=
  repo=$(dirname -- "$common")
  if [ -z "$common" ] || [ ! -d "$repo" ]; then
    POOL_REASON=repo_missing
    return 0
  fi
  POOL_REPO=$repo
  POOL_REPO_COMMON=$common
  th_status "$repo"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    timed_rc "$pass" "$rc"
    POOL_REASON=status_failed
    return 0
  fi
  json=$TH_JSON
  if [ -z "$json" ] || ! printf '%s' "$json" | jq -e 'type == "array"' >/dev/null 2>&1; then
    POOL_SLOTS=0 POOL_REASON=status_unreadable
    return 0
  fi
  candidates=$(printf '%s' "$json" | jq -r '
    .[] | select((.path | type == "string") and (.path | test("[\r\n]") | not)) | .path' 2>/dev/null) || {
    POOL_SLOTS=0 POOL_REASON=status_unreadable
    return 0
  }
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if valid_pool_copy_path "$pool_real" "$p"; then
      slot_count=$((slot_count + 1))
    fi
  done <<< "$candidates"
  if [ "$slot_count" -eq 0 ]; then
    POOL_SLOTS=0 POOL_REASON=status_unreadable
    return 0
  fi
  POOL_SLOTS=$slot_count
  raw_idle=$(printf '%s' "$json" | jq -r '
    [.[] | select(
      (.path | type == "string") and (.path | test("[\r\n]") | not)
      and .status == "available"
      and ((.lease_id // "") == "")
      and ((.lease_holder // "") == "")
      and ((.processes // []) | (type == "array" and length == 0))
    )]
    | sort_by(.name | tonumber? // 1e9) | .[].path' 2>/dev/null) || {
    POOL_SLOTS=0 POOL_IDLE='' POOL_REASON=status_unreadable
    return 0
  }
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    valid_pool_copy_path "$pool_real" "$p" || continue
    slot_claimed "$p" && continue
    kept+="$p"$'\n'
  done <<< "$raw_idle"
  POOL_IDLE=${kept%$'\n'}
  POOL_STATE=ok
}

count_lines() { [ -n "$1" ] && printf '%s\n' "$1" | grep -c . || echo 0; }

treehouse_pass() {  # <report|apply>
  local pass=$1 pool pools=0 slots=0 idle=0 over=0 state=ok lines='' n o p i
  if [ -L "$TH_POOLS" ]; then
    [ "$pass" = apply ] || echo "reclaim area=treehouse state=unknown pools=0 slots=0 idle=0 over_keep=0 bytes=unknown reason=unsafe_root"
    return 0
  fi
  if [ ! -d "$TH_POOLS" ]; then
    [ "$pass" = apply ] || echo "reclaim area=treehouse state=absent pools=0 slots=0 idle=0 over_keep=0 bytes=0"
    return 0
  fi
  if ! command -v treehouse >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    [ "$pass" = apply ] || echo "reclaim area=treehouse state=unknown pools=0 slots=0 idle=0 over_keep=0 bytes=$(bytes_of "$TH_POOLS") reason=tool_missing"
    return 0
  fi
  for pool in "$TH_POOLS"/*/; do
    pool=${pool%/}
    [ -e "$pool" ] || [ -L "$pool" ] || continue
    if [ -L "$pool" ]; then
      pools=$((pools + 1))
      state=unknown
      [ "$pass" = apply ] || lines+="reclaim area=treehouse_pool pool=$pool state=unknown slots=0 idle=0 over_keep=0 reason=unsafe_path"$'\n'
      continue
    fi
    [ -d "$pool" ] || continue
    if [ -L "$pool/treehouse-state.json" ]; then
      pools=$((pools + 1))
      state=unknown
      [ "$pass" = apply ] || lines+="reclaim area=treehouse_pool pool=$pool state=unknown slots=0 idle=0 over_keep=0 reason=unsafe_path"$'\n'
      continue
    fi
    [ -f "$pool/treehouse-state.json" ] || continue
    pools=$((pools + 1))
    pool_idle "$pool" "$pass"
    n=$(count_lines "$POOL_IDLE")
    o=$((n > KEEP ? n - KEEP : 0))
    if [ "$pass" = apply ] && [ "$POOL_STATE" = ok ] && [ "$o" -gt 0 ]; then
      i=0
      while IFS= read -r p; do
        i=$((i + 1))
        [ "$i" -gt "$KEEP" ] || continue
        if ! removal_guard "$POOL_REAL" "$p" "$POOL_REPO" "$POOL_REPO_COMMON" < /dev/null; then
          echo "kept area=treehouse path=$p reason=$GUARD_REASON"
          continue
        fi
        fm_run_timed 300 treehouse destroy "$p" --yes --root "$TH_ROOT" >/dev/null 2>&1 < /dev/null
        case $? in
          124)
            RC=1
            if [ -e "$p" ]; then
              echo "kept area=treehouse path=$p reason=timed_out"
            else
              echo "removed area=treehouse path=$p forced_by=treehouse"
            fi
            ;;
          *)
            if [ -e "$p" ]; then
              echo "kept area=treehouse path=$p reason=treehouse_refused"
            else
              echo "removed area=treehouse path=$p forced_by=treehouse"
            fi
            ;;
        esac
      done <<< "$POOL_IDLE"
      continue
    fi
    [ "$POOL_STATE" = ok ] || state=unknown
    slots=$((slots + POOL_SLOTS)) idle=$((idle + n)) over=$((over + o))
    lines+="reclaim area=treehouse_pool pool=$pool state=$POOL_STATE slots=$POOL_SLOTS idle=$n over_keep=$o${POOL_REASON:+ reason=$POOL_REASON}"$'\n'
  done
  [ "$pass" = apply ] && return 0
  echo "reclaim area=treehouse state=$state pools=$pools slots=$slots idle=$idle over_keep=$over bytes=$(bytes_of "$TH_POOLS")"
  printf '%s' "$lines"
}

no_mistakes_report() {
  if [ ! -d "$NM_DIR" ]; then
    echo "reclaim area=no_mistakes state=absent bytes=0"
    return 0
  fi
  local b
  b=$(bytes_of "$NM_DIR")
  if [ "$b" = unknown ]; then
    echo "reclaim area=no_mistakes state=unknown bytes=unknown"
  else
    echo "reclaim area=no_mistakes state=ok bytes=$b"
  fi
}

docker_report() {
  local df img con bc vol
  if ! command -v docker >/dev/null 2>&1; then
    echo "reclaim area=docker state=absent images=0B containers=0B build_cache=0B volumes=0B"
    return 0
  fi
  if ! command -v jq >/dev/null 2>&1 \
    || ! df=$(fm_run_timed 60 docker system df --format '{{json .}}' 2>/dev/null) || [ -z "$df" ] \
    || ! printf '%s\n' "$df" | jq -e 'type == "object"' >/dev/null 2>&1; then
    echo "reclaim area=docker state=unknown images=unknown containers=unknown build_cache=unknown volumes=unknown"
    return 0
  fi
  get() {
    local v
    v=$(printf '%s\n' "$df" | jq -r --arg t "$1" 'select(.Type == $t) | .Reclaimable // empty' 2>/dev/null | awk 'NR == 1 { print $1 }')
    echo "${v:-unknown}"
  }
  img=$(get Images)
  con=$(get Containers)
  bc=$(get 'Build Cache')
  vol=$(get 'Local Volumes')
  if [ "$img" = unknown ] && [ "$con" = unknown ] && [ "$bc" = unknown ] && [ "$vol" = unknown ]; then
    echo "reclaim area=docker state=unknown images=unknown containers=unknown build_cache=unknown volumes=unknown"
    return 0
  fi
  echo "reclaim area=docker state=ok images=$img containers=$con build_cache=$bc volumes=$vol"
}

docker_apply() {
  command -v docker >/dev/null 2>&1 || return 0
  local what out rc reclaimed
  fm_run_timed 30 docker info >/dev/null 2>&1
  rc=$?
  if [ "$rc" -ne 0 ]; then
    timed_rc apply "$rc"
    echo "kept area=docker what=all reason=docker_unavailable"
    return 0
  fi
  for what in containers build_cache; do
    case "$what" in
      containers) out=$(fm_run_timed 300 docker container prune -f 2>&1); rc=$? ;;
      build_cache) out=$(fm_run_timed 600 docker builder prune -f 2>&1); rc=$? ;;
    esac
    if [ "$rc" -eq 0 ]; then
      reclaimed=$(printf '%s\n' "$out" | awk '
        /^Total reclaimed space:[[:space:]]*/ { sub(/^Total reclaimed space:[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); val = $0 }
        /^Total:[[:space:]]*/ { if (val == "") { sub(/^Total:[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); fallback = $0 } }
        END { if (val != "") print val; else if (fallback != "") print fallback; else print "unknown" }
      ')
      echo "removed area=docker what=$what reclaimed=${reclaimed:-unknown}"
    else
      RC=1
      if [ "$rc" -eq 124 ]; then
        echo "kept area=docker what=$what reason=timed_out"
      else
        echo "kept area=docker what=$what reason=prune_failed"
      fi
    fi
  done
}

if [ "$MODE" = apply ]; then
  treehouse_pass apply
  docker_apply
fi
treehouse_pass report
no_mistakes_report
docker_report
exit "$RC"
