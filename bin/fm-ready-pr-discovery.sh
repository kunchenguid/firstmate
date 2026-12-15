#!/usr/bin/env bash
# fm-ready-pr-discovery.sh - read-only discovery of no-mistakes runs parked
# with a PR ready, across every project registered in this home.
#
# Usage:
#   fm-ready-pr-discovery.sh [--json|--compact]
#
# On each heartbeat the supervisor needs to see validation runs that finished
# their substantive work and now wait only on a human merge or gate decision,
# including runs no firstmate task ever owned (for example a direct session in
# a project's own checkout). This script enumerates, for every name in
# data/projects.md that has a local clone under projects/, the live runs in
# that clone's no-mistakes gate, plus the live runs of every other gate repo
# with the same upstream (another checkout of the project, such as the
# captain's own working copy, read from the state database read-only), and
# reports the ones parked at the ci step with a PR ready ("PR ready,
# monitoring") or parked at an approval gate.
#
# It reuses only the read-only no-mistakes axi listing/status/log interfaces
# (bin/fm-nm-run-lib.sh's bounded checked calls). It never merges, marks a PR
# ready, responds to a run, or changes any project; merging stays with the
# existing guarded merge path and each repo's registered posture.
#
# Output (compact, the default): one line per discovered run, plus one line
# per unreadable repo, so a heartbeat or decision batch can consume it as-is:
#   ready-pr: repo=<name> branch=<branch> pr=<url|-> head=<sha> waited=<dur> owned=<yes|no> kind=<ci-ready|gate> gate=<step|-> checks=<green|no-checks|-> run=<id>
# waited is the run's age since creation (decoded from its ULID id), not the
# time since it became ready; checks distinguishes a verified PR (green) from
# one no check ever verified (no-checks, still merge-ready by declaration).
#   ready-pr-unreadable: repo=<name> reason=<text>
# With --json it prints one object:
#   {schema:"fm-ready-pr-discovery.v1",generated_epoch,runs[],unreadable[],warnings[]}
#   runs[]: {repo,gate_repo,branch,pr,head,run_id,kind,gate,waited_seconds,owned,owner_task}
# A truncated overview (count: <shown> of <total>) is completed from the
# no-mistakes state database read-only. A repo whose gate cannot be read,
# whose truncated inventory cannot be completed, or that the overall budget
# cut short is reported in unreadable[], never skipped silently; runs already
# read are still listed. Owned means a state/<id>.meta record names the run's branch (or
# its PR URL); anything else is flagged owned=no (an orphan).
#
# FM_READY_PR_NOW (epoch seconds) and FM_READY_PR_NM_TIMEOUT (per-call bound,
# default 5) exist for tests. FM_HOME and the FM_*_OVERRIDE variables select
# the home exactly as in bin/fm-heartbeat.sh.
set -u

_RPR_DIR=${BASH_SOURCE[0]%/*}
[ "$_RPR_DIR" != "${BASH_SOURCE[0]}" ] || _RPR_DIR=.
case "$_RPR_DIR" in
  /*)
    case "$_RPR_DIR" in
      */.|*/..|*/./*|*/../*) SCRIPT_DIR="$(cd -- "$_RPR_DIR" && pwd)" ;;
      *) SCRIPT_DIR=${_RPR_DIR%/} ;;
    esac ;;
  *) SCRIPT_DIR="$(cd -- "$_RPR_DIR" && pwd)" ;;
esac
unset _RPR_DIR
FM_ROOT="${FM_ROOT_OVERRIDE:-${SCRIPT_DIR%/*}}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
NM_TIMEOUT=${FM_READY_PR_NM_TIMEOUT:-5}
case "$NM_TIMEOUT" in ''|*[!0-9]*|0) NM_TIMEOUT=5 ;; esac
NOW=${FM_READY_PR_NOW:-${EPOCHSECONDS:-$(date +%s)}}
case "$NOW" in ''|*[!0-9]*) NOW=${EPOCHSECONDS:-$(date +%s)} ;; esac

MODE=compact
case "${1:-}" in
  '') ;;
  --json) MODE=json ;;
  --compact) MODE=compact ;;
  -h|--help) sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac
[ "$#" -le 1 ] || { echo 'fm-ready-pr-discovery: too many arguments' >&2; exit 2; }

command -v jq >/dev/null 2>&1 || { echo 'fm-ready-pr-discovery: jq is required' >&2; exit 1; }

DISCOVERY_START=${EPOCHSECONDS:-$(date +%s)}
if [ -n "${FM_NM_PASS_SNAPSHOT_FILE:-}" ] \
  && [ "${FM_CREW_STATE_NO_SNAPSHOT:-0}" != 1 ] \
  && [ ! -f "$CONFIG/nm-home-resolver" ] \
  && [ -r "$SCRIPT_DIR/fm-nm-snapshot.py" ]; then
  _rpr_ttl=${FM_NM_SNAPSHOT_TTL:-5}
  _rpr_ttl_ok=1
  case "$_rpr_ttl" in
    ''|-*|*[!0-9.]*|*.*.*) _rpr_ttl_ok=0 ;;
  esac
  case "${_rpr_ttl//0/}" in
    ''|'.') _rpr_ttl_ok=0 ;;
  esac
  if [ "$_rpr_ttl_ok" -eq 1 ]; then
    # Relative NM_HOME resolves per-clone in fm_nm_state_db; only use the single-DB fast path when NM_HOME is empty or absolute.
    _rpr_nm_root=${NM_HOME:-$HOME/.no-mistakes}
    case "$_rpr_nm_root" in
      /*)
        _rpr_db="$_rpr_nm_root/state.sqlite"
        if [ -f "$_rpr_db" ] && [ -r "$_rpr_db" ]; then
          _rpr_tbin=''
          if [ "${FM_TIMEOUT_MECHANISM_OVERRIDE:-}" != bash ]; then
            _rpr_tbin=$(type -P timeout 2>/dev/null || type -P gtimeout 2>/dev/null || true)
          fi
          if [ -n "$_rpr_tbin" ] && [ -x "$_rpr_tbin" ]; then
            _rpr_fast_out=$("$_rpr_tbin" -k 1 "$NM_TIMEOUT" python3 "$SCRIPT_DIR/fm-nm-snapshot.py" ready-pr-discover \
              "$MODE" "$NOW" "$DATA" "$PROJECTS" "$STATE" \
              "$FM_NM_PASS_SNAPSHOT_FILE" "$_rpr_db" \
              "${FM_NM_SNAPSHOT_SCHEMA_VERSION:-3}" "${FM_NM_SQLITE_USER_VERSION:-0}" "$_rpr_ttl" "$DISCOVERY_START" "$NM_TIMEOUT" "${FM_READY_PR_TIMEOUT:-0}" 2>/dev/null) \
              && {
                [ -z "$_rpr_fast_out" ] || printf '%s\n' "$_rpr_fast_out"
                exit 0
              }
          fi
        fi
        ;;
    esac
  fi
fi

# shellcheck source=bin/fm-nm-run-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-nm-run-lib.sh"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-ready-pr-discovery.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT
: > "$WORK/runs.jsonl"
: > "$WORK/unreadable.jsonl"
: > "$WORK/warnings"

note_warning() { printf '%s\n' "$1" >> "$WORK/warnings"; }
note_unreadable() {  # <repo> <reason>
  jq -nc --arg repo "$1" --arg reason "$2" '{repo:$repo,reason:$reason}' >> "$WORK/unreadable.jsonl"
}

# Registered project names, one per line, in registry order.
registry_names() {
  local line rest
  [ -f "$DATA/projects.md" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "- "*)
        rest=${line#"- "}
        case "$rest" in
          *" ["*) printf '%s\n' "${rest%% \[*}" ;;
          *" - "*) printf '%s\n' "${rest%% - *}" ;;
          *) printf '%s\n' "$rest" ;;
        esac
        ;;
    esac
  done < "$DATA/projects.md"
}

# Live (pending/running) overview rows as TSV: id, branch, status, head, pr.
overview_live_rows() {  # <overview-toon>
  printf '%s\n' "$1" | awk '
    function scalar(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); if (s ~ /^".*"[ \t]*$/) { sub(/^"/, "", s); sub(/"[ \t]*$/, "", s) } return s }
    function row_fields(s, f,    i, ch, n, quoted, escaped) {
      for (i in f) delete f[i]
      n = 1; f[n] = ""
      for (i = 1; i <= length(s); i++) {
        ch = substr(s, i, 1)
        if (escaped) { f[n] = f[n] ch; escaped = 0 }
        else if (quoted && ch == "\\") escaped = 1
        else if (ch == "\"") quoted = !quoted
        else if (!quoted && ch == ",") { n++; f[n] = "" }
        else f[n] = f[n] ch
      }
      for (i = 1; i <= n; i++) f[i] = scalar(f[i])
      return n
    }
    /^runs\[[0-9]+\]\{id,branch,status,head,pr\}:$/ { inrows = 1; next }
    inrows && /^[ \t]+/ {
      n = row_fields($0, f)
      if (n == 5 && (f[3] == "running" || f[3] == "pending")) printf "%s\t%s\t%s\t%s\t%s\n", f[1], f[2], f[3], f[4], f[5]
      next
    }
    inrows { inrows = 0 }
  '
}

# Creation epoch decoded from a ULID run id (first 10 Crockford base32 chars
# are a millisecond timestamp). Prints nothing for a non-ULID id.
ulid_epoch() {  # <run-id>
  local id=${1:0:10} value=0 i ch digit
  [ "${#id}" -eq 10 ] || return 0
  for ((i = 0; i < 10; i++)); do
    ch=${id:i:1}
    case "$ch" in
      [0-9]) digit=$ch ;;
      A) digit=10 ;; B) digit=11 ;; C) digit=12 ;; D) digit=13 ;; E) digit=14 ;;
      F) digit=15 ;; G) digit=16 ;; H) digit=17 ;; J) digit=18 ;; K) digit=19 ;;
      M) digit=20 ;; N) digit=21 ;; P) digit=22 ;; Q) digit=23 ;; R) digit=24 ;;
      S) digit=25 ;; T) digit=26 ;; V) digit=27 ;; W) digit=28 ;; X) digit=29 ;;
      Y) digit=30 ;; Z) digit=31 ;;
      *) return 0 ;;
    esac
    value=$((value * 32 + digit))
  done
  printf '%s\n' $((value / 1000))
}

# Owning task id for a branch/PR from state/*.meta, or empty.
owner_for() {  # <branch> <pr>
  local branch=$1 pr=$2 meta line b p base
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    b=''; p=''
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        branch=*) [ -n "$b" ] || b=${line#branch=} ;;
        pr=*) [ -n "$p" ] || p=${line#pr=} ;;
      esac
    done < "$meta"
    if [ -n "$branch" ] && [ "$b" = "$branch" ]; then
      base=${meta##*/}
      printf '%s\n' "${base%.meta}"
      return 0
    fi
    if [ -n "$pr" ] && [ "$p" = "$pr" ]; then
      base=${meta##*/}
      printf '%s\n' "${base%.meta}"
      return 0
    fi
  done
  return 0
}

# ci log verdict for a run (fm_nm_ci_log_state in bin/fm-nm-run-lib.sh owns the
# marker rule and verdict words): green and no-checks mean only merge is awaited.
ci_log_state() {  # <clone> <run-id>
  local log=''
  if [ -n "${RPR_PRELOAD_DIR:-}" ] \
    && [ -f "$RPR_PRELOAD_DIR/run.$2.ci_log.ok" ] \
    && [ -f "$RPR_PRELOAD_DIR/run.$2.meta" ] \
    && [ "$(< "$RPR_PRELOAD_DIR/run.$2.meta")" = "${1}	$(fm_nm_state_db "$1")" ]; then
    log=$(< "$RPR_PRELOAD_DIR/run.$2.ci_log")
  else
    log=$(fm_nm_run_checked "$1" "$NM_TIMEOUT" axi logs --step ci --run "$2" --full 2>/dev/null) || log=''
  fi
  fm_nm_ci_log_state "$log"
}

# 0 when the optional overall discovery budget (FM_READY_PR_TIMEOUT seconds)
# has less than two bounded calls (2 x NM_TIMEOUT) left, checked before every
# repo (overview plus inventory read) and every live run (status plus ci log),
# so the sweep ends inside the budget. Callers bound the
# whole sweep with this, so a slow fleet degrades to partial results plus
# unreadable entries for what was not read instead of no output at all.
DISCOVERY_START=${EPOCHSECONDS:-$(date +%s)}
discovery_expired() {
  case "${FM_READY_PR_TIMEOUT:-}" in ''|*[!0-9]*|0) return 1 ;; esac
  [ $(( ${EPOCHSECONDS:-$(date +%s)} - DISCOVERY_START + 2 * NM_TIMEOUT )) -ge "$FM_READY_PR_TIMEOUT" ]
}

# Every live run of the gate repo named by the overview's `repo:` line, read
# from the no-mistakes state database read-only (the same inventory
# fm_nm_select_run in bin/fm-nm-run-lib.sh reads for a capped overview), as
# TSV rows id, branch, status, head, pr (empty). Fails when the inventory
# cannot be read.
state_db_live_rows() {  # <clone> <gate-repo-path>
  fm_nm_bounded "$1" "$NM_TIMEOUT" python3 - "$2" "$(fm_nm_state_db "$1")" 2>/dev/null <<'PY'
import os
import re
import sqlite3
import sys
from contextlib import closing
from pathlib import Path

repo_path, database = sys.argv[1:]
if not os.path.isabs(repo_path):
    sys.exit(1)
try:
    with closing(sqlite3.connect(Path(database).as_uri() + "?mode=ro", uri=True, timeout=30)) as db:
        db.execute("BEGIN")
        repo = db.execute("SELECT id FROM repos WHERE working_path = ?", (repo_path,)).fetchall()
        if len(repo) != 1:
            sys.exit(1)
        rows = db.execute(
            "SELECT id, branch, status, head_sha FROM runs WHERE repo_id = ? "
            "AND status IN ('pending', 'running') ORDER BY created_at DESC, id DESC", (repo[0][0],)
        ).fetchall()
except (OSError, sqlite3.Error):
    sys.exit(1)
for row in rows:
    if (not all(isinstance(value, str) for value in row)
            or not re.fullmatch(r"[A-Za-z0-9_-]+", row[0]) or re.search(r"[\t\n]", row[1])
            or not re.fullmatch(r"[a-fA-F0-9]{7,40}", row[3])):
        sys.exit(1)
for row in rows:
    print("\t".join(row) + "\t")
PY
}

# Live runs of every other gate repo that shares the clone gate's upstream,
# read from the state database read-only, as TSV rows working_path, id,
# branch, status, head. no-mistakes keys gates by working path, so a run a
# direct session starts in another checkout of the same project (for example
# the captain's own working copy) lives in a separate gate repo. Gate repos
# at another home's projects/<name> clone are excluded: that home supervises
# them. Prints nothing when no state database exists; fails when it cannot be
# read or the clone's gate repo is not recorded in it.
sibling_live_rows() {  # <clone> <gate-repo-path> <name>
  local database
  database=$(fm_nm_state_db "$1")
  [ -f "$database" ] || return 0
  fm_nm_bounded "$1" "$NM_TIMEOUT" python3 - "$2" "$3" "$database" 2>/dev/null <<'PY'
import os
import re
import sqlite3
import sys
from contextlib import closing
from pathlib import Path

repo_path, name, database = sys.argv[1:]
if not os.path.isabs(repo_path):
    sys.exit(1)
try:
    with closing(sqlite3.connect(Path(database).as_uri() + "?mode=ro", uri=True, timeout=30)) as db:
        db.execute("BEGIN")
        repo = db.execute("SELECT upstream_url FROM repos WHERE working_path = ?", (repo_path,)).fetchall()
        if len(repo) != 1:
            sys.exit(1)
        rows = db.execute(
            "SELECT repos.working_path, runs.id, runs.branch, runs.status, runs.head_sha FROM runs "
            "JOIN repos ON repos.id = runs.repo_id WHERE repos.upstream_url = ? AND repos.working_path != ? "
            "AND runs.status IN ('pending', 'running') "
            "ORDER BY repos.working_path, runs.created_at DESC, runs.id DESC",
            (repo[0][0], repo_path),
        ).fetchall()
except (OSError, sqlite3.Error):
    sys.exit(1)
for row in rows:
    if (not all(isinstance(value, str) for value in row) or not os.path.isabs(row[0])
            or re.search(r"[\t\n]", row[0]) or not re.fullmatch(r"[A-Za-z0-9_-]+", row[1])
            or re.search(r"[\t\n]", row[2]) or not re.fullmatch(r"[a-fA-F0-9]{7,40}", row[4])):
        sys.exit(1)
for row in rows:
    if not row[0].endswith("/projects/" + name):
        print("\t".join(row))
PY
}

RPR_PRELOAD_DIR=
ready_pr_preload_batch() {  # names...
  local idx=0 name clone db_path batch_in=''
  RPR_PRELOAD_DIR=
  [ -n "${FM_NM_PASS_SNAPSHOT_FILE:-}" ] || return 0
  [ "${FM_CREW_STATE_NO_SNAPSHOT:-0}" != 1 ] || return 0
  fm_nm_snapshot_ttl_positive || return 0
  [ -r "${FM_NM_SNAPSHOT_PY:-}" ] || return 0
  [ ! -f "$CONFIG/nm-home-resolver" ] || return 0
  for name in "$@"; do
    case "$name" in *$'\t'*|*$'\n'*|*$'\r'*) idx=$((idx + 1)); continue ;; esac
    clone=$PROJECTS/$name
    case "$clone" in *$'\t'*|*$'\n'*|*$'\r'*) idx=$((idx + 1)); continue ;; esac
    if [ -d "$clone" ]; then
      db_path=$(fm_nm_state_db "$clone")
      case "$db_path" in *$'\t'*|*$'\n'*|*$'\r'*) idx=$((idx + 1)); continue ;; esac
      if [ -f "$db_path" ] && [ -r "$db_path" ]; then
        batch_in="${batch_in}${idx}	${name}	${clone}	${db_path}
"
      fi
    fi
    idx=$((idx + 1))
  done
  [ -n "$batch_in" ] || return 0
  RPR_PRELOAD_DIR="$WORK/nm-preload"
  fm_nm_bounded "$WORK" "$NM_TIMEOUT" python3 "$FM_NM_SNAPSHOT_PY" ready-pr-preload \
    "$FM_NM_PASS_SNAPSHOT_FILE" "$FM_NM_SNAPSHOT_SCHEMA_VERSION" "$FM_NM_SQLITE_USER_VERSION" \
    "$FM_NM_SNAPSHOT_TTL" "$RPR_PRELOAD_DIR" <<< "$batch_in" >/dev/null 2>&1 || true
}

discover_sibling_gates() {  # <name> <clone> <gate-repo> [preload-key]
  local name=$1 clone=$2 gate_repo=$3 pkey=${4:-} siblings path rows
  if discovery_expired; then
    note_unreadable "$name" "discovery budget ${FM_READY_PR_TIMEOUT}s reached; gates of other checkouts not read"
    return 0
  fi
  if [ -n "$pkey" ] && [ -n "${RPR_PRELOAD_DIR:-}" ] \
    && [ -f "$RPR_PRELOAD_DIR/$pkey.siblings.ok" ] \
    && [ -f "$RPR_PRELOAD_DIR/$pkey.meta" ] \
    && [ "$(< "$RPR_PRELOAD_DIR/$pkey.meta")" = "${clone}	$(fm_nm_state_db "$clone")" ]; then
    siblings=$(< "$RPR_PRELOAD_DIR/$pkey.siblings")
  elif ! siblings=$(sibling_live_rows "$clone" "$gate_repo" "$name"); then
    note_unreadable "$name" "gates of other checkouts unreadable (state database query failed); their live runs were not read"
    return 0
  fi
  [ -n "$siblings" ] || return 0
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    if [ ! -d "$path" ]; then
      note_unreadable "$name" "live runs recorded for missing checkout $path were not read"
      continue
    fi
    rows=$(printf '%s\n' "$siblings" | awk -F '\t' -v p="$path" '$1 == p { printf "%s\t%s\t%s\t%s\t\n", $2, $3, $4, $5 }')
    read_runs "$name" "$path" "$path" "$rows"
  done <<EOF
$(printf '%s\n' "$siblings" | cut -f1 | awk '!seen[$0]++')
EOF
}

discover_repo() {  # <name> [preload-key]
  local name=$1 pkey=${2:-} clone=$PROJECTS/$1 overview rc=0 rows inventory gate_repo count_line shown='' total='' _of _rest mode mode_line
  # Projects whose registered mode publishes no no-mistakes gate (direct-PR,
  # local-only) have nothing to discover; skip them silently rather than
  # reporting a permanent unreadable line. bin/fm-project-mode.sh owns the
  # registry reading; its mapped output already folds no-mistakes-prod-only
  # into no-mistakes.
  mode_line=$("$SCRIPT_DIR/fm-project-mode.sh" "$name" 2>/dev/null) || mode_line=''
  mode=${mode_line%% *}
  case "$mode" in
    direct-PR|local-only) return 0 ;;
  esac
  if [ ! -d "$clone" ]; then
    note_unreadable "$name" "no local clone at $clone"
    return 0
  fi
  if [ -n "$pkey" ] && [ -n "${RPR_PRELOAD_DIR:-}" ] \
    && [ -f "$RPR_PRELOAD_DIR/$pkey.ok" ] \
    && [ -f "$RPR_PRELOAD_DIR/$pkey.meta" ] \
    && [ "$(< "$RPR_PRELOAD_DIR/$pkey.meta")" = "${clone}	$(fm_nm_state_db "$clone")" ]; then
    overview=$(< "$RPR_PRELOAD_DIR/$pkey.overview")
  else
    overview=$(fm_nm_run_checked "$clone" "$NM_TIMEOUT" axi </dev/null) || rc=$?
  fi
  if [ "$(fm_nm_strip_quotes "$(fm_nm_field "$overview" error)")" = "repo not initialized (run 'no-mistakes init' first)" ]; then
    # No gate by design (never initialized): nothing to discover, silently.
    return 0
  fi
  if [ "$rc" -ne 0 ] || [ -z "$overview" ]; then
    note_unreadable "$name" "no-mistakes gate unreadable (axi exit $rc)"
    return 0
  fi
  gate_repo=$(fm_nm_strip_quotes "$(fm_nm_field "$overview" repo)")
  count_line=$(fm_nm_field "$overview" count)
  read -r shown _of total _rest <<< "$count_line"
  case "$shown" in ''|*[!0-9]*) shown='' ;; esac
  case "$total" in ''|*[!0-9]*) total='' ;; esac
  rows=$(overview_live_rows "$overview")
  if [ -n "$shown" ] && [ -n "$total" ] && [ "$shown" -lt "$total" ]; then
    if inventory=$(state_db_live_rows "$clone" "$gate_repo"); then
      rows=$(printf '%s\n%s\n' "$rows" "$inventory" | awk -F '\t' 'NF && !seen[$1]++')
    else
      note_unreadable "$name" "run inventory incomplete ($shown of $total runs shown) and the complete inventory is unreadable; live runs outside the overview window were not read"
    fi
  fi
  read_runs "$name" "$clone" "$gate_repo" "$rows"
  discover_sibling_gates "$name" "$clone" "$gate_repo" "$pkey"
}

# Reads each live run row (TSV id, branch, status, head, pr) through the gate
# at <dir> and records the ones parked with a PR ready or at an approval gate.
read_runs() {  # <name> <dir> <gate-repo> <rows>
  local name=$1 clone=$2 gate_repo=$3 rows=$4 id branch status head pr
  local detail kind gate checks run_head run_pr created waited owner
  [ -n "$rows" ] || return 0
  while IFS="$(printf '\t')" read -r id branch status head pr; do
    [ -n "$id" ] || continue
    if discovery_expired; then
      note_unreadable "$name" "discovery budget ${FM_READY_PR_TIMEOUT}s reached; remaining live runs not read"
      break
    fi
    if [ -n "${RPR_PRELOAD_DIR:-}" ] \
      && [ -f "$RPR_PRELOAD_DIR/run.$id.status.ok" ] \
      && [ -f "$RPR_PRELOAD_DIR/run.$id.meta" ] \
      && [ "$(< "$RPR_PRELOAD_DIR/run.$id.meta")" = "${clone}	$(fm_nm_state_db "$clone")" ]; then
      detail=$(< "$RPR_PRELOAD_DIR/run.$id.status")
    else
      detail=$(fm_nm_run_checked "$clone" "$NM_TIMEOUT" axi status --run "$id" </dev/null) || detail=''
    fi
    if [ -z "$detail" ] || [ "$(fm_nm_strip_quotes "$(fm_nm_field "$detail" id)")" != "$id" ]; then
      note_warning "repo $name: run $id unreadable"
      continue
    fi
    run_head=$(fm_nm_strip_quotes "$(fm_nm_field "$detail" head)")
    [ -n "$run_head" ] || run_head=$head
    run_pr=$(fm_nm_strip_quotes "$(fm_nm_field "$detail" pr)")
    [ -n "$run_pr" ] || run_pr=$pr
    kind=''; gate=''; checks=''
    if fm_nm_run_is_parked "$detail"; then
      kind=gate
      gate=$(fm_nm_table_column "$detail" active_steps step | head -1)
      [ -n "$gate" ] || gate=$(fm_nm_strip_quotes "$(printf '%s\n' "$detail" | sed -n 's/^[[:space:]]*step:[[:space:]]*//p' | head -1)")
      [ -n "$gate" ] || gate=$(fm_nm_strip_quotes "$(fm_nm_field "$detail" status)")
      case "$gate" in running|pending|fixing|ci|'') gate=gate ;; esac
    elif [ -n "$run_pr" ]; then
      # A live run whose ci step is running/fixing with a PR is a candidate;
      # the ci log decides whether checks are done and only merge is awaited.
      if printf '%s\n' "$detail" | grep -Eq '^[[:space:]]*ci,[[:space:]]*"?(running|fixing)"?[[:space:]]*,' \
        || [ "$(fm_nm_strip_quotes "$(fm_nm_field "$detail" status)")" = ci ]; then
        checks=$(ci_log_state "$clone" "$id")
        case "$checks" in
          green|no-checks) kind=ci-ready ;;
          not-ready) continue ;;
          *)
            note_warning "repo $name: run $id ci log unreadable; not reported as ready"
            continue
            ;;
        esac
      fi
    fi
    [ -n "$kind" ] || continue
    created=$(ulid_epoch "$id")
    waited=''
    if [ -n "$created" ]; then waited=$((NOW - created)); [ "$waited" -ge 0 ] || waited=0; fi
    owner=$(owner_for "$branch" "$run_pr")
    jq -nc --arg repo "$name" --arg gate_repo "$gate_repo" --arg branch "$branch" \
      --arg pr "$run_pr" --arg head "$run_head" --arg run_id "$id" --arg kind "$kind" \
      --arg gate "$gate" --arg checks "$checks" --arg waited "$waited" --arg owner "$owner" '
      {repo:$repo,gate_repo:(if $gate_repo == "" then null else $gate_repo end),
       branch:$branch,pr:(if $pr == "" then null else $pr end),head:$head,run_id:$run_id,
       kind:$kind,gate:(if $gate == "" then null else $gate end),
       checks:(if $checks == "" then null else $checks end),
       waited_seconds:(if $waited == "" then null else ($waited | tonumber) end),
       owned:($owner != ""),owner_task:(if $owner == "" then null else $owner end)}' \
      >> "$WORK/runs.jsonl"
  done <<EOF
$rows
EOF
}

RPR_NAMES=()
while IFS= read -r name; do
  [ -n "$name" ] || continue
  RPR_NAMES+=("$name")
done <<EOF
$(registry_names)
EOF

if [ "${#RPR_NAMES[@]}" -gt 0 ] && ! discovery_expired; then
  ready_pr_preload_batch "${RPR_NAMES[@]}"
fi

_rpr_idx=0
if [ "${#RPR_NAMES[@]}" -gt 0 ]; then
  for name in "${RPR_NAMES[@]}"; do
    if discovery_expired; then
      note_unreadable "$name" "discovery budget ${FM_READY_PR_TIMEOUT}s reached before this repo was read"
      _rpr_idx=$((_rpr_idx + 1))
      continue
    fi
    discover_repo "$name" "$_rpr_idx"
    _rpr_idx=$((_rpr_idx + 1))
  done
fi

if [ "$MODE" = json ]; then
  jq -n --argjson epoch "$NOW" --slurpfile runs "$WORK/runs.jsonl" \
    --slurpfile unreadable "$WORK/unreadable.jsonl" --rawfile warnings "$WORK/warnings" '
    {schema:"fm-ready-pr-discovery.v1",generated_epoch:$epoch,
     runs:$runs,unreadable:$unreadable,
     warnings:($warnings | split("\n") | map(select(. != "")))}'
else
  jq -r '
    def dur: if . == null then "unknown"
      elif . >= 86400 then "\(. / 86400 | floor)d\((. % 86400) / 3600 | floor)h"
      elif . >= 3600 then "\(. / 3600 | floor)h\((. % 3600) / 60 | floor)m"
      else "\(. / 60 | floor)m" end;
    "ready-pr: repo=\(.repo) branch=\(.branch) pr=\(.pr // "-") head=\(.head) waited=\(.waited_seconds | dur) owned=\(if .owned then "yes" else "no" end) kind=\(.kind) gate=\(.gate // "-") checks=\(.checks // "-") run=\(.run_id)"' \
    "$WORK/runs.jsonl"
  jq -r '"ready-pr-unreadable: repo=\(.repo) reason=\(.reason)"' "$WORK/unreadable.jsonl"
  while IFS= read -r warning; do
    [ -n "$warning" ] || continue
    printf 'ready-pr-warning: %s\n' "$warning"
  done < "$WORK/warnings"
fi
