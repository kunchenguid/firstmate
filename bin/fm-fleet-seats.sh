#!/usr/bin/env bash
# shellcheck disable=SC2016 # jq programs are single-quoted on purpose.
# fm-fleet-seats.sh - opt-in fleet-wide active-agent seat pools for shared model endpoints.
#
# docs/configuration.md "Fleet seat pools" owns the operator contract: the
# config/fleet-seats schema, what a seat is, which homes share one pool, and
# what the refusals mean. This header owns the mechanics; it is the single
# owner of the seat record format, counting, and every seat transition.
# Callers supply evidence and request an operation; they never write or delete
# seat records themselves.
#
# A seat is an active agent slot on a pooled model, never an inference
# request. Its holder is keyed by canonical state directory plus task id.
#
# THE AUTHORITY. Every home resolves the one fleet root with
# fm_firstmate_root_home (bin/fm-wake-lib.sh): the primary is its own root, and
# a local secondmate walks its .fm-secondmate-parent binding to the primary.
# The root's config/fleet-seats declares the pools, and every grant is decided
# under the root's lock (<root>/state/.fleet-seats.lock). A home whose walk
# ends at a remote parent binding shares that host root's ledger and lock with
# its local descendants, and receives policy and grants from the primary
# (REMOTE HOMES below).
#
# A MARKED HOME WHOSE BINDING IS GONE. A marked secondmate whose
# .fm-secondmate-parent binding is absent is still a firstmate home in its own
# right, so it is never refused outright. It inherits the authority of the
# fleet root that governed it, proved by the durable authority record this
# script publishes in that home's own state directory
# (<home>/state/.fm-fleet-seats-authority, one absolute root home path). With
# that proof the home is counted against the root's pools, ledger, and
# capacity, so the root's occupancy refuses it at capacity and it never holds a
# seat authority of its own. Without that proof the home owns no seat
# authority at all: the seat guard stays inert for it, exactly as it does for a
# home with no pool declaration, so dispatch from it keeps working and no
# ledger of its own is ever written. A marked home is never a fleet root, so
# it never declares pools of its own.
#
# THE LEDGER. Each holder is one record at
# <authority-state>/fleet-seats/holders/<seat-name>.json, where <seat-name> is
# derived from the canonical state directory plus task id and the embedded key
# is validated on every access (a hash collision refuses). Schema
# fm-fleet-seat-holder.v2:
#   {schema, state_dir, task, revision, incarnations: [{generation,
#    previous_generation, kind, model, policy_digest_at_reserve, lifecycle,
#    launch_phase, owner_pid, owner_pid_identity, route, startup_confirmed,
#    disposition, [requested_model]}]}
# Every state is per holder + generation. lifecycle is reserved | confirmed
# (both count) | released | reclaimed (neither counts); launch_phase refines
# reserved as prepared -> dispatching -> started, with unknown for a
# conservatively retained record. revision increases on every atomic mutation.
# Pools are never storage directories: a pool's count is the number of
# distinct holder keys with a nonterminal incarnation whose model the CURRENT
# policy maps to that pool (a null model - an unresolved model
# - occupies every pool). Two generations of one holder in one pool count once;
# an old and a candidate generation in different pools count in both until the
# old one is terminal.
#
# Transitions (only this script writes them, each a short compare-and-set
# under the ledger lock):
#   absent/terminal -> reserved   reserve, with a NEW generation and a capacity
#                                 check; a same-generation same-model retry is
#                                 idempotent; a terminal generation never revives.
#                                 A nonterminal incarnation other than the named
#                                 --previous-generation refuses: retry reconciles
#                                 the existing candidate instead of replacing it.
#                                 During opt-out, omitting --previous-generation
#                                 inherits the last incarnation if terminal.
#                                 An explicit "-" preserves a fresh start after
#                                 teardown even when the holder has history.
#   prepared -> dispatching       dispatch, by the reserving owner (or its
#                                 descendant) before any launch delivery; only
#                                 the first dispatch is permitted.
#   reserved -> confirmed         confirm, on this script's own recovery-grade
#                                 `alive` reading of the dispatched local route.
#   reserved -> released          release --reason prelaunch (never dispatched)
#                                 or cancelled (dispatched endpoint proven gone).
#   nonterminal -> released       release --reason replaced (a candidate naming
#                                 this generation as previous exists and its
#                                 confirmed agent stopped or endpoint is proven
#                                 destroyed) or teardown (never dispatched,
#                                 confirmed stopped, or proven destroyed).
#   nonterminal -> reclaimed      reclaim, recovery with fresh generation-bound
#                                 endpoint or host-operation evidence.
#   remote operations             reconcile-remote applies one host disposition.
# No transition is inferred from reserving-process death, session-lock
# absence, a timestamp, missing metadata, a model mismatch, transport failure,
# or a shell-only `dead` reading of a submitted launch: those can trigger
# reconciliation but never free capacity. Counting is side-effect free.
#
# COUNTING AT THE ROOT. Under the root lock, a pool's holders are the union of:
#   - nonterminal ledger holders mapped to the pool, as above;
#   - UNMANAGED pooled task records in the root home and local descendants
#     (reached through each home's data/secondmates.md): a record is managed,
#     and so ignored here, when a ledger holder exists for its key; a
#     generation the record names itself (spawn_gen=, or a remote route's
#     remote_spawn_gen= or fleet_seat_generation=) that conflicts with every
#     ledger incarnation fails admission closed, while the generation the
#     remote's serve certificate proves for that route and model is not a
#     ledger-issued identity and is exempt from that history check - whether
#     the record derives it from the certificate or already names the host
#     generation a relaunch persisted into it.
#     An unmanaged ship or scout counts while its record is pooled; an unmanaged
#     local secondmate counts unless its session lock is free or stale and its
#     endpoint is proven destroyed; an unresolved model counts everywhere.
#   - the primary supervisor, keyed "<root-state>\t.primary", when the root's
#     config/fleet-seats declares "primary_model" in a pool and the root's
#     session lock is not provably free or stale (bin/fm-session-lock-lib.sh).
#     A running primary is never refused or preempted.
#   - for each registered remote secondmate, the rows of its last complete
#     serve certificate, remote-<id>.cert.
# When that count is the allowance one remote is served, a root ledger row that
# its certificate also lists as a state/parent-route row of the same task,
# generation, and model is left out: that host counts the agent itself, and
# subtracting both sides would spend its seat twice.
# The root refuses (exit 5) instead of counting when any registered remote has
# a pending serve, no certificate, or a certificate for another policy digest;
# a registry line cannot be parsed; a home cannot be listed; a task record or
# holder record cannot be read.
#
# REMOTE HOMES. The root's serve-remotes (run from the root's watcher) serves
# each registered remote through bin/fm-on.sh outside the root lock:
# Registry traversal retains each remote's registering home, including local
# descendants. Serve and disposition calls use that home's fm-on context;
# reconcile-remote accepts only its holder state directory. Ledger mutations,
# serve epochs, pending markers, and certificates remain root-owned.
#   - it allocates a serve epoch "<issuer>.<seq>" (a stable root issuer id plus
#     a per-remote sequence persisted under the root lock), writes
#     remote-<id>.pending carrying that epoch BEFORE the call - which
#     invalidates the previous certificate even across a crash or timeout -
#     releases the lock and sends the pool declaration with the digest, epoch, and each
#     pool's allowance (capacity minus every other holder, 0 while another
#     remote is unconfirmed), then reacquires the lock, validates and publishes it
#     atomically as remote-<id>.cert, and only then clears the matching
#     pending marker. Lost, truncated, or mismatched output leaves the pending
#     marker, so admission stays refused; an old response cannot clear a newer
#     marker. A counter or issuer that cannot be reconciled with existing
#     certificates refuses rather than restarting the sequence.
#   - under the remote's own lock, serve refuses an epoch lower than its
#     highest applied one and replays a same-epoch response only when both the
#     policy digest and effective pool allowances match, without granting
#     anything; a conflicting replay refuses. It stores the delivered policy,
#     rejects stale
#     requests, grants waiting requests in arrival order within the allowance
#     (a request from a holder already counted in that pool is one slot),
#     creating the granted holder record, and prints one JSON certificate
#     {schema:"fm-fleet-seats-serve.v2", policy_digest, epoch, complete:true,
#     holders:[{state_dir, task, generation, model, lifecycle}]} listing every
#     reserved or confirmed generation, including unmanaged pooled records.
#   - a remote reserve files a request carrying its generation and waits
#     (bounded) for the root's next serve to confirm that exact policy and
#     model; pooled requests also require the grant. A timeout withdraws the
#     request and refuses unless the grant landed first.
#
# REMOTE SUPERVISORS. A remote secondmate's own seat is parent-owned: its
# registering home reserves it at the root, dispatches it with a remote route carrying
# the host operation token, and applies the host's token-scoped disposition
# with reconcile-remote. Host-side records under state/parent-route are
# execution receipts (bin/fm-remote-secondmate-control.sh): a retained
# reservation whose model is the one this host records leaves the supervisor
# parent-accounted, while one no reservation proves is adopted into the serve
# certificate, so pools can be enabled around a pre-pool or unrecorded
# supervisor without losing its occupancy. A reservation claimed under another
# operation's token is proven by that operation's receipt, which binds the
# generation and the model the host found already running: when that model is
# not the one the reservation asked for, the observing operation found this
# supervisor already running, so it is adopted into the certificate on the
# model it actually runs until the registering home reconciles the receipt and
# releases its candidate.
#
# EXPLICIT MODELS. While any pool is configured, every launch needs a verified
# explicit model. A harness default or raw launch command cannot prove its
# actual model and refuses before dispatch.
#
# SUPERVISOR EPISODES. Every mutation of a kind=secondmate holder adopts the
# caller's verified lifecycle carrier or takes the task's lifecycle mutex
# without waiting (bin/fm-secondmate-liveness-lib.sh), refusing while another
# episode holds it. Lock order: lifecycle episode, then task metadata (reclaim
# only), then the ledger lock; this script never takes a lifecycle or metadata
# lock while holding the ledger lock and never probes a host from inside it.
#
# Usage:
#   fm-fleet-seats.sh reserve <id> --generation <gen> [--previous-generation <gen|->]
#       --harness <harness> --model <model|default> --holder-pid <pid>
#       [--kind ship|scout|secondmate] [--raw-launch]
#       Prints nothing and exits 0 with no declaration for a new holder key.
#       Existing holders still record successors during policy opt-out.
#       With a declaration, records the holder and prints
#       "fleet-seats: reserved pool=..." (pooled) or "fleet-seats: recorded ..."
#       (a model in no pool).
#   fm-fleet-seats.sh dispatch <id> --generation <gen> --route-file <private-json>
#       Exit 0 "fleet-seats: dispatched ..." permits the one launch delivery;
#       exit 3 "already-dispatched" forbids delivering again.
#   fm-fleet-seats.sh confirm <id> --generation <gen>
#   fm-fleet-seats.sh release <id> --generation <gen> --reason <prelaunch|cancelled|replaced|teardown>
#   fm-fleet-seats.sh reclaim <id> --generation <gen> [--state-dir <canonical-state>]
#   fm-fleet-seats.sh reconcile-remote <id> --generation <gen> --response-file <private-json>
#   fm-fleet-seats.sh reconcile --limit <n>
#       Bounded maintenance: try reclaim on up to <n> holders whose owner has
#       ended, skipping busy episodes; nothing is killed to free a seat.
#   fm-fleet-seats.sh show <id>
#       Print this home's holder record for <id> (read-only).
#   fm-fleet-seats.sh show-t3 <thread-id> <server-identity>
#       Print the fleet's holder records for the recorded T3 endpoint.
#   fm-fleet-seats.sh serve-remotes
#       Root only (a no-op anywhere else): serve every registered remote
#       secondmate and print one "served <id> ..." or "unreachable <id>" line
#       each. A remote that failed is skipped for a fixed backoff.
#   fm-fleet-seats.sh serve --digest <digest> --epoch <epoch> [--allowance <pool>=<n>]...
#       Remote home only; the root runs it through bin/fm-on.sh with the pool
#       declaration on stdin.
#
# Private carrier files (--route-file, --response-file) must be regular,
# non-symlink files owned by the caller with no group or other access.
# A route object is {placement, backend, target, home, host, remote_root,
# spawn_gen, operation, [server_identity], [socket_path]} with placement
# local|remote and remote-only fields null locally. Local Rex and T3 launches
# include server_identity because the target alone cannot distinguish servers.
# Local tmux dispatch captures the current server's absolute
# socket_path itself; confirmation and stop/destruction evidence use that socket.
# Without it, the route reads unreadable and stays
# counted rather than observing a same-named endpoint on another server.
# A host disposition response is the
# fm-remote-seat-operation.v2 object bin/fm-remote-secondmate-control.sh prints.
#
# Fixed bounds: 30s lock wait, 90s remote request wait, 20s per remote serve
# or disposition call, 120s backoff after a failed serve.
# FM_FLEET_SEATS_TEST_REMOTE_WAIT and FM_FLEET_SEATS_TEST_BACKOFF shorten the
# second and last for the regression suite only; they are not operator
# settings.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, FM_CONFIG_OVERRIDE, and
# FM_DATA_OVERRIDE resolve the calling home as the other bin/ scripts do; they
# also select the root's own directories when the caller is the root.
#
# Exit status: 0 reserved, not pooled, transitioned, nothing held, or served;
# 2 usage error; 3 the evidence is uncertain and the seat stays counted (or a
# dispatch was already made); 4 the pool is full; 5 the accounting authority is
# unreachable, unconfirmed, unreadable, busy, or misconfigured, an explicit
# model is required, or the transition is refused. Exit 4 and 5 from reserve
# both mean no seat: choose another route.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-secondmate-parent-lib.sh
. "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-secondmate-liveness-lib.sh
. "$SCRIPT_DIR/fm-secondmate-liveness-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"

EXIT_UNCERTAIN=3
EXIT_FULL=4
EXIT_UNAVAILABLE=5
LOCK_WAIT=30
REMOTE_WAIT=${FM_FLEET_SEATS_TEST_REMOTE_WAIT:-90}
REMOTE_CALL_TIMEOUT=20
SERVE_BACKOFF=${FM_FLEET_SEATS_TEST_BACKOFF:-120}
HOLDER_SCHEMA=fm-fleet-seat-holder.v2
SERVE_SCHEMA=fm-fleet-seats-serve.v2
OPERATION_SCHEMA=fm-remote-seat-operation.v2
POOL_NAME_RULE='type == "string" and test("^[A-Za-z0-9._-]+$") and . != "." and . != ".."'

usage() {
  sed -n '/^# Usage:/,/^# Private carrier/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2
  exit 2
}

unavailable() {
  echo "fleet-seats: no seat - $* (a pooled model is never launched without a counted seat; choose another route or repair the authority)" >&2
  exit "$EXIT_UNAVAILABLE"
}

refuse() {
  echo "fleet-seats: refused - $*" >&2
  exit "$EXIT_UNAVAILABLE"
}

uncertain() {
  echo "fleet-seats: retained - $* (the seat stays counted until evidence resolves it)" >&2
  exit "$EXIT_UNCERTAIN"
}

canon_dir() { CDPATH='' cd -- "$1" 2>/dev/null && pwd -P; }
is_count() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; }
id_ok() { case "$1" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac; }
gen_ok() { case "$1" in ''|-|*[!A-Za-z0-9._-]*) return 1 ;; esac; }
pool_ok() { jq -en --arg name "$1" "\$name | $POOL_NAME_RULE" >/dev/null 2>&1; }

# validate_pools <file>: a readable, well-formed pool declaration, or fail.
# An empty "pools" list is valid and means no pool.
validate_pools() {
  local file=$1
  [ -f "$file" ] && [ ! -L "$file" ] && [ -r "$file" ] || return 1
  jq -se "def pool_name_ok: $POOL_NAME_RULE;"'
    length == 1 and (.[0] | type == "object" and (
    (.pools | type == "array")
    and all(.pools[];
      (.name | pool_name_ok)
      and (.capacity | type == "number" and . >= 0 and . == floor)
      and (.models | type == "array" and length > 0
           and all(.[]; type == "string" and length > 0)))
    and ([.pools[].name] | length == (unique | length))
    and ([.pools[].models[]] | length == (unique | length))
    and ((has("primary_model") | not) or (.primary_model | type == "string" and length > 0))))
  ' "$file" >/dev/null 2>&1
}

pool_count() { jq -r '.pools | length' "$1"; }

snapshot_policy() {
  [ -f "$1" ] && [ ! -L "$1" ] && [ -r "$1" ] \
    && cp "$1" "$2" && validate_pools "$2"
}

# pool_for_model <file> <model>: print "<name>\t<capacity>" for the pool naming it.
pool_for_model() {
  jq -r --arg m "$2" '.pools[] | select(.models | index($m)) | "\(.name)\t\(.capacity)"' "$1"
}

# pool_models <file> <pool>: one model per line.
pool_models() {
  jq -r --arg p "$2" '.pools[] | select(.name == $p) | .models[]' "$1"
}

policy_digest() { jq -cS . "$1" | cksum | tr -s ' ' '-' | cut -d- -f1-2; }

seat_name() { printf '%s\t%s' "$1" "$2" | cksum | tr -s ' ' '-' | cut -d- -f1-2; }

record_field() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1; }

# holder_alive <pid> <identity>: the owning process is still the same process.
holder_alive() {
  local pid=$1 identity=$2 now
  fm_pid_alive "$pid" || return 1
  [ -n "$identity" ] || return 0
  now=$(fm_pid_identity "$pid") || return 0
  [ "$now" = "$identity" ]
}

# private_file_ok <path>: a regular non-symlink file owned by this user with
# no group or other access.
private_file_ok() {
  local path=$1
  [ -f "$path" ] && [ ! -L "$path" ] && [ -O "$path" ] || return 1
  [ -z "$(find "$path" -prune \( -perm -g=r -o -perm -g=w -o -perm -o=r -o -perm -o=w \) -print 2>/dev/null)" ]
}

# The durable seat-authority record of a marked secondmate home: the fleet
# root that governed it the last time its own parent binding resolved. It
# lives in the home's own state directory, so a home that later loses its
# parent binding can still name the root whose pools, ledger, lock, and
# capacity govern it. The record is published by this script, never by a
# caller, and it is written only for a marked home whose own binding reached
# a local root. An absent, unreadable, or unusable record proves nothing: the
# home then owns no seat authority at all, so the seat guard stays inert for
# it exactly as it does for a home with no pool declaration.
FM_FLEET_SEATS_AUTHORITY_FILE=".fm-fleet-seats-authority"

# authority_record_path <home>: the record's path in that home's state dir.
authority_record_path() { printf '%s/state/%s\n' "$1" "$FM_FLEET_SEATS_AUTHORITY_FILE"; }

# authority_record_read <home>: print the recorded root home, or fail when the
# record is absent, unreadable, or does not name a usable fleet root. The
# recorded root must be an absolute, existing home that is not itself a marked
# secondmate, because a marked home is never a fleet root.
authority_record_read() {
  local file root
  file=$(authority_record_path "$1")
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  IFS= read -r root < "$file" 2>/dev/null || return 1
  case "$root" in /*) ;; *) return 1 ;; esac
  root=$(canon_dir "$root") || return 1
  [ -d "$root/state" ] || return 1
  [ ! -e "$root/.fm-secondmate-home" ] || return 1
  [ ! -L "$root/.fm-secondmate-home" ] || return 1
  printf '%s\n' "$root"
}

# authority_record_publish <home> <root>: record the root that governs a
# marked home, when that home's own binding still reaches one. A home that is
# not a marked secondmate owns no record, and an existing record that already
# names the same root is left untouched.
authority_record_publish() {
  local file tmp
  [ -e "$1/.fm-secondmate-home" ] || [ -L "$1/.fm-secondmate-home" ] || return 0
  [ "$2" = "$1" ] && return 0
  file=$(authority_record_path "$1")
  [ -d "${file%/*}" ] || return 0
  if [ -f "$file" ] && [ ! -L "$file" ] && [ "$(cat "$file" 2>/dev/null)" = "$2" ]; then
    return 0
  fi
  tmp="$file.tmp.$$"
  if ! { (umask 077 && printf '%s\n' "$2" > "$tmp") && mv -f "$tmp" "$file"; }; then
    rm -f "$tmp"
    return 1
  fi
}

# Resolve the authority for the calling home. Sets ROOT_REMOTE=1 when the walk
# ends at a remote parent binding, else ROOT_STATE / ROOT_CONFIG / ROOT_DATA,
# with ROOT_SELF=1 when this home is the root. A marked secondmate whose
# parent binding is absent is still a firstmate home in its own right, so it
# is never refused outright: it inherits the authority of the fleet root that
# governed it (ROOT_ORPHAN=1 with a proven root), and without that proof it
# owns no seat authority at all (ROOT_UNPROVEN=1).
resolve_authority() {
  local home_canon root proven
  ROOT_REMOTE=0 ROOT_SELF=0 ROOT_ORPHAN=0 ROOT_UNPROVEN=0
  ROOT_HOME='' ROOT_STATE='' ROOT_CONFIG='' ROOT_DATA='' ROOT_CALLER_HOME=''
  home_canon=$(canon_dir "$FM_HOME") || return 1
  ROOT_CALLER_HOME=$home_canon
  root=$(fm_firstmate_root_home "$home_canon") || return 1
  if [ -e "$root/.fm-secondmate-parent" ] || [ -L "$root/.fm-secondmate-parent" ]; then
    fm_secondmate_parent_record_parse "$root/.fm-secondmate-parent" || return 1
    [ "$FM_SECONDMATE_PARENT_ROUTE" = remote ] || return 1
    ROOT_REMOTE=1
  elif [ -e "$root/.fm-secondmate-home" ] || [ -L "$root/.fm-secondmate-home" ]; then
    # The walk ended at a marked secondmate whose parent binding is absent.
    # That home is not refused: it inherits the authority of the fleet root
    # that governed it, proved by the durable authority record its own binding
    # published. It never becomes an independent authority with a policy and a
    # ledger of its own, so the root's capacity still governs it.
    ROOT_ORPHAN=1
    if proven=$(authority_record_read "$home_canon") || proven=$(authority_record_read "$root"); then
      root=$proven
    else
      # No provable root: this home owns no seat authority, so the seat guard
      # stays inert for it and no ledger of its own is ever written.
      ROOT_UNPROVEN=1
      ROOT_HOME=$root
      return 0
    fi
  fi
  ROOT_HOME=$root
  if [ "$root" = "$home_canon" ]; then
    ROOT_SELF=1
    ROOT_STATE=$STATE ROOT_CONFIG=$CONFIG ROOT_DATA=$DATA
  else
    ROOT_STATE=$root/state ROOT_CONFIG=$root/config ROOT_DATA=$root/data
  fi
  if [ -d "$ROOT_STATE" ]; then
    ROOT_STATE=$(canon_dir "$ROOT_STATE") || return 1
  fi
}

# --- the holder ledger ---------------------------------------------------------

MODEL_NORMALIZATION='def seat_model: if . == "" or . == "default" or . == "-" then null else . end;'
normalize_model() { jq -nr --arg m "$1" "$MODEL_NORMALIZATION \$m | seat_model // \"\""; }
holder_path() { printf '%s/holders/%s.json\n' "$LEDGER" "$(seat_name "$1" "$2")"; }

# holder_validate <file> <state-dir> <task>: the record is a well-formed v2
# holder for exactly that key.
holder_validate() {
  jq -e --arg s "$2" --arg t "$3" --arg schema "$HOLDER_SCHEMA" '
    .schema == $schema and .state_dir == $s and .task == $t
    and (.revision | type == "number" and . >= 1 and . == floor)
    and (.incarnations | type == "array")
    and all(.incarnations[];
      (.generation | type == "string" and test("^[A-Za-z0-9._-]+$"))
      and (.lifecycle | IN("reserved", "confirmed", "released", "reclaimed"))
      and (.launch_phase | IN("prepared", "dispatching", "started", "unknown"))
      and (.model == null or (.model | type == "string" and length > 0))
      and (.kind | IN("ship", "scout", "secondmate")))
    and ([.incarnations[].generation] | length == (unique | length))
  ' "$1" >/dev/null 2>&1
}

# holder_load <state-dir> <task>: sets HOLDER_FILE and HOLDER_JSON (empty when
# absent). Returns 1 when the record exists but is malformed or names a
# different key.
holder_load() {
  HOLDER_FILE=$(holder_path "$1" "$2")
  HOLDER_JSON=
  if [ ! -e "$HOLDER_FILE" ] && [ ! -L "$HOLDER_FILE" ]; then
    return 0
  fi
  [ -f "$HOLDER_FILE" ] && [ ! -L "$HOLDER_FILE" ] || return 1
  holder_validate "$HOLDER_FILE" "$1" "$2" || return 1
  HOLDER_JSON=$(jq -c "$MODEL_NORMALIZATION .incarnations[].model |= seat_model" "$HOLDER_FILE") || return 1
}

# holder_publish <json>: atomically replace HOLDER_FILE with <json>, which the
# caller built from HOLDER_JSON with its revision already advanced.
holder_publish() {
  local tmp json
  json=$(printf '%s\n' "$1" | jq -c "$MODEL_NORMALIZATION .incarnations[].model |= seat_model") || return 1
  mkdir -p "$LEDGER/holders" || return 1
  tmp="$HOLDER_FILE.tmp.$$"
  if ! { (umask 077 && printf '%s\n' "$json" > "$tmp") && mv -f "$tmp" "$HOLDER_FILE"; }; then
    rm -f "$tmp"
    return 1
  fi
  HOLDER_JSON=$json
}

# holder_mutate <jq-filter> [jq-args...]: apply <filter> to HOLDER_JSON (which
# must exist), advance the revision, publish, and refresh HOLDER_JSON.
holder_mutate() {
  local filter=$1 out
  shift
  out=$(printf '%s\n' "$HOLDER_JSON" | jq -c "$@" "$filter | .revision += 1") || return 1
  holder_publish "$out" || return 1
}

inc_get() {  # <generation> <jq-expression-on-incarnation>
  printf '%s\n' "$HOLDER_JSON" | jq -r --arg g "$1" ".incarnations[] | select(.generation == \$g) | $2"
}

inc_exists() {  # <generation>
  [ -n "$HOLDER_JSON" ] && [ -n "$(inc_get "$1" .generation)" ]
}

holder_revision() { printf '%s\n' "$HOLDER_JSON" | jq -r '.revision'; }

# ledger_scan: one TSV row per incarnation of every holder:
# state task generation lifecycle model(- for null) kind phase owner-pid
# route-placement previous-generation (- for none). Fails when any record is malformed
# or stored under another key's name.
ledger_scan() {
  local f name st task
  : > "$TMPD/ledger" || return 1
  [ -d "$LEDGER/holders" ] || return 0
  for f in "$LEDGER/holders"/*.json; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    [ -f "$f" ] && [ ! -L "$f" ] || { LEDGER_ERROR="holder record $f is not a regular file"; return 1; }
    st=$(jq -r '.state_dir // empty' "$f" 2>/dev/null) || st=
    task=$(jq -r '.task // empty' "$f" 2>/dev/null) || task=
    name=${f##*/}
    name=${name%.json}
    if [ -z "$st" ] || [ -z "$task" ] || [ "$name" != "$(seat_name "$st" "$task")" ] \
      || ! holder_validate "$f" "$st" "$task"; then
      LEDGER_ERROR="holder record $f is malformed or names another holder"
      return 1
    fi
    jq -r "$MODEL_NORMALIZATION"'.incarnations[].model |= seat_model | . as $h | .incarnations[] | [$h.state_dir, $h.task, .generation, .lifecycle,
      (.model // "-"), .kind, .launch_phase, ((.owner_pid // "-") | tostring),
      (.route.placement // "-"), (.previous_generation // "-"), (.owner_pid_identity // "" | if . == "" then "-" else . end)] | @tsv' "$f" >> "$TMPD/ledger" || return 1
  done
}

# --- task records ---------------------------------------------------------------

meta_generation() {  # <meta>
  local g
  g=$(record_field "$1" fleet_seat_generation)
  [ -n "$g" ] || g=$(record_field "$1" remote_spawn_gen)
  [ -n "$g" ] || g=$(record_field "$1" spawn_gen)
  printf '%s' "$g"
}

accounting_generation() {
  local meta=$1 gen
  gen=$(meta_generation "$meta")
  if [ -n "$gen" ]; then
    printf '%s' "$gen"
    return
  fi
  certificate_generation "$meta"
}

# certificate_generation <meta>: the generation the remote's serve certificate
# proves for this record's own registered route and model, whatever generation
# the record itself names. A verified certificate owns that proof, so its
# generation is not an identity the ledger failed to issue.
certificate_generation() {
  local meta=$1 id route host root home owner owner_state
  [ "$(record_field "$meta" kind)" = secondmate ] || return 0
  id=${meta##*/}
  id=${id%.meta}
  route=$(awk -F '\t' -v id="$id" '$1 == id { print; exit }' "$TMPD/remote-routes")
  [ -n "$route" ] || return 0
  IFS=$'\t' read -r _ host root home <<<"$route"
  owner=$(awk -F '\t' -v id="$id" '$1 == id { print $2; exit }' "$TMPD/remote-owners")
  owner_state=$owner/state
  [ "$owner" != "$ROOT_HOME" ] || owner_state=$ROOT_STATE
  owner_state=$(canon_dir "$owner_state") || return 0
  [ "$meta" = "$owner_state/$id.meta" ] || return 0
  [ "$(record_field "$meta" remote_host)" = "$host" ] \
    && [ "$(record_field "$meta" remote_root)" = "$root" ] \
    && [ "$(record_field "$meta" home)" = "$home" ] || return 0
  remote_certificate "$id" || return 0
  # A remote home's `state` may be a symlink, so the host publishes its
  # parent-route holders under the resolved path while this record names the
  # logical one. Match the parent-route surface itself rather than its
  # spelling: the certificate belongs to this remote, and one task has one
  # parent-route holder there.
  jq -r --arg t "$id" \
    --arg m "$(normalize_model "$(record_field "$meta" model)")" '
    [.holders[] | select((.state_dir | endswith("/parent-route")) and .task == $t
      and (.model // "") == $m)]
    | if length == 1 then .[0].generation else empty end' "$CERT_FILE"
}

# meta_state <meta> <models-file>: "pooled", "other", "absent", or "unreadable"
# for an UNMANAGED record.
meta_state() {
  local meta=$1 models=$2 model kind home id endpoint_state verdict
  if [ ! -e "$meta" ] && [ ! -L "$meta" ]; then
    echo absent
    return
  fi
  [ -f "$meta" ] && [ -r "$meta" ] || { echo unreadable; return; }
  model=$(sed -n 's/^model=//p' "$meta" | tail -1)
  case "$model" in ''|default|-) echo unreadable; return ;; esac
  if ! grep -Fxq -- "$model" "$models"; then
    echo other
    return
  fi
  kind=$(sed -n 's/^kind=//p' "$meta" | tail -1)
  if [ "$kind" = secondmate ] && [ -z "$(sed -n 's/^remote_host=//p' "$meta" | tail -1)" ]; then
    home=$(sed -n 's/^home=//p' "$meta" | tail -1)
    if [ -n "$home" ] && [ -d "$home/state" ]; then
      fm_session_lock_inspect "$home/state"
      case "$FM_LOCK_INSPECT_STATE" in
        free|stale)
          id=${meta##*/}
          id=${id%.meta}
          endpoint_state=unreadable
          if fm_backend_validate_task_endpoint "$meta" "$id" >/dev/null 2>&1; then
            endpoint_state=$(fm_control_endpoint_state "$FM_BACKEND_VALIDATED_BACKEND" "$FM_BACKEND_VALIDATED_TARGET" "$meta") || endpoint_state=unreadable
            if [ "$endpoint_state" = missing ]; then
              verdict=$(fm_control_endpoint_absence_verdict "$FM_BACKEND_VALIDATED_BACKEND" "$FM_BACKEND_VALIDATED_TARGET" "$meta")
              [ "${verdict%%$'\t'*}" != gone ] || { echo other; return; }
            fi
          fi
          if [ "$endpoint_state" != alive ]; then
            printf 'fleet-seats: unmanaged pooled supervisor %s stays counted without confirmed startup or proven endpoint destruction; reconcile or retire its endpoint explicitly\n' "$id" >&2
          fi
          ;;
      esac
    fi
  fi
  echo pooled
}

# remote_route_is <remote-id> <meta>: the task record names the registered
# route of that remote secondmate exactly, so the agent it records runs in that
# remote's own home and that home's serve certificate is the surface that counts
# it. A record with no resolvable generation never matches: it is the only
# evidence of that agent, so it stays counted here.
remote_route_is() {
  local id=$1 meta=$2 route host root home
  [ -n "$(accounting_generation "$meta")" ] || return 1
  route=$(awk -F '\t' -v id="$id" '$1 == id { print; exit }' "$TMPD/remote-routes" 2>/dev/null) || return 1
  [ -n "$route" ] || return 1
  IFS=$'\t' read -r _ host root home <<<"$route"
  [ -n "$home" ] || return 1
  [ "$(record_field "$meta" remote_host)" = "$host" ] || return 1
  [ "$(record_field "$meta" remote_root)" = "$root" ] || return 1
  [ "$(record_field "$meta" home)" = "$home" ]
}

# pooled_records <state-dir> <models-file> [gens-file] [excluded-remote-id]:
# "<state>\t<id>" per unmanaged pooled active record. When <gens-file> is given,
# each emitted record's "<id>\t<generation>" is appended to it, identifying the
# same agent on another accounting surface. When <excluded-remote-id> is given,
# a record whose route names that remote is left out: the excluded remote counts
# that agent itself, and charging both sides would spend one seat twice. A record
# whose generation is a predecessor some incarnation names, but which the ledger
# never held, is still an unmanaged agent and counts by its record. Returns 4
# (with CONFLICT set) when a generation the record names is otherwise unknown
# to its ledger holder; a certificate-derived generation is exempt from that
# history check.
pooled_records() {
  local home_state=$1 models=$2 gens=${3:-} exclude=${4:-} meta id verdict gen derived
  [ -r "$home_state" ] && [ -x "$home_state" ] || return 1
  for meta in "$home_state"/*.meta; do
    [ -e "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    id_ok "$id" || continue
    gen=$(meta_generation "$meta")
    derived=0
    if [ -z "$gen" ]; then
      # A generation borrowed from the remote's certificate is not a
      # ledger-issued identity, so ledger history cannot contradict it: a
      # failed first spawn can leave a released candidate as the only row and
      # never issue the generation the running supervisor reports.
      gen=$(accounting_generation "$meta")
      derived=1
    elif [ "$gen" = "$(certificate_generation "$meta")" ]; then
      # A relaunch persists the host's generation into this record before it
      # reserves, so the named identity is exactly the one the certificate
      # proves here. It stays exempt for the same reason: the certificate, not
      # a ledger row, is what issued it.
      derived=1
    fi
    if [ "$derived" -eq 0 ] && [ -n "$gen" ] && awk -F '\t' -v s="$home_state" -v t="$id" '$1 == s && $2 == t { found = 1 } END { exit !found }' "$TMPD/ledger"; then
      if awk -F '\t' -v s="$home_state" -v t="$id" -v g="$gen" \
          '$1 == s && $2 == t && $3 == g { found = 1 } END { exit !found }' "$TMPD/ledger"; then
        continue
      fi
      if ! awk -F '\t' -v s="$home_state" -v t="$id" -v g="$gen" \
          '$1 == s && $2 == t && $10 == g { found = 1 } END { exit !found }' "$TMPD/ledger"; then
        CONFLICT="task record $meta names generation $gen, which its seat holder never issued"
        return 4
      fi
    fi
    verdict=$(meta_state "$meta" "$models")
    case "$verdict" in
      pooled|unreadable)
        if [ -n "$exclude" ] && remote_route_is "$exclude" "$meta"; then
          continue
        fi
        printf '%s\t%s\n' "$home_state" "$id"
        [ -z "$gens" ] || printf '%s\t%s\n' "$id" "$gen" >> "$gens"
        ;;
    esac
  done
}

# ledger_pool_holders <models-file>: "<state>\t<task>" per holder with a
# nonterminal incarnation the current policy maps to the pool.
ledger_pool_holders() {
  awk -F '\t' 'NR == FNR { m[$0] = 1; next }
    ($4 == "reserved" || $4 == "confirmed") && ($5 == "-" || ($5 in m)) { print $1 "\t" $2 }' \
    "$1" "$TMPD/ledger"
}

# primary_counts <state-dir>: the primary's session lock is not provably free
# or stale.
primary_counts() {
  fm_session_lock_inspect "$1"
  case "$FM_LOCK_INSPECT_STATE" in free|stale) return 1 ;; esac
  return 0
}

registry_homes_walk() {
  local home=$1 home_state=$2 depth=$3 reg line child child_state
  grep -Fxq -- "$home" "$TMPD/seen-homes" && return 0
  [ "$depth" -le 64 ] || { REGISTRY_ERROR="secondmate registry nesting exceeds 64 homes"; return 1; }
  printf '%s\n' "$home" >> "$TMPD/seen-homes" || return 1
  printf '%s\n' "$home_state" >> "$TMPD/local-homes" || return 1
  if [ "$depth" -eq 0 ]; then
    reg=$ROOT_DATA/secondmates.md
  else
    reg=$home/data/secondmates.md
  fi
  [ -e "$reg" ] || [ -L "$reg" ] || return 0
  [ -f "$reg" ] && [ -r "$reg" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in '- '*) ;; *) continue ;; esac
    if ! secondmate_registry_parse_line "$line"; then
      REGISTRY_ERROR="unparseable secondmate registry line: $line"
      return 1
    fi
    if [ "$SECONDMATE_REGISTRY_REMOTE" -eq 1 ]; then
      if grep -Fxq -- "$SECONDMATE_REGISTRY_ID" "$TMPD/remote-ids"; then
        REGISTRY_ERROR="duplicate remote secondmate id: $SECONDMATE_REGISTRY_ID"
        return 1
      fi
      printf '%s\n' "$SECONDMATE_REGISTRY_ID" >> "$TMPD/remote-ids"
      printf '%s\t%s\n' "$SECONDMATE_REGISTRY_ID" "$home" >> "$TMPD/remote-owners"
      printf '%s\t%s\t%s\t%s\n' "$SECONDMATE_REGISTRY_ID" "$SECONDMATE_REGISTRY_HOST" \
        "$SECONDMATE_REGISTRY_ROOT" "$SECONDMATE_REGISTRY_HOME" >> "$TMPD/remote-routes"
      continue
    fi
    child=$(canon_dir "$SECONDMATE_REGISTRY_HOME") || return 1
    [ -d "$child/state" ] || return 1
    child_state=$(canon_dir "$child/state") || return 1
    registry_homes_walk "$child" "$child_state" "$((depth + 1))" || return 1
  done < "$reg"
}

registry_homes() {
  local root_state
  : > "$TMPD/local-homes" || return 1
  : > "$TMPD/remote-ids" || return 1
  : > "$TMPD/remote-owners" || return 1
  : > "$TMPD/remote-routes" || return 1
  : > "$TMPD/seen-homes" || return 1
  root_state=$(canon_dir "$ROOT_STATE") || return 1
  registry_homes_walk "$ROOT_HOME" "$root_state" 0
}

remote_owner() {
  registry_homes || return 1
  REMOTE_OWNER=$(awk -F '\t' -v id="$1" '$1 == id { print $2 }' "$TMPD/remote-owners")
  [ -n "$REMOTE_OWNER" ] || return 1
  REMOTE_OWNER_STATE=$REMOTE_OWNER/state
  REMOTE_OWNER_CONFIG=$REMOTE_OWNER/config
  REMOTE_OWNER_DATA=$REMOTE_OWNER/data
  if [ "$REMOTE_OWNER" = "$ROOT_HOME" ]; then
    REMOTE_OWNER_STATE=$ROOT_STATE REMOTE_OWNER_CONFIG=$ROOT_CONFIG REMOTE_OWNER_DATA=$ROOT_DATA
  fi
  REMOTE_OWNER_STATE=$(canon_dir "$REMOTE_OWNER_STATE") || return 1
}

# remote_certificate <id>: the remote's last complete certificate, whatever its
# digest or pending state. Sets CERT_FILE. A serve whose reply was lost leaves
# this as the only verified binding, and losing a reply must not make a counted
# supervisor unidentifiable.
remote_certificate() {
  CERT_FILE="$LEDGER/remote-$1.cert"
  [ -f "$CERT_FILE" ] && [ ! -L "$CERT_FILE" ] || return 1
  jq -e --arg schema "$SERVE_SCHEMA" \
    '.schema == $schema and .complete == true and (.holders | type == "array")' \
    "$CERT_FILE" >/dev/null 2>&1
}

# remote_confirmed <id>: the remote's latest certificate is complete, matches
# the current digest, and no newer serve is pending. Sets CERT_FILE.
remote_confirmed() {
  [ ! -e "$LEDGER/remote-$1.pending" ] && [ ! -L "$LEDGER/remote-$1.pending" ] || return 1
  remote_certificate "$1" || return 1
  jq -e --arg d "$DIGEST" '.policy_digest == $d' "$CERT_FILE" >/dev/null 2>&1
}

# root_holders <models-file> [excluded-remote-id]: every holder the root
# counts for one pool, one "<key>\t<id>" per line, sorted unique. A task record
# whose route names the excluded remote is charged to that remote's own
# certificate, so one adopted supervisor cannot spend a seat on both sides of
# the allowance. Returns 3 (with UNCONFIRMED set) when a registered remote is
# unconfirmed, and 4 (with CONFLICT set) on a task record the ledger contradicts.
root_holders() {
  local models=$1 exclude=${2:-} home_state id primary rc
  UNCONFIRMED=
  CONFLICT=
  registry_homes || return 1
  ledger_scan || return 1
  {
    : > "$TMPD/excluded-gens"
    if [ -n "$exclude" ] && remote_certificate "$exclude"; then
      jq -r ' .holders[] | select(.state_dir | endswith("/parent-route")) |
        [.task, .generation, (.model // "-")] | @tsv' "$CERT_FILE" > "$TMPD/excluded-gens"
    fi
    awk -F '\t' 'FILENAME == ARGV[1] { excluded[$1 SUBSEP $2 SUBSEP $3] = 1; next }
      FILENAME == ARGV[2] { models[$0] = 1; next }
      ($4 == "reserved" || $4 == "confirmed") && ($5 == "-" || ($5 in models)) &&
        !(($2 SUBSEP $3 SUBSEP $5) in excluded) { print $1 "\t" $2 }'       "$TMPD/excluded-gens" "$models" "$TMPD/ledger"
    # The (task, generation) pairs this home already counts, so an adopted
    # supervisor a remote certificate lists is not counted a second time.
    awk -F '\t' 'NR == FNR { m[$0] = 1; next }
      ($4 == "reserved" || $4 == "confirmed") && ($5 == "-" || ($5 in m)) { print $2 "\t" $3 }' \
      "$models" "$TMPD/ledger" > "$TMPD/counted-gens" || return 1
    while IFS= read -r home_state; do
      pooled_records "$home_state" "$models" "$TMPD/counted-gens" "$exclude" \
        || { rc=$?; [ "$rc" -ne 4 ] || return 4; return 1; }
    done < "$TMPD/local-homes"
    primary=$(jq -r '.primary_model // empty' "$POOLS")
    if [ -n "$primary" ] && grep -Fxq -- "$primary" "$models" && primary_counts "$ROOT_STATE"; then
      printf '%s\t.primary\n' "$(canon_dir "$ROOT_STATE")"
    fi
    while IFS= read -r id; do
      [ "$id" != "$exclude" ] || continue
      if ! remote_confirmed "$id"; then
        UNCONFIRMED="$UNCONFIRMED $id"
        continue
      fi
      jq -r --slurpfile m <(jq -R . "$models" | jq -s .) \
        --slurpfile c <(jq -R . "$TMPD/counted-gens" | jq -s .) \
        "$MODEL_NORMALIZATION"'.holders[] | .model |= seat_model
          | select(.model == null or (.model as $x | $m[0] | index($x)))
          | select((.state_dir | endswith("/parent-route") | not)
            or ((.task + "\t" + .generation) as $k | ($c[0] | index($k) | not)))
          | "\(.state_dir)\t\(.task)"' \
        "$CERT_FILE" | while IFS=$'\t' read -r st task; do
          printf 'remote:%s:%s\t%s\n' "$id" "$st" "$task"
        done
    done < "$TMPD/remote-ids"
  } > "$TMPD/holders.raw"
  rc=$?
  [ "$rc" -eq 0 ] || { [ "$rc" -eq 4 ] && return 4; return 1; }
  sort -u "$TMPD/holders.raw"
  [ -z "$UNCONFIRMED" ] || return 3
}

# remote_home_holders <models-file>: a remote home's own holders for one pool.
# Adopted host supervisors count here exactly as they will in the certificate
# this serve is about to publish.
remote_home_holders() {
  local models=$1 home_state rc
  CONFLICT=
  registry_homes || return 1
  ledger_scan || return 1
  {
    ledger_pool_holders "$models"
    while IFS= read -r home_state; do
      pooled_records "$home_state" "$models" || { rc=$?; [ "$rc" -ne 4 ] || return 4; return 1; }
    done < "$TMPD/local-homes"
    [ ! -f "$TMPD/adopted-hosts" ] || awk -F '\t' 'NR == FNR { m[$0] = 1; next }
      $4 == "-" || ($4 in m) { print $1 "\t" $2 }' "$models" "$TMPD/adopted-hosts"
  } > "$TMPD/holders.raw" || return $?
  LC_ALL=C sort -u "$TMPD/holders.raw"
}

# host_reservation <id> <generation>: print the retained parent reservation
# proving this host supervisor's accounting, when one exists: the record under
# the supervisor's actual generation, or one an observing operation bound to
# that generation through its durable receipt (an `existing` episode binds the
# operation token it was claimed under to the generation it found running).
host_reservation() {
  local id=$1 gen=$2 dir record opfile op
  dir=$ROOT_STATE/parent-route
  record="$dir/$id.seat-reservation.$gen"
  if [ -e "$record" ] || [ -L "$record" ]; then
    printf '%s\n' "$record"
    return 0
  fi
  for opfile in "$dir/$id.seat-operation."*; do
    [ -f "$opfile" ] && [ ! -L "$opfile" ] || continue
    [ "$(record_field "$opfile" actual_generation)" = "$gen" ] || continue
    op=${opfile##*.seat-operation.}
    gen_ok "$op" || continue
    record="$dir/$id.seat-reservation.$op"
    [ -e "$record" ] || [ -L "$record" ] || continue
    printf '%s\n' "$record"
    return 0
  done
  return 1
}

lock_or_refuse() {  # <lock>
  fm_lock_acquire_wait_max "$1" "$LOCK_WAIT" \
    || unavailable "the fleet seat lock $1 stayed held by pid ${FM_LOCK_HELD_PID:-unknown}"
  LOCK_HELD=$1
}

unlock() {
  [ -z "$LOCK_HELD" ] || fm_lock_release "$LOCK_HELD" || true
  LOCK_HELD=
}

print_full() {  # <pool> <used> <cap> <holders-file|->
  echo "fleet-seats: pool $1 is full ($2 of $3 seats held); $TASK gets no seat for model $MODEL - choose an overflow route or wait for a holder to finish" >&2
  [ "$4" = - ] && return 0
  while IFS=$'\t' read -r st task; do
    echo "  holder $st $task" >&2
  done < "$4"
}

# require_explicit_model <pools-file>: refuse a harness default while pools exist.
require_explicit_model() {
  [ "$(pool_count "$1")" -gt 0 ] || return 0
  [ "$RAW_LAUNCH" -eq 0 ] \
    || unavailable "a raw launch command cannot verify its actual model while fleet seat pools are configured"
  case "$MODEL" in
    ''|-|default) unavailable "harness $HARNESS launches an unverified default model; pass an explicit --model while fleet seat pools are configured" ;;
  esac
}

# --- lifecycle episode ownership ---------------------------------------------------

# lifecycle_join <state-dir> <task>: adopt the caller's verified lifecycle
# carrier for this supervisor, or take its mutex without waiting.
lifecycle_join() {
  local rc=0
  fm_supervisor_lifecycle_adopt "$1" "$2" || rc=$?
  case "$rc" in
    0) return 0 ;;
    1)
      fm_supervisor_lifecycle_acquire "$1" "$2" 0 \
        || refuse "another lifecycle episode for supervisor $2 is active (pid ${FM_LOCK_HELD_PID:-unknown}); retry after it finishes"
      LIFECYCLE_JOINED="$1|$2"
      ;;
    *) refuse "the inherited lifecycle carrier for supervisor $2 does not verify against its live episode" ;;
  esac
}

lifecycle_leave() {
  [ -n "$LIFECYCLE_JOINED" ] || return 0
  fm_supervisor_lifecycle_release "${LIFECYCLE_JOINED%%|*}" "${LIFECYCLE_JOINED#*|}"
  LIFECYCLE_JOINED=
}

# --- endpoint evidence (collected outside the ledger lock) --------------------------

# route_local_state <generation>: recovery-grade state of the incarnation's
# local route, "none" without one.
route_local_state() {
  local backend target socket meta server
  backend=$(inc_get "$1" '.route.backend // empty')
  target=$(inc_get "$1" '.route.target // empty')
  if [ -z "$backend" ] || [ -z "$target" ]; then
    printf 'none'
    return 0
  fi
  if [ "$backend" = tmux ]; then
    socket=$(inc_get "$1" '.route.socket_path // empty')
    case "$socket" in /*) ;; *) printf 'unreadable'; return 0 ;; esac
    local TMUX="$socket,0,0"
    export TMUX
  fi
  server=$(inc_get "$1" '.route.server_identity // empty')
  meta=
  case "$backend" in
    rex|t3code)
      if [ -e "$HOLDER_STATE/$TASK.meta" ] || [ -L "$HOLDER_STATE/$TASK.meta" ]; then
        meta="$HOLDER_STATE/$TASK.meta"
        if [ "$(meta_generation "$meta")" != "$1" ] ||
          ! fm_backend_validate_task_endpoint "$meta" "$TASK" >/dev/null 2>&1 ||
          [ "$FM_BACKEND_VALIDATED_BACKEND" != "$backend" ] || [ "$FM_BACKEND_VALIDATED_TARGET" != "$target" ]; then
          echo "error: endpoint metadata does not match the recorded generation and route" >&2
          printf unreadable
          return 0
        fi
      fi
      ;;
  esac
  fm_control_endpoint_state "$backend" "$target" "$meta" "$server"
}

# route_local_gone <generation>: the incarnation's local endpoint is PROVEN
# destroyed (fm_control_endpoint_absence_verdict), so a buffered launch line
# can no longer execute.
route_local_gone() {
  local backend target state verdict meta server recorded
  EVIDENCE_REASON=
  backend=$(inc_get "$1" '.route.backend // empty')
  target=$(inc_get "$1" '.route.target // empty')
  [ -n "$backend" ] && [ -n "$target" ] || return 1
  server=$(inc_get "$1" '.route.server_identity // empty')
  meta=
  if [ "$backend" = rex ] || [ "$backend" = t3code ]; then
    meta="$HOLDER_STATE/$TASK.meta"
    if [ -e "$meta" ] || [ -L "$meta" ]; then
      [ "$(meta_generation "$meta")" = "$1" ] || { EVIDENCE_REASON="metadata names another generation"; return 1; }
      fm_backend_validate_task_endpoint "$meta" "$TASK" >/dev/null 2>&1 || return 1
      [ "$FM_BACKEND_VALIDATED_BACKEND" = "$backend" ] && [ "$FM_BACKEND_VALIDATED_TARGET" = "$target" ] || return 1
      if [ "$backend" = t3code ]; then
        fm_backend_source t3code && fm_backend_t3code_server_for_meta "$meta" "$server" >/dev/null || return 1
      fi
      recorded=$(record_field "$meta" "${backend%code}_server")
      [ -z "$server" ] || [ "$server" = "$recorded" ] || { EVIDENCE_REASON="metadata and ledger name different creation servers"; return 1; }
      [ -n "$server" ] || server=$recorded
    else
      meta=
      [ "$(inc_get "$1" '.route.spawn_gen // empty')" = "$1" ] || { EVIDENCE_REASON="the durable route lacks this exact generation"; return 1; }
    fi
    [ -n "$server" ] || { EVIDENCE_REASON="the durable route lacks a creation-server identity"; return 1; }
  fi
  if [ "$backend" = t3code ]; then
    fm_backend_source t3code || return 1
    fm_backend_t3code_server_matches "$server" || { EVIDENCE_REASON="T3 creation server does not match the current credential"; return 1; }
  fi
  state=$(route_local_state "$1") || return 1
  [ "$state" = missing ] || return 1
  [ "$backend" != tmux ] || return 0
  verdict=$(fm_control_endpoint_absence_verdict "$backend" "$target" "$meta" "$server")
  EVIDENCE_REASON=${verdict#*$'\t'}
  [ "${verdict%%$'\t'*}" = gone ]
}

# remote_disposition_fetch <task> <operation> <out-file>: ask the host for the
# token-scoped disposition, bounded and outside the ledger lock; the caller
# still holds the supervisor lifecycle episode while collecting evidence.
remote_disposition_fetch() {
  local out
  remote_owner "$1" || return 1
  [ "$REMOTE_OWNER_STATE" = "$HOLDER_STATE" ] || return 1
  out=$(FM_HOME="$REMOTE_OWNER" FM_STATE_OVERRIDE="$REMOTE_OWNER_STATE" FM_CONFIG_OVERRIDE="$REMOTE_OWNER_CONFIG" FM_DATA_OVERRIDE="$REMOTE_OWNER_DATA" \
    fm_run_timed "$REMOTE_CALL_TIMEOUT" "$SCRIPT_DIR/fm-on.sh" "$1" \
      fm-remote-secondmate-control.sh disposition "$1" --operation "$2" </dev/null 2>/dev/null) || return 1
  printf '%s\n' "$out" | sed -n 's/^seat_disposition=//p' | tail -1 > "$3"
  [ -s "$3" ]
}

# --- argument parsing ---------------------------------------------------------

CMD=${1:-}
shift 2>/dev/null || true
TASK='' MODEL='' HOLDER='' HARNESS='' DIGEST_ARG='' EPOCH_ARG='' RAW_LAUNCH=0
GEN='' PREV_GEN='-' PREV_GEN_SET=0 KIND='' ROUTE_FILE='' RESPONSE_FILE='' REASON='' LIMIT='' STATE_DIR_ARG=''
ALLOWANCES=''
case "$CMD" in
  show-t3)
    T3_TARGET=${1:-}
    T3_SERVER=${2:-}
    [ "$#" -eq 2 ] && [ -n "$T3_TARGET" ] && [ -n "$T3_SERVER" ] || usage
    shift 2
    ;;
  reserve|dispatch|confirm|release|reclaim|reconcile-remote|show)
    TASK=${1:-}
    shift 2>/dev/null || true
    id_ok "$TASK" || usage
    ;;
esac
case "$CMD" in
  reserve|dispatch|confirm|release|reclaim|reconcile-remote)
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --generation) GEN=${2:-}; shift 2 || usage ;;
        --previous-generation) PREV_GEN=${2:-}; PREV_GEN_SET=1; shift 2 || usage ;;
        --model) MODEL=${2:-}; shift 2 || usage ;;
        --harness) HARNESS=${2:-}; shift 2 || usage ;;
        --holder-pid) HOLDER=${2:-}; shift 2 || usage ;;
        --kind) KIND=${2:-}; shift 2 || usage ;;
        --raw-launch) RAW_LAUNCH=1; shift ;;
        --route-file) ROUTE_FILE=${2:-}; shift 2 || usage ;;
        --response-file) RESPONSE_FILE=${2:-}; shift 2 || usage ;;
        --reason) REASON=${2:-}; shift 2 || usage ;;
        --state-dir) STATE_DIR_ARG=${2:-}; shift 2 || usage ;;
        *) usage ;;
      esac
    done
    gen_ok "$GEN" || usage
    [ "$PREV_GEN" = - ] || gen_ok "$PREV_GEN" || usage
    ;;
esac
case "$CMD" in
  reserve)
    [ -n "$HOLDER" ] || usage
    [ -n "$KIND" ] || KIND=ship
    case "$KIND" in ship|scout|secondmate) ;; *) usage ;; esac
    [ "$PREV_GEN" != "$GEN" ] || usage
    ;;
  dispatch) [ -n "$ROUTE_FILE" ] || usage ;;
  release)
    case "$REASON" in prelaunch|cancelled|replaced|teardown) ;; *) usage ;; esac
    ;;
  reconcile-remote) [ -n "$RESPONSE_FILE" ] || usage ;;
  confirm|reclaim|show|show-t3) ;;
  reconcile)
    [ "${1:-}" = --limit ] && is_count "${2:-}" && [ "$#" -eq 2 ] || usage
    LIMIT=$2
    ;;
  serve-remotes) [ "$#" -eq 0 ] || usage ;;
  serve)
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --digest) DIGEST_ARG=${2:-}; shift 2 || usage ;;
        --epoch) EPOCH_ARG=${2:-}; shift 2 || usage ;;
        --allowance)
          case "${2:-}" in
            *=*) { is_count "${2#*=}" && pool_ok "${2%%=*}"; } || usage ;;
            *) usage ;;
          esac
          ALLOWANCES="$ALLOWANCES${2}
"
          shift 2
          ;;
        *) usage ;;
      esac
    done
    case "$DIGEST_ARG" in ''|*[!0-9-]*) usage ;; esac
    case "$EPOCH_ARG" in [A-Za-z0-9]*.[0-9]*) ;; *) usage ;; esac
    case "$EPOCH_ARG" in *[!A-Za-z0-9.]*) usage ;; esac
    ;;
  *) usage ;;
esac

if ! resolve_authority; then
  case "$CMD" in serve-remotes|reconcile) exit 0 ;; esac
  unavailable "this home's fleet root cannot be resolved from its secondmate parent binding"
fi

# A marked home whose own parent binding still reaches a local root records
# that root now, so a later loss of the binding still leaves the home able to
# name the authority that governs it.
if [ "$ROOT_ORPHAN" -eq 0 ] && [ "$ROOT_REMOTE" -eq 0 ]; then
  authority_record_publish "$ROOT_CALLER_HOME" "$ROOT_HOME" || true
fi

# The ledger this home's operations act on, and the policy that governs it.
LEDGER=''
LOCK=''
if [ "$ROOT_UNPROVEN" -eq 1 ]; then
  # This home cannot prove the fleet root that governs it, so it owns no seat
  # authority: no policy arms the guard and no ledger of its own is touched.
  # The seat guard stays inert here, exactly as it does for a home with no
  # pool declaration, so dispatch from a firstmate home in its own right
  # keeps working.
  LEDGER_STATE=''
  LEDGER=''
  LOCK=''
  POLICY=''
  DELIVERED=''
elif [ "$ROOT_REMOTE" -eq 1 ]; then
  LEDGER_STATE=$ROOT_STATE
  DELIVERED=$ROOT_STATE/fleet-seats/policy.json
  if [ -e "$DELIVERED" ] || [ -L "$DELIVERED" ]; then
    POLICY=$DELIVERED
  else
    POLICY=$ROOT_CONFIG/fleet-seats
  fi
else
  LEDGER_STATE=$ROOT_STATE
  POLICY=$ROOT_CONFIG/fleet-seats
  DELIVERED=
fi
[ -n "$LEDGER" ] || LEDGER=$LEDGER_STATE/fleet-seats
[ -n "$LOCK" ] || LOCK=$LEDGER_STATE/.fleet-seats.lock

declared() {
  [ -n "$POLICY" ] || return 1
  [ -e "$POLICY" ] || [ -L "$POLICY" ] || return 1
  if [ -n "$DELIVERED" ] && [ "$POLICY" = "$DELIVERED" ] && [ -f "$DELIVERED" ] && [ ! -L "$DELIVERED" ] \
    && { cmp -s "$DELIVERED" <(printf '{"pools":[]}\n') \
      || jq -se 'length == 1 and (.[0] | type == "object" and .pools == [])' "$DELIVERED" >/dev/null 2>&1; }; then
    return 1
  fi
  return 0
}

# Reserve opts out without a declaration; existing ledger transitions remain available.
OPT_OUT=0
if [ "$ROOT_UNPROVEN" -eq 1 ]; then
  # No provable authority: every operation is inert. Nothing is reserved,
  # confirmed, released, or written, and no ledger of this home's own is
  # created, so the home can never hold a seat authority of its own.
  exit 0
fi
case "$CMD" in
  reserve) declared || { [ -d "$LEDGER/holders" ] || exit 0; OPT_OUT=1; } ;;
  dispatch|confirm|release|reclaim|reconcile-remote|show|show-t3)
    declared || [ -d "$LEDGER/holders" ] || exit 0
    ;;
  reconcile) [ -d "$LEDGER/holders" ] || exit 0 ;;
  serve-remotes)
    [ "$ROOT_SELF" -eq 1 ] || exit 0
    if [ ! -e "$ROOT_CONFIG/fleet-seats" ] && [ ! -L "$ROOT_CONFIG/fleet-seats" ] \
      && [ ! -d "$ROOT_STATE/fleet-seats" ]; then
      exit 0
    fi
    ;;
esac

command -v jq >/dev/null 2>&1 || unavailable "jq is not installed"
TMPD=$(mktemp -d "${TMPDIR:-/tmp}/fm-fleet-seats.XXXXXX") || unavailable "cannot create a scratch directory"
LOCK_HELD=
LIFECYCLE_JOINED=
REGISTRY_ERROR=
LEDGER_ERROR=
EVIDENCE_REASON=
cleanup() {
  unlock
  lifecycle_leave
  rm -rf "$TMPD"
}
trap cleanup EXIT

CALLER_STATE=$(canon_dir "$STATE") || unavailable "this home's state directory $STATE is missing"
HOLDER_STATE=$CALLER_STATE
if [ -n "$STATE_DIR_ARG" ]; then
  [ "$CMD" = reclaim ] && [ "$ROOT_SELF" -eq 1 ] || usage
  HOLDER_STATE=$(canon_dir "$STATE_DIR_ARG") || refuse "state directory $STATE_DIR_ARG is missing"
  [ "$HOLDER_STATE" = "$STATE_DIR_ARG" ] || refuse "--state-dir must be canonical"
  registry_homes || unavailable "${REGISTRY_ERROR:-the secondmate registry cannot be read}"
  grep -Fxq -- "$HOLDER_STATE" "$TMPD/local-homes" || refuse "$HOLDER_STATE is not a registered home of this fleet"
fi

load_or_refuse() {
  holder_load "$HOLDER_STATE" "$TASK" || unavailable "the seat holder record for $TASK is malformed or names another holder"
}

# --- read-only ------------------------------------------------------------------

if [ "$CMD" = show-t3 ]; then
  ledger_scan || unavailable "${LEDGER_ERROR:-the fleet ledger could not be read}"
  for record in "$LEDGER/holders/"*.json; do
    [ -f "$record" ] || continue
    jq -c --arg t "$T3_TARGET" --arg server "$T3_SERVER" '
      select(any(.incarnations[];
        .route.backend == "t3code" and .route.target == $t and .route.server_identity == $server))
    ' "$record" || unavailable "cannot read T3 endpoint ownership"
  done
  exit 0
fi

if [ "$CMD" = show ]; then
  load_or_refuse
  [ -z "$HOLDER_JSON" ] || printf '%s\n' "$HOLDER_JSON"
  exit 0
fi

# --- reserve --------------------------------------------------------------------

# reserve_apply <pool|-> <in-pool-already 0|1>: the generation checks and the
# new incarnation, under the ledger lock with HOLDER_JSON loaded. Prints
# "existing" for an idempotent retry.
reserve_apply() {
  local existing_model others identity model
  model=$(normalize_model "$MODEL") || unavailable "cannot resolve the seat model for $TASK"
  if inc_exists "$GEN"; then
    case "$(inc_get "$GEN" .lifecycle)" in
      reserved|confirmed) ;;
      *) refuse "generation $GEN of $TASK is already terminal; a new episode needs a new generation" ;;
    esac
    existing_model=$(inc_get "$GEN" '.model // ""')
    [ "$existing_model" = "$model" ] \
      || refuse "generation $GEN of $TASK is already reserved for model ${existing_model:-unresolved}, not $MODEL"
    RESERVE_EXISTING=1
    return 0
  fi
  if [ -n "$HOLDER_JSON" ]; then
    others=$(printf '%s\n' "$HOLDER_JSON" | jq -r --arg p "$PREV_GEN" \
      '.incarnations[] | select((.lifecycle == "reserved" or .lifecycle == "confirmed") and .generation != $p) | .generation' | head -1)
    [ -z "$others" ] \
      || refuse "an earlier launch of $TASK (generation $others) is still unresolved; reconcile or reclaim it before starting another"
  fi
  identity=$(fm_pid_identity "$HOLDER" 2>/dev/null || true)
  if [ -z "$HOLDER_JSON" ]; then
    HOLDER_JSON=$(jq -cn --arg s "$HOLDER_STATE" --arg t "$TASK" --arg schema "$HOLDER_SCHEMA" \
      '{schema: $schema, state_dir: $s, task: $t, revision: 0, incarnations: []}')
  fi
  holder_mutate '.incarnations += [{generation: $g,
      previous_generation: (if $p == "-" then null else $p end), kind: $k, model: $m,
      policy_digest_at_reserve: $d, lifecycle: "reserved", launch_phase: "prepared",
      owner_pid: ($o | tonumber), owner_pid_identity: $i, route: null,
      startup_confirmed: false, disposition: null}]' \
    --arg g "$GEN" --arg p "$PREV_GEN" --arg k "$KIND" --arg m "$model" --arg d "$DIGEST" \
    --arg o "$HOLDER" --arg i "$identity" || unavailable "cannot write the seat holder record for $TASK"
  RESERVE_EXISTING=0
}

# --- transitions shared by the lifecycle verbs --------------------------------------

set_terminal() {  # <generation> <released|reclaimed> <reason> <source>
  holder_mutate '(.incarnations[] | select(.generation == $g)) |= (.lifecycle = $l
      | .disposition = {reason: $r, source: $src, generation: $g, route: .route,
          operation: (.route.operation // null)})' \
    --arg g "$1" --arg l "$2" --arg r "$3" --arg src "$4"
}

set_confirmed() {  # <generation>
  holder_mutate '(.incarnations[] | select(.generation == $g)) |= (.lifecycle = "confirmed"
      | .launch_phase = "started" | .startup_confirmed = true)' \
    --arg g "$1"
}

# lifecycle_join_for <generation>: join the episode when this holder is a
# supervisor. Must run before the ledger lock.
lifecycle_join_for() {
  [ "$(inc_get "$1" .kind)" = secondmate ] || return 0
  lifecycle_join "$HOLDER_STATE" "$TASK"
}

# relock_and_reload <revision>: take the ledger lock and reload; a record that
# moved since the evidence was collected invalidates it.
relock_and_reload() {
  lock_or_refuse "$LOCK"
  load_or_refuse
  [ -n "$HOLDER_JSON" ] && [ "$(holder_revision)" = "$1" ] \
    || refuse "the seat record for $TASK changed while its evidence was collected; retry with fresh evidence"
}

# --- remote disposition decoding ---------------------------------------------------

# apply_remote_disposition <response-file>: validate one host disposition for
# GEN and apply it. Runs under the ledger lock with HOLDER_JSON loaded.
apply_remote_disposition() {
  local resp=$1 op disposition actual prev_resp prev old_stopped actual_model requested_model route
  op=$(inc_get "$GEN" '.route.operation // empty')
  [ -n "$op" ] || refuse "generation $GEN of $TASK has no dispatched remote operation"
  jq -e --arg schema "$OPERATION_SCHEMA" --arg t "$TASK" --arg op "$op" '
    .schema == $schema and .complete == true and .task == $t and .operation == $op
    and .requested_generation == $op
    and (.disposition | IN("prelaunch", "started", "existing", "cancelled", "dead-after-start", "unknown"))
    and (.actual_generation == null or (.actual_generation | type == "string" and test("^[A-Za-z0-9._-]+$")))
    and (.previous_generation == null or (.previous_generation | type == "string"))
    and (.old_stopped | type == "boolean") and (.startup_confirmed | type == "boolean")
    and (.old_destroyed == null or (.old_destroyed | type == "boolean"))
    and (.actual_model == null or (.actual_model | type == "string" and length > 0))
    and (.route == null or (.route | type == "object" and .placement == "remote"
      and (.backend | type == "string") and (.target | type == "string" and length > 0)))
  ' "$resp" >/dev/null 2>&1 || uncertain "the host disposition for $TASK generation $GEN is malformed or belongs to another operation"
  disposition=$(jq -r .disposition "$resp")
  actual=$(jq -r '.actual_generation // empty' "$resp")
  prev_resp=$(jq -r '.previous_generation // empty' "$resp")
  prev=$(inc_get "$GEN" '.previous_generation // empty')
  old_stopped=$(jq -r .old_stopped "$resp")
  actual_model=$(jq -r '.actual_model // empty' "$resp")
  requested_model=$(inc_get "$GEN" '.model // ""')
  route=$(jq -c --arg op "$op" --argjson parent "$(inc_get "$GEN" .route)" '
    .route // null | if . == null then . else
      . + {operation: $op, host: $parent.host, remote_root: $parent.remote_root}
    end' "$resp")
  if [ "$old_stopped" = true ]; then
    [ -n "$prev" ] && [ "$prev_resp" = "$prev" ] \
      || uncertain "the host reports a stopped predecessor for $TASK that does not match generation ${prev:-none}"
  fi
  release_stopped_predecessor() {
    [ "$old_stopped" = true ] || return 0
    inc_exists "$prev" || return 0
    case "$(inc_get "$prev" .lifecycle)" in
      reserved|confirmed)
        [ "$(inc_get "$prev" .startup_confirmed)" = true ] || [ "$(jq -r '.old_destroyed // false' "$resp")" = true ] \
          || uncertain "the host did not prove destruction of $TASK's unconfirmed predecessor $prev"
        set_terminal "$prev" released old-stopped reconcile-remote || unavailable "cannot record $TASK's stopped predecessor"
        ;;
    esac
  }
  if { [ "$disposition" = existing ] || [ "$disposition" = dead-after-start ]; } && [ "$actual" != "$GEN" ]; then
    [ "$GEN" = "$op" ] && [ "$(inc_get "$GEN" .lifecycle)" = reserved ] \
      && [ -n "$actual" ] && [ "$route" != null ] && [ "$(jq -r .startup_confirmed "$resp")" = true ] \
      || uncertain "the host's disposition for $TASK does not bind a confirmed existing generation to its candidate"
    [ "$old_stopped" = false ] || uncertain "an existing disposition cannot report a stopped predecessor"
    if inc_exists "$actual"; then
      case "$(inc_get "$actual" .lifecycle)" in
        reserved|confirmed)
          holder_mutate '(.incarnations[] | select(.generation == $g)) |= (.route = $r
              | if $am != "" then .model = $am else . end)' \
            --arg g "$actual" --argjson r "$route" --arg am "$actual_model" || unavailable "cannot record $TASK's existing route"
          set_confirmed "$actual" || unavailable "cannot confirm $TASK's existing generation"
          ;;
        *) [ "$disposition" = dead-after-start ] || refuse "the host reports generation $actual of $TASK alive, but it is already terminal here; reconcile the route by hand" ;;
      esac
    else
      holder_mutate '.incarnations += [{generation: $a, previous_generation: null, kind: "secondmate",
          model: (if $am == "" then null else $am end), policy_digest_at_reserve: null,
          lifecycle: "confirmed", launch_phase: "started", owner_pid: null, owner_pid_identity: "",
          route: $r, startup_confirmed: true, disposition: null}]' \
        --arg a "$actual" --arg am "$actual_model" --argjson r "$route" || unavailable "cannot import $TASK's existing generation"
    fi
    set_terminal "$GEN" released prelaunch reconcile-remote || unavailable "cannot release $TASK's unsubmitted candidate"
    if [ "$disposition" = dead-after-start ]; then
      case "$(inc_get "$actual" .lifecycle)" in
        reserved|confirmed) set_terminal "$actual" reclaimed dead-after-start reconcile-remote || unavailable "cannot reclaim $TASK's existing generation" ;;
      esac
      echo "fleet-seats: reclaimed id=$TASK generation=$actual (candidate $GEN released)"
    else
      echo "fleet-seats: existing id=$TASK generation=$actual (candidate $GEN released)"
    fi
    return 0
  fi
  case "$disposition" in
    prelaunch)
      [ "$(inc_get "$GEN" .lifecycle)" = reserved ] || refuse "generation $GEN of $TASK is not a pending candidate"
      [ "$old_stopped" = false ] || uncertain "a prelaunch refusal cannot report a stopped predecessor"
      set_terminal "$GEN" released prelaunch reconcile-remote || unavailable "cannot release $TASK's refused candidate"
      echo "fleet-seats: released id=$TASK generation=$GEN reason=prelaunch"
      ;;
    started|existing)
      [ "$actual" = "$GEN" ] && [ "$(jq -r .startup_confirmed "$resp")" = true ] && [ "$route" != null ] \
        || uncertain "the host's $disposition disposition for $TASK does not name generation $GEN with a confirmed startup"
      [ "$disposition" != existing ] || { [ "$GEN" != "$op" ] && [ "$old_stopped" = false ]; } \
        || uncertain "the host's existing disposition for $TASK does not bind its observing operation"
      case "$(inc_get "$GEN" .lifecycle)" in reserved|confirmed) ;; *) refuse "generation $GEN of $TASK is already terminal" ;; esac
      holder_mutate '(.incarnations[] | select(.generation == $g)) |= (.route = $r
          | if $am != "" and $am != (.model // "") then .requested_model = .model | .model = $am else . end)' \
        --arg g "$GEN" --argjson r "$route" --arg am "$actual_model" || unavailable "cannot record $TASK's confirmed route"
      set_confirmed "$GEN" || unavailable "cannot confirm $TASK's started generation"
      release_stopped_predecessor
      echo "fleet-seats: confirmed id=$TASK generation=$GEN"
      if [ -n "$actual_model" ] && [ "$actual_model" != "$requested_model" ]; then
        echo "fleet-seats: model-mismatch id=$TASK requested=${requested_model:-unresolved} actual=$actual_model (counted on the actual model; admission to a full pool refuses until it resolves)" >&2
      fi
      ;;
    cancelled)
      case "$(inc_get "$GEN" .lifecycle)" in reserved) ;; *) refuse "generation $GEN of $TASK is not a pending candidate" ;; esac
      # A dispatched candidate that reached the host is now what that host
      # records, so keep its bound route: a later launch replaces this
      # generation rather than an older one (bin/fm-remote-generation-lib.sh).
      if [ "$route" != null ]; then
        holder_mutate '(.incarnations[] | select(.generation == $g)).route = $r' \
          --arg g "$GEN" --argjson r "$route" || unavailable "cannot record $TASK's cancelled route"
      fi
      set_terminal "$GEN" released cancelled reconcile-remote || unavailable "cannot release $TASK's cancelled candidate"
      release_stopped_predecessor
      echo "fleet-seats: released id=$TASK generation=$GEN reason=cancelled"
      ;;
    dead-after-start)
      [ "$actual" = "$GEN" ] && [ "$(jq -r .startup_confirmed "$resp")" = true ] \
        || uncertain "the host's death report for $TASK does not name the started generation $GEN"
      case "$(inc_get "$GEN" .lifecycle)" in reserved|confirmed) ;; *) echo "fleet-seats: already terminal id=$TASK generation=$GEN"; return 0 ;; esac
      set_terminal "$GEN" reclaimed dead-after-start reconcile-remote || unavailable "cannot reclaim $TASK's dead generation"
      release_stopped_predecessor
      echo "fleet-seats: reclaimed id=$TASK generation=$GEN"
      ;;
    unknown)
      release_stopped_predecessor
      uncertain "the host cannot yet account for $TASK generation $GEN"
      ;;
  esac
}

if [ "$CMD" = reserve ] && [ "$OPT_OUT" -eq 1 ]; then
  load_or_refuse
  [ -n "$HOLDER_JSON" ] || exit 0
  fm_pid_alive "$HOLDER" || unavailable "holder pid $HOLDER is not a running process"
  [ "$KIND" != secondmate ] || lifecycle_join "$HOLDER_STATE" "$TASK"
  lock_or_refuse "$LOCK"
  declared && unavailable "the fleet seat policy returned before the successor was recorded; retry admission"
  load_or_refuse
  if ! inc_exists "$GEN" && [ "$PREV_GEN" = - ] && [ "$PREV_GEN_SET" -eq 0 ]; then
    PREV_GEN=$(printf '%s\n' "$HOLDER_JSON" | jq -r '.incarnations | last | select(.lifecycle == "released" or .lifecycle == "reclaimed") | .generation // "-"')
    [ -n "$PREV_GEN" ] || PREV_GEN=-
  fi
  DIGEST=$(policy_digest <(printf '{"pools":[]}\n'))
  reserve_apply
  echo "fleet-seats: recorded id=$TASK generation=$GEN (existing holder successor during policy opt-out)"
  exit 0
fi

# --- lifecycle verbs -------------------------------------------------------------

case "$CMD" in
  dispatch|confirm|release|reclaim|reconcile-remote)
    load_or_refuse
    if [ -z "$HOLDER_JSON" ] || ! inc_exists "$GEN"; then
      case "$CMD" in
        release|reclaim)
          echo "fleet-seats: no seat held id=$TASK generation=$GEN"
          exit 0
          ;;
        *) refuse "no seat is reserved for $TASK generation $GEN" ;;
      esac
    fi
    lifecycle_join_for "$GEN"
    ;;
esac

if [ "$CMD" = dispatch ]; then
  private_file_ok "$ROUTE_FILE" || refuse "the route file $ROUTE_FILE is not a private regular file"
  jq -e --arg g "$GEN" '
    type == "object" and (.placement | IN("local", "remote"))
    and (if .placement == "local" then
          (.backend | type == "string" and length > 0) and (.target | type == "string" and length > 0)
          and .spawn_gen == $g and .host == null and .remote_root == null
        else
          (.host | type == "string" and length > 0) and (.remote_root | type == "string" and length > 0)
          and (.home | type == "string" and length > 0) and .operation == $g
        end)
  ' "$ROUTE_FILE" >/dev/null 2>&1 || refuse "the route file for $TASK generation $GEN is malformed"
  if [ "$(jq -r .placement "$ROUTE_FILE")" = local ]; then
    fm_backend_is_known "$(jq -r .backend "$ROUTE_FILE")" || refuse "the route for $TASK names an unknown backend"
  fi
  owner=$(inc_get "$GEN" '.owner_pid // empty')
  if [ -z "$owner" ] || ! holder_alive "$owner" "$(inc_get "$GEN" '.owner_pid_identity // ""')" \
    || ! fm_sm_lifecycle_is_ancestor "$owner"; then
    refuse "only the process that reserved $TASK generation $GEN may dispatch its launch"
  fi
  lock_or_refuse "$LOCK"
  load_or_refuse
  case "$(inc_get "$GEN" .lifecycle):$(inc_get "$GEN" .launch_phase)" in
    reserved:prepared) ;;
    reserved:dispatching|reserved:started|confirmed:*)
      echo "fleet-seats: already-dispatched id=$TASK generation=$GEN (never deliver a launch twice)"
      exit "$EXIT_UNCERTAIN"
      ;;
    *) refuse "generation $GEN of $TASK is not a prepared reservation" ;;
  esac
  route=$(jq -c . "$ROUTE_FILE") || refuse "cannot read the dispatch route for $TASK"
  if [ "$(printf '%s' "$route" | jq -r '.backend // empty')" = tmux ] \
    && [ "$(printf '%s' "$route" | jq -r .placement)" = local ]; then
    socket=$(tmux display-message -p '#{socket_path}' 2>/dev/null) || socket=
    case "$socket" in
      /*) route=$(printf '%s' "$route" | jq -c --arg s "$socket" '.socket_path = $s') || refuse "cannot bind the tmux socket for $TASK" ;;
      *) route=$(printf '%s' "$route" | jq -c 'del(.socket_path)') || refuse "cannot normalize the tmux route for $TASK" ;;
    esac
  fi
  holder_mutate '(.incarnations[] | select(.generation == $g)) |= (.launch_phase = "dispatching" | .route = $r)' \
    --arg g "$GEN" --argjson r "$route" || unavailable "cannot record the dispatch for $TASK"
  echo "fleet-seats: dispatched id=$TASK generation=$GEN"
  exit 0
fi

if [ "$CMD" = confirm ]; then
  if [ "$(inc_get "$GEN" .lifecycle)" = confirmed ]; then
    echo "fleet-seats: confirmed id=$TASK generation=$GEN (already)"
    exit 0
  fi
  [ "$(inc_get "$GEN" .lifecycle)" = reserved ] || refuse "generation $GEN of $TASK is terminal"
  [ "$(inc_get "$GEN" '.route.placement // ""')" = local ] \
    || refuse "generation $GEN of $TASK has no dispatched local route; a remote supervisor is confirmed from its host disposition"
  revision=$(holder_revision)
  state=$(route_local_state "$GEN")
  [ "$state" = alive ] || uncertain "the endpoint for $TASK generation $GEN reads '$state', not alive"
  relock_and_reload "$revision"
  set_confirmed "$GEN" || unavailable "cannot confirm $TASK generation $GEN"
  echo "fleet-seats: confirmed id=$TASK generation=$GEN"
  exit 0
fi

if [ "$CMD" = release ]; then
  lifecycle=$(inc_get "$GEN" .lifecycle)
  case "$lifecycle" in
    released|reclaimed)
      echo "fleet-seats: already terminal id=$TASK generation=$GEN"
      exit 0
      ;;
  esac
  phase=$(inc_get "$GEN" .launch_phase)
  revision=$(holder_revision)
  case "$REASON" in
    prelaunch)
      [ "$lifecycle:$phase" = reserved:prepared ] \
        || refuse "generation $GEN of $TASK was already dispatched; only proven cancellation or recovery can release it"
      ;;
    cancelled)
      [ "$lifecycle" = reserved ] || refuse "generation $GEN of $TASK already started; it is released by replacement, teardown, or reclaim"
      if [ "$phase" != prepared ]; then
        [ "$(inc_get "$GEN" '.route.placement // ""')" = local ] \
          || refuse "a remote candidate is cancelled only by its host disposition"
        # The launch owner's own rollback closed its endpoint: its own view of
        # that exact endpoint as missing is the structural proof (it addresses
        # the same server it created the endpoint on). Anyone else needs the
        # backend's absence proof.
        owner=$(inc_get "$GEN" '.owner_pid // empty')
        backend=$(inc_get "$GEN" '.route.backend // empty')
        if [ "$backend" != rex ] && [ "$backend" != t3code ] && [ -n "$owner" ] && holder_alive "$owner" "$(inc_get "$GEN" '.owner_pid_identity // ""')" \
          && fm_sm_lifecycle_is_ancestor "$owner" && [ "$(route_local_state "$GEN")" = missing ]; then
          :
        else
          route_local_gone "$GEN" \
            || uncertain "the submitted launch endpoint for $TASK generation $GEN is not proven destroyed${EVIDENCE_REASON:+: $EVIDENCE_REASON}"
        fi
      fi
      ;;
    replaced)
      [ -n "$(printf '%s\n' "$HOLDER_JSON" | jq -r --arg g "$GEN" \
        '.incarnations[] | select((.lifecycle == "reserved" or .lifecycle == "confirmed") and .previous_generation == $g) | .generation')" ] \
        || refuse "no counted replacement names generation $GEN of $TASK as its predecessor"
      case "$(inc_get "$GEN" '.route.placement // ""')" in
        local)
          state=$(route_local_state "$GEN")
          case "$state" in
            dead)
              [ "$(inc_get "$GEN" .startup_confirmed)" = true ] \
                || uncertain "the unconfirmed predecessor $TASK generation $GEN holds only a shell; its submitted launch may still execute"
              ;;
            missing) route_local_gone "$GEN" || uncertain "the old endpoint for $TASK is not proven stopped${EVIDENCE_REASON:+: $EVIDENCE_REASON}" ;;
            *) uncertain "the old endpoint for $TASK generation $GEN reads '$state', so its agent is not proven stopped" ;;
          esac
          ;;
        *) refuse "generation $GEN of $TASK has no local route whose stop can be verified here" ;;
      esac
      ;;
    teardown)
      if [ "$(inc_get "$GEN" .launch_phase)" != prepared ]; then
        case "$(inc_get "$GEN" '.route.placement // ""')" in
          local)
            state=$(route_local_state "$GEN")
            case "$state" in
              dead)
                [ "$(inc_get "$GEN" .startup_confirmed)" = true ] \
                  || uncertain "the unconfirmed launch $TASK generation $GEN may still execute in its shell"
                ;;
              missing) route_local_gone "$GEN" || uncertain "the cleanup endpoint for $TASK generation $GEN is not proven destroyed${EVIDENCE_REASON:+: $EVIDENCE_REASON}" ;;
              *) uncertain "the cleanup endpoint for $TASK generation $GEN reads '$state', so its agent is not proven stopped" ;;
            esac
            ;;
          remote)
            private_file_ok "$RESPONSE_FILE" || uncertain "cleanup has no host retirement evidence for $TASK generation $GEN"
            jq -e --arg t "$TASK" --argjson r "$(inc_get "$GEN" .route)" '
              .task == $t and (.generation | type == "string" and length > 0)
              and .generation == $r.spawn_gen and .home == $r.home
              and .backend == $r.backend and .target == $r.target and .destroyed == true
            ' "$RESPONSE_FILE" >/dev/null 2>&1 \
              || uncertain "host retirement evidence does not prove destruction of $TASK generation $GEN"
            ;;
          *) uncertain "cleanup has no recorded route for $TASK generation $GEN" ;;
        esac
      fi
      ;;
  esac
  relock_and_reload "$revision"
  set_terminal "$GEN" released "$REASON" release || unavailable "cannot release $TASK generation $GEN"
  echo "fleet-seats: released id=$TASK generation=$GEN reason=$REASON"
  exit 0
fi

if [ "$CMD" = reconcile-remote ]; then
  remote_owner "$TASK" && [ "$REMOTE_OWNER_STATE" = "$HOLDER_STATE" ] \
    || refuse "only the registered owning home accounts for remote supervisor $TASK"
  private_file_ok "$RESPONSE_FILE" || refuse "the response file $RESPONSE_FILE is not a private regular file"
  lock_or_refuse "$LOCK"
  load_or_refuse
  inc_exists "$GEN" || refuse "no seat is reserved for $TASK generation $GEN"
  apply_remote_disposition "$RESPONSE_FILE"
  exit 0
fi

if [ "$CMD" = reclaim ]; then
  lifecycle=$(inc_get "$GEN" .lifecycle)
  case "$lifecycle" in
    released|reclaimed) echo "fleet-seats: already terminal id=$TASK generation=$GEN"; exit 0 ;;
  esac
  kind=$(inc_get "$GEN" .kind)
  phase=$(inc_get "$GEN" .launch_phase)
  owner=$(inc_get "$GEN" '.owner_pid // empty')
  if [ -n "$owner" ] && holder_alive "$owner" "$(inc_get "$GEN" '.owner_pid_identity // ""')"; then
    uncertain "the process that launched $TASK generation $GEN (pid $owner) is still running"
  fi
  meta="$HOLDER_STATE/$TASK.meta"
  if [ "$kind" != secondmate ] && [ -f "$meta" ] && [ "$(meta_generation "$meta")" = "$GEN" ]; then
    uncertain "$kind task $TASK still records generation $GEN; its seat is released by cleanup"
  fi
  revision=$(holder_revision)
  placement=$(inc_get "$GEN" '.route.placement // ""')
  if [ "$placement" = remote ]; then
    op=$(inc_get "$GEN" '.route.operation // empty')
    remote_disposition_fetch "$TASK" "$op" "$TMPD/disposition" \
      || uncertain "the host did not report a disposition for $TASK operation $op"
    chmod 0600 "$TMPD/disposition"
    relock_and_reload "$revision"
    apply_remote_disposition "$TMPD/disposition"
    exit 0
  fi
  verdict=
  if [ "$phase" = prepared ]; then
    verdict='never-dispatched'
  elif [ -z "$placement" ]; then
    uncertain "generation $GEN of $TASK has no recorded route, so its launch cannot be proven finished"
  else
    state=$(route_local_state "$GEN")
    case "$state" in
      alive)
        if [ "$lifecycle" = reserved ]; then
          verdict=confirm
        else
          uncertain "the endpoint for $TASK generation $GEN is alive"
        fi
        ;;
      dead)
        [ "$lifecycle" = confirmed ] \
          || uncertain "the endpoint for $TASK generation $GEN holds only a shell; a submitted launch may still execute there"
        verdict='dead-after-start'
        ;;
      missing)
        route_local_gone "$GEN" || uncertain "the endpoint for $TASK generation $GEN is not proven destroyed${EVIDENCE_REASON:+: $EVIDENCE_REASON}"
        verdict='endpoint-gone'
        ;;
      *) uncertain "the endpoint for $TASK generation $GEN reads '$state'" ;;
    esac
  fi
  if [ "$verdict" != never-dispatched ] && { [ -e "$meta" ] || [ -L "$meta" ]; }; then
    META_LOCK_PATH=$(fm_meta_lock_path "$meta") || refuse "metadata lock path is invalid for $TASK"
    fm_lock_acquire_wait_max "$META_LOCK_PATH" "$LOCK_WAIT" || unavailable "the task record for $TASK stayed locked"
    trap 'fm_lock_release "$META_LOCK_PATH" || true; cleanup' EXIT
    if [ "$kind" = secondmate ] && [ -f "$meta" ]; then
      mg=$(meta_generation "$meta")
      [ -z "$mg" ] || [ "$mg" = "$GEN" ] || [ "$lifecycle" = reserved ] || ! inc_exists "$mg" \
        || [ "$(inc_get "$mg" .lifecycle)" = released ] || [ "$(inc_get "$mg" .lifecycle)" = reclaimed ] \
        || refuse "task $TASK now records generation $mg; the evidence about $GEN is stale"
    fi
  fi
  relock_and_reload "$revision"
  if [ "$verdict" = confirm ]; then
    set_confirmed "$GEN" || unavailable "cannot confirm $TASK generation $GEN"
    echo "fleet-seats: confirmed id=$TASK generation=$GEN"
    exit 0
  fi
  set_terminal "$GEN" reclaimed "$verdict" reclaim || unavailable "cannot reclaim $TASK generation $GEN"
  echo "fleet-seats: reclaimed id=$TASK generation=$GEN ($verdict)"
  exit 0
fi

if [ "$CMD" = reconcile ]; then
  lock_or_refuse "$LOCK"
  ledger_scan || unavailable "${LEDGER_ERROR:-the seat ledger cannot be read}"
  unlock
  awk -F '\t' -v tick="$(($(date +%s) / 30))" '
    $4 == "reserved" || $4 == "confirmed" { rows[++n] = $0 }
    END { if (n) for (i = 0; i < n; i++) print rows[(tick + i) % n + 1] }
  ' "$TMPD/ledger" > "$TMPD/candidates"
  tried=0
  while IFS=$'\t' read -r st task gen lifecycle _model kind phase owner placement _prev owner_identity; do
    [ "$tried" -lt "$LIMIT" ] || break
    # A home below the root reconciles only its own holders in the shared ledger.
    [ "$ROOT_SELF" -eq 1 ] || [ "$st" = "$CALLER_STATE" ] || continue
    [ "$owner_identity" != - ] || owner_identity=
    holder_alive "$owner" "$owner_identity" && continue
    if [ "$lifecycle:$kind" = confirmed:secondmate ] && [ -f "$st/$task.meta" ] \
      && [ "$(meta_generation "$st/$task.meta")" = "$gen" ]; then
      continue
    fi
    if [ "$kind" != secondmate ] && [ -f "$st/$task.meta" ] \
      && [ "$(meta_generation "$st/$task.meta")" = "$gen" ]; then
      continue
    fi
    [ "$phase" != unknown ] || [ "$placement" != - ] || continue
    tried=$((tried + 1))
    args=(reclaim "$task" --generation "$gen")
    [ "$st" = "$CALLER_STATE" ] || args+=(--state-dir "$st")
    if out=$("$0" "${args[@]}" 2>&1); then
      printf '%s\n' "$out"
    else
      printf 'fleet-seats: skipped id=%s generation=%s: %s\n' "$task" "$gen" "$(printf '%s\n' "$out" | tail -1)"
    fi
  done < "$TMPD/candidates"
  exit 0
fi

# --- remote home ---------------------------------------------------------------

if [ "$ROOT_REMOTE" -eq 1 ]; then
  [ "$CMD" != serve-remotes ] || exit 0
  REQDIR=$LEDGER/requests

  if [ "$CMD" = serve ]; then
    mkdir -p "$REQDIR" || unavailable "cannot create $REQDIR"
    cat > "$TMPD/delivered" || unavailable "cannot read the delivered policy"
    validate_pools "$TMPD/delivered" || unavailable "the delivered policy is malformed"
    [ "$(policy_digest "$TMPD/delivered")" = "$DIGEST_ARG" ] || unavailable "the delivered policy does not match digest $DIGEST_ARG"
    ISSUER=${EPOCH_ARG%.*}
    SEQ=${EPOCH_ARG##*.}
    # Replay identity uses effective allowances: absent pools get zero and the
    # final declaration wins, just as the grant loop below consumes them.
    SERVE_ALLOWANCES=$(jq -cn --slurpfile policy "$TMPD/delivered" --arg a "$ALLOWANCES" '
      ($a | split("\n") | map(select(length > 0) | split("=") |
        {key: .[0], value: (.[1] | tonumber)}) | from_entries) as $given |
      $policy[0].pools | map({key: .name, value: ($given[.name] // 0)}) | from_entries
    ') || unavailable "cannot normalize serve allowances"
    lock_or_refuse "$LOCK"
    registry_homes || unavailable "${REGISTRY_ERROR:-the secondmate registry cannot be read}"
    { [ ! -s "$TMPD/remote-ids" ] || [ "$(pool_count "$TMPD/delivered")" -eq 0 ]; } \
      || unavailable "remote descendants have unaccounted occupancy; this home cannot serve fleet seats"
    : > "$TMPD/adopted-hosts"
    if [ "$(pool_count "$TMPD/delivered")" -gt 0 ]; then
      jq -r '.pools[].models[]' "$TMPD/delivered" > "$TMPD/host-models"
      ledger_scan || unavailable "${LEDGER_ERROR:-the seat ledger cannot be read}"
      for meta in "$ROOT_STATE/parent-route"/*.meta; do
        [ -e "$meta" ] || [ -L "$meta" ] || continue
        verdict=$(meta_state "$meta" "$TMPD/host-models")
        [ "$verdict" != other ] || continue
        id=${meta##*/}
        id=${id%.meta}
        gen=$(meta_generation "$meta")
        gen_ok "$gen" || unavailable "host supervisor $id has unaccounted occupancy"
        if reservation=$(host_reservation "$id" "$gen"); then
          op=${reservation##*.seat-reservation.}
          # The retained reservation keeps the model the parent asked for, which
          # is not the model that runs when an observing operation bound an
          # already-running supervisor on another model. That receipt records
          # the generation and model it actually found, so it is the proof for
          # this generation and the request model is not compared.
          requested_model=-
          if [ "$op" != "$gen" ]; then
            receipt=$ROOT_STATE/parent-route/$id.seat-operation.$op
            [ -f "$receipt" ] && [ ! -L "$receipt" ] \
              && [ "$(record_field "$receipt" actual_generation)" = "$gen" ] \
              || unavailable "host supervisor $id has unaccounted occupancy"
            bound_model=$(record_field "$receipt" actual_model)
            if [ -n "$bound_model" ]; then
              [ "$bound_model" = "$(record_field "$meta" model)" ] \
                || unavailable "host supervisor $id has unaccounted occupancy"
            else
              requested_model=$(record_field "$meta" model)
            fi
          fi
          if ! private_file_ok "$reservation" \
            || ! jq -e --arg t "$id" --arg g "$op" --arg h "$ROOT_HOME" \
              --arg m "$(record_field "$meta" model)" --arg req "$requested_model" '
              .schema == "fm-fleet-seat-holder.v2" and .task == $t
              and (.incarnations | length == 1)
              and any(.incarnations[]; .generation == $g and .kind == "secondmate"
                and .lifecycle == "reserved" and .launch_phase == "dispatching"
                and (if $req == "-" then (.model | type == "string" and length > 0) or .model == null
                  else .model == (if $m == "-" or $m == "default" or $m == "" then null else $m end) end)
                and .route.placement == "remote"
                and .route.operation == $g and .route.home == $h)
            ' "$reservation" >/dev/null 2>&1; then
            unavailable "host supervisor $id has unaccounted occupancy"
          fi
          if jq -e --arg m "$(record_field "$meta" model)" '
              .incarnations[0].model == (if $m == "-" or $m == "default" or $m == "" then null else $m end)
            ' "$reservation" >/dev/null; then
            continue
          fi
        fi
        # No retained reservation proves parent accounting: a supervisor
        # launched before this home had seat pools, or one whose launch reply
        # was lost before the parent recorded it, has none to present. Adopt
        # it into this certificate so the first pooled serve can finish,
        # unless the same agent is already counted here under a matching
        # generation. A reservation that exists but does not validate is
        # still refused above.
        model=$(record_field "$meta" model)
        case "$model" in ''|default|-) model=- ;; esac
        if ! awk -F '\t' -v t="$id" -v g="$gen" -v m="$model" \
            '($4 == "reserved" || $4 == "confirmed") && $2 == t && $3 == g && ($5 == "-" || $5 == m) { found = 1 } END { exit !found }' \
            "$TMPD/ledger"; then
          accounted=0
          while IFS= read -r home_state; do
            if { [ -e "$home_state/$id.meta" ] || [ -L "$home_state/$id.meta" ]; } \
              && [ "$(meta_generation "$home_state/$id.meta" 2>/dev/null)" = "$gen" ]; then
              accounted=1
              break
            fi
          done < "$TMPD/local-homes"
          if [ "$accounted" -eq 0 ]; then
            printf '%s\t%s\t%s\t%s\tconfirmed\n' \
              "$ROOT_STATE/parent-route" "$id" "$gen" "$model" >> "$TMPD/adopted-hosts"
          fi
        fi
      done
    fi
    SERVED=$LEDGER/served.json
    if [ -e "$SERVED" ] || [ -L "$SERVED" ]; then
      if [ ! -f "$SERVED" ] || [ -L "$SERVED" ] \
        || ! jq -e '(.issuer | type == "string") and (.seq | type == "number") and (.digest | type == "string") and (.response | type == "object")' "$SERVED" >/dev/null 2>&1; then
        unavailable "the serve record of this home is malformed"
      fi
      last_issuer=$(jq -r .issuer "$SERVED")
      last_seq=$(jq -r .seq "$SERVED")
      [ "$last_issuer" = "$ISSUER" ] || unavailable "serve epoch $EPOCH_ARG comes from another fleet root issuer than $last_issuer"
      if [ "$SEQ" -lt "$last_seq" ]; then
        unavailable "serve epoch $EPOCH_ARG is older than the applied epoch $last_issuer.$last_seq"
      elif [ "$SEQ" -eq "$last_seq" ]; then
        [ "$(jq -r .digest "$SERVED")" = "$DIGEST_ARG" ] || unavailable "serve epoch $EPOCH_ARG was already applied to another policy"
        jq -e --argjson a "$SERVE_ALLOWANCES" '.allowances == $a' "$SERVED" >/dev/null \
          || unavailable "serve epoch $EPOCH_ARG was already applied with different allowances"
        jq -c .response "$SERVED"
        exit 0
      fi
    fi
    { cp "$TMPD/delivered" "$DELIVERED.tmp.$$" && mv -f "$DELIVERED.tmp.$$" "$DELIVERED"; } || unavailable "cannot store the delivered policy"
    POLICY=$DELIVERED
    DIGEST=$DIGEST_ARG
    # Reject requests the delivered policy no longer supports.
    for f in "$REQDIR"/*.req; do
      [ -f "$f" ] || continue
      request_model=$(record_field "$f" model)
      request_pool=$(record_field "$f" pool)
      current_pool=$(pool_for_model "$DELIVERED" "$request_model")
      current_pool=${current_pool%%$'\t'*}
      [ -n "$current_pool" ] || current_pool=@checks
      if [ "$(record_field "$f" policy)" != "$DIGEST_ARG" ] || [ "$request_pool" != "$current_pool" ]; then
        response=${f%.req}.rejected
        { printf 'nonce=%s\n' "$(record_field "$f" nonce)" > "$response.tmp.$$" \
          && mv -f "$response.tmp.$$" "$response"; } \
          || unavailable "cannot reject a stale seat request"
        rm -f "$f"
      fi
    done
    # Arrival order: oldest request first.
    for f in "$REQDIR"/*.req; do
      [ -f "$f" ] || continue
      printf '%s\t%s\n' "$(record_field "$f" at)" "$f"
    done | sort -n > "$TMPD/requests"
    jq -r '.pools[].name' "$DELIVERED" > "$TMPD/pools"
    while IFS= read -r pool; do
      allowance=0
      while IFS= read -r a; do
        [ -n "$a" ] || continue
        [ "${a%%=*}" != "$pool" ] || allowance=${a#*=}
      done <<EOF_ALLOW
$ALLOWANCES
EOF_ALLOW
      capacity=$(jq -r --arg p "$pool" '.pools[] | select(.name == $p) | .capacity' "$DELIVERED")
      pool_models "$DELIVERED" "$pool" > "$TMPD/models"
      if remote_home_holders "$TMPD/models" > "$TMPD/holders"; then
        :
      else
        rc=$?
        [ "$rc" -ne 4 ] || unavailable "$CONFLICT"
        unavailable "${LEDGER_ERROR:-the task records of this home cannot be read}"
      fi
      while IFS=$'\t' read -r _ f; do
        [ -f "$f" ] || continue
        [ "$(record_field "$f" pool)" = "$pool" ] || continue
        st=$(record_field "$f" state)
        task=$(record_field "$f" task)
        pid=$(record_field "$f" pid)
        gen=$(record_field "$f" nonce)
        if [ -z "$st" ] || ! id_ok "$task" || ! gen_ok "$gen" || ! holder_alive "$pid" "$(record_field "$f" pid_identity)"; then
          rm -f "$f"
          continue
        fi
        key=$(printf '%s\t%s' "$st" "$task")
        used=$(wc -l < "$TMPD/holders" | tr -d ' ')
        if grep -Fxq -- "$key" "$TMPD/holders" || [ "$used" -lt "$allowance" ]; then
          HOLDER_STATE=$st TASK=$task GEN=$gen PREV_GEN=$(record_field "$f" previous) KIND=$(record_field "$f" kind)
          MODEL=$(record_field "$f" model) HOLDER=$pid DIGEST=$DIGEST_ARG
          [ -n "$PREV_GEN" ] || PREV_GEN=-
          case "$KIND" in ship|scout|secondmate) ;; *) KIND=ship ;; esac
          holder_load "$st" "$task" || unavailable "the seat holder record for $task is malformed"
          if ( reserve_apply ) > "$TMPD/grant.out" 2>&1; then
            grep -Fxq -- "$key" "$TMPD/holders" || printf '%s\n' "$key" >> "$TMPD/holders"
          else
            printf 'nonce=%s\nreason=%s\n' "$gen" "$(tail -1 "$TMPD/grant.out")" > "${f%.req}.rejected.tmp.$$" \
              && mv -f "${f%.req}.rejected.tmp.$$" "${f%.req}.rejected"
          fi
        else
          {
            echo "nonce=$gen"
            echo "used=$((used + capacity - allowance))"
            echo "capacity=$capacity"
          } > "${f%.req}.denied.tmp.$$" && mv -f "${f%.req}.denied.tmp.$$" "${f%.req}.denied"
        fi
        rm -f "$f"
      done < "$TMPD/requests"
    done < "$TMPD/pools"
    for f in "$REQDIR"/*.req; do
      [ -f "$f" ] || continue
      [ "$(record_field "$f" pool)" = @checks ] || continue
      if ! holder_alive "$(record_field "$f" pid)" "$(record_field "$f" pid_identity)"; then
        rm -f "$f"
        continue
      fi
      st=$(record_field "$f" state)
      task=$(record_field "$f" task)
      gen=$(record_field "$f" nonce)
      if [ -z "$st" ] || ! id_ok "$task" || ! gen_ok "$gen"; then
        unavailable "the unpooled seat request is malformed"
      fi
      HOLDER_STATE=$st TASK=$task GEN=$gen PREV_GEN=$(record_field "$f" previous) KIND=$(record_field "$f" kind)
      MODEL=$(record_field "$f" model) HOLDER=$(record_field "$f" pid) DIGEST=$DIGEST_ARG
      [ -n "$PREV_GEN" ] || PREV_GEN=-
      case "$KIND" in ship|scout|secondmate) ;; *) KIND=ship ;; esac
      holder_load "$st" "$task" || unavailable "the seat holder record for $task is malformed"
      if ! ( reserve_apply ) > "$TMPD/grant.out" 2>&1; then
        { printf 'nonce=%s\nreason=%s\n' "$gen" "$(tail -1 "$TMPD/grant.out")" > "${f%.req}.rejected.tmp.$$" \
          && mv -f "${f%.req}.rejected.tmp.$$" "${f%.req}.rejected"; } \
          || unavailable "cannot reject an unpooled seat request"
      fi
      rm -f "$f"
    done
    # The certificate: every reserved or confirmed generation this home holds,
    # plus its unmanaged pooled records.
    ledger_scan || unavailable "${LEDGER_ERROR:-the seat ledger cannot be read}"
    jq -r '[.pools[].models[]] | .[]' "$DELIVERED" > "$TMPD/all-models"
    registry_homes || unavailable "${REGISTRY_ERROR:-the secondmate registry cannot be read}"
    : > "$TMPD/unmanaged"
    while IFS= read -r home_state; do
      pooled_records "$home_state" "$TMPD/all-models" >> "$TMPD/unmanaged" || unavailable "${CONFLICT:-the task records of this home cannot be read}"
    done < "$TMPD/local-homes"
    {
      awk -F '\t' '$4 == "reserved" || $4 == "confirmed" { print $1 "\t" $2 "\t" $3 "\t" $5 "\t" $4 }' "$TMPD/ledger"
      cat "$TMPD/adopted-hosts"
      while IFS=$'\t' read -r st task; do
        m=$(record_field "$st/$task.meta" model)
        case "$m" in ''|default|-) m=- ;; esac
        g=$(meta_generation "$st/$task.meta")
        gen_ok "$g" || g=unmanaged
        printf '%s\t%s\t%s\t%s\tconfirmed\n' "$st" "$task" "$g" "$m"
      done < "$TMPD/unmanaged"
    } > "$TMPD/rows"
    response=$(jq -cRn --arg d "$DIGEST_ARG" --arg e "$EPOCH_ARG" --arg schema "$SERVE_SCHEMA" '
      {schema: $schema, policy_digest: $d, epoch: $e, complete: true,
       holders: [inputs | split("\t") | {state_dir: .[0], task: .[1], generation: .[2],
         model: (if .[3] == "-" then null else .[3] end), lifecycle: .[4]}]}' < "$TMPD/rows") \
      || unavailable "cannot build the serve certificate"
    { jq -cn --arg i "$ISSUER" --argjson s "$SEQ" --arg d "$DIGEST_ARG" --argjson r "$response" --argjson a "$SERVE_ALLOWANCES" \
      '{issuer: $i, seq: $s, digest: $d, allowances: $a, response: $r}' > "$SERVED.tmp.$$" \
      && mv -f "$SERVED.tmp.$$" "$SERVED"; } || unavailable "cannot record serve epoch $EPOCH_ARG"
    printf '%s\n' "$response"
    exit 0
  fi

  # reserve in a remote home
  RESERVE_POLICY=$TMPD/reserve-policy
  snapshot_policy "$POLICY" "$RESERVE_POLICY" || unavailable "$POLICY is malformed or unreadable"
  require_explicit_model "$RESERVE_POLICY"
  if [ "$POLICY" != "$DELIVERED" ]; then
    [ -n "$(pool_for_model "$RESERVE_POLICY" "$MODEL")" ] || exit 0
    unavailable "the fleet root has not delivered a seat policy to this home"
  fi
  DIGEST=$(policy_digest "$RESERVE_POLICY")
  POOL_LINE=$(pool_for_model "$RESERVE_POLICY" "$MODEL")
  fm_pid_alive "$HOLDER" || unavailable "holder pid $HOLDER is not a running process"
  if [ -n "$POOL_LINE" ]; then
    POOL=${POOL_LINE%%$'\t'*}
  else
    POOL=@checks
  fi
  [ "$KIND" != secondmate ] || lifecycle_join "$HOLDER_STATE" "$TASK"
  mkdir -p "$REQDIR" || unavailable "cannot create $REQDIR"
  NAME=$(seat_name "$HOLDER_STATE" "$TASK")
  REQ=$REQDIR/$NAME.req
  DENIED=$REQDIR/$NAME.denied
  REJECTED=$REQDIR/$NAME.rejected

  granted() {
    holder_load "$HOLDER_STATE" "$TASK" || return 1
    inc_exists "$GEN" && [ "$(inc_get "$GEN" .lifecycle)" = reserved ] \
      && [ "$(inc_get "$GEN" '.model // ""')" = "$(normalize_model "$MODEL")" ]
  }

  print_grant() {
    if [ "$POOL" = @checks ]; then
      echo "fleet-seats: recorded id=$TASK generation=$GEN (model $MODEL is in no pool)"
    else
      echo "fleet-seats: reserved pool=$POOL id=$TASK generation=$GEN ($1 by the fleet root)"
    fi
  }

  lock_or_refuse "$LOCK"
  load_or_refuse
  if granted; then
    print_grant 'already granted'
    exit 0
  fi
  if inc_exists "$GEN"; then
    refuse "generation $GEN of $TASK already exists with another model or state"
  fi
  if [ -n "$HOLDER_JSON" ]; then
    others=$(printf '%s\n' "$HOLDER_JSON" | jq -r --arg p "$PREV_GEN" \
      '.incarnations[] | select((.lifecycle == "reserved" or .lifecycle == "confirmed") and .generation != $p) | .generation' | head -1)
    [ -z "$others" ] \
      || refuse "an earlier launch of $TASK (generation $others) is still unresolved; reconcile or reclaim it before starting another"
  fi
  rm -f "$DENIED" "$REJECTED"
  {
    echo "state=$HOLDER_STATE"
    echo "task=$TASK"
    echo "model=$MODEL"
    echo "pool=$POOL"
    echo "kind=$KIND"
    echo "pid=$HOLDER"
    printf 'pid_identity=%s\n' "$(fm_pid_identity "$HOLDER" 2>/dev/null || true)"
    echo "nonce=$GEN"
    echo "previous=$PREV_GEN"
    echo "policy=$DIGEST"
    echo "at=$(date +%s)"
  } > "$REQ.tmp.$$" || unavailable "cannot write $REQ"
  unlock
  mv -f "$REQ.tmp.$$" "$REQ" || unavailable "cannot write $REQ"

  deadline=$((SECONDS + REMOTE_WAIT))
  while :; do
    if granted; then
      print_grant granted
      exit 0
    fi
    if [ -f "$REJECTED" ] && [ "$(record_field "$REJECTED" nonce)" = "$GEN" ]; then
      reason=$(record_field "$REJECTED" reason)
      rm -f "$REJECTED"
      unavailable "${reason:-the fleet seat policy changed before the request for $TASK was confirmed}"
    fi
    if [ -f "$DENIED" ] && [ "$(record_field "$DENIED" nonce)" = "$GEN" ]; then
      print_full "$POOL" "$(record_field "$DENIED" used)" "$(record_field "$DENIED" capacity)" -
      rm -f "$DENIED"
      exit "$EXIT_FULL"
    fi
    [ "$SECONDS" -lt "$deadline" ] || break
    sleep 1
  done
  lock_or_refuse "$LOCK"
  if granted; then
    print_grant granted
    exit 0
  fi
  rm -f "$REQ"
  unavailable "the fleet root on another host did not answer the seat request for $TASK within ${REMOTE_WAIT}s"
fi

# --- root and local homes ------------------------------------------------------

[ "$CMD" != serve ] || unavailable "serve runs only in a home whose fleet root is on another host"
POOLS=$POLICY

if [ "$CMD" = serve-remotes ]; then
  registry_homes || unavailable "${REGISTRY_ERROR:-the secondmate registry cannot be read}"
  [ -s "$TMPD/remote-ids" ] || exit 0
  mkdir -p "$LEDGER" || unavailable "cannot create $LEDGER"
  cp "$TMPD/remote-ids" "$TMPD/serve-ids"
  while IFS= read -r id; do
    failed=$ROOT_STATE/.fleet-seats-serve-failed-$id
    if [ -e "$failed" ] && [ "$(fm_path_age "$failed")" -lt "$SERVE_BACKOFF" ]; then
      echo "unreachable $id (backing off)"
      continue
    fi
    lock_or_refuse "$LOCK"
    if [ -e "$ROOT_CONFIG/fleet-seats" ] || [ -L "$ROOT_CONFIG/fleet-seats" ]; then
      snapshot_policy "$ROOT_CONFIG/fleet-seats" "$TMPD/policy" || unavailable "$ROOT_CONFIG/fleet-seats is malformed or unreadable"
    else
      printf '{"pools":[]}\n' > "$TMPD/policy"
    fi
    POOLS=$TMPD/policy
    DIGEST=$(policy_digest "$POOLS")
    # The serve epoch: a stable issuer plus a per-remote sequence, persisted
    # before dispatch and reconciled with every surviving certificate.
    ISSUER_FILE=$LEDGER/issuer
    if [ ! -e "$ISSUER_FILE" ]; then
      if ls "$LEDGER"/remote-*.cert "$LEDGER"/remote-*.pending >/dev/null 2>&1; then
        unavailable "the serve issuer record is missing while certificates exist; repair $LEDGER before serving"
      fi
      { printf 'r%s%s%s\n' "$(date +%s)" "$$" "$RANDOM" > "$ISSUER_FILE.tmp.$$" \
        && mv -f "$ISSUER_FILE.tmp.$$" "$ISSUER_FILE"; } || unavailable "cannot record the serve issuer"
    fi
    ISSUER=$(cat "$ISSUER_FILE" 2>/dev/null) || ISSUER=
    case "$ISSUER" in ''|*[!A-Za-z0-9]*) unavailable "the serve issuer record $ISSUER_FILE is malformed" ;; esac
    seq=$(cat "$LEDGER/remote-$id.seq" 2>/dev/null || echo 0)
    is_count "$seq" || unavailable "the serve sequence for $id is malformed"
    for f in "$LEDGER/remote-$id.cert" "$LEDGER/remote-$id.pending"; do
      [ -f "$f" ] || continue
      e=$(jq -r '.epoch // empty' "$f" 2>/dev/null || cat "$f")
      [ -n "$e" ] || e=$(cat "$f")
      [ "${e%.*}" = "$ISSUER" ] || unavailable "a serve record for $id comes from another issuer than $ISSUER"
      s=${e##*.}
      is_count "$s" || unavailable "a serve record for $id has a malformed epoch"
      [ "$s" -le "$seq" ] || seq=$s
    done
    seq=$((seq + 1))
    EPOCH="$ISSUER.$seq"
    { printf '%s\n' "$seq" > "$LEDGER/remote-$id.seq.tmp.$$" && mv -f "$LEDGER/remote-$id.seq.tmp.$$" "$LEDGER/remote-$id.seq"; } \
      || unavailable "cannot persist the serve sequence for $id"
    jq -r '.pools[] | "\(.name)\t\(.capacity)"' "$POOLS" > "$TMPD/pools"
    set --
    while IFS=$'\t' read -r name cap; do
      pool_models "$POOLS" "$name" > "$TMPD/models"
      if root_holders "$TMPD/models" "$id" > "$TMPD/holders"; then
        others=$(wc -l < "$TMPD/holders" | tr -d ' ')
        allowance=$((cap - others))
        [ "$allowance" -ge 0 ] || allowance=0
      else
        rc=$?
        [ "$rc" -eq 3 ] || unavailable "${CONFLICT:-${REGISTRY_ERROR:-${LEDGER_ERROR:-a fleet task record cannot be read}}}"
        allowance=0
      fi
      set -- "$@" --allowance "$name=$allowance"
    done < "$TMPD/pools"
    # Invalidate before dispatch: a lost or late response can never certify.
    { printf '%s\n' "$EPOCH" > "$LEDGER/remote-$id.pending.tmp.$$" \
      && mv -f "$LEDGER/remote-$id.pending.tmp.$$" "$LEDGER/remote-$id.pending"; } \
      || unavailable "cannot invalidate the certificate for $id"
    unlock
    served=0
    rpc_rc=0
    remote_owner "$id" || unavailable "the registry owner of $id cannot be resolved"
    FM_HOME="$REMOTE_OWNER" FM_DATA_OVERRIDE="$REMOTE_OWNER_DATA" \
      fm_run_timed "$REMOTE_CALL_TIMEOUT" env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE "$SCRIPT_DIR/fm-on.sh" --stdin "$id" fm-fleet-seats.sh serve \
        --digest "$DIGEST" --epoch "$EPOCH" "$@" < "$POOLS" > "$TMPD/served" 2>"$TMPD/served.err" || rpc_rc=$?
    lock_or_refuse "$LOCK"
    if [ "$rpc_rc" -eq 0 ]; then
      grep '^{' "$TMPD/served" | tail -1 > "$TMPD/cert"
      if jq -e --arg d "$DIGEST" --arg e "$EPOCH" --arg schema "$SERVE_SCHEMA" '
          .schema == $schema and .policy_digest == $d and .epoch == $e and .complete == true
          and (.holders | type == "array")
          and all(.holders[];
            (.state_dir | type == "string" and startswith("/"))
            and (.task | type == "string" and test("^[A-Za-z0-9_-][A-Za-z0-9._-]*$"))
            and (.generation | type == "string" and test("^[A-Za-z0-9._-]+$"))
            and (.model == null or (.model | type == "string" and length > 0))
            and (.lifecycle | IN("reserved", "confirmed")))
          and ([.holders[] | [.state_dir, .task, .generation]] | length == (unique | length))
        ' "$TMPD/cert" >/dev/null 2>&1; then
        served=1
      fi
    fi
    if [ "$(cat "$LEDGER/remote-$id.pending" 2>/dev/null)" != "$EPOCH" ]; then
      echo "unreachable $id (serve epoch superseded)"
      unlock
      continue
    fi
    if [ -e "$ROOT_CONFIG/fleet-seats" ] || [ -L "$ROOT_CONFIG/fleet-seats" ]; then
      validate_pools "$ROOT_CONFIG/fleet-seats" && [ "$(policy_digest "$ROOT_CONFIG/fleet-seats")" = "$DIGEST" ] || served=0
    else
      [ "$(policy_digest <(printf '{"pools":[]}\n'))" = "$DIGEST" ] || served=0
    fi
    if [ "$served" -eq 1 ]; then
      { cp "$TMPD/cert" "$LEDGER/remote-$id.cert.tmp.$$" && mv -f "$LEDGER/remote-$id.cert.tmp.$$" "$LEDGER/remote-$id.cert"; } \
        || unavailable "cannot record the certificate for $id"
      [ "$(cat "$LEDGER/remote-$id.pending" 2>/dev/null)" != "$EPOCH" ] || rm -f "$LEDGER/remote-$id.pending"
      rm -f "$failed"
      echo "served $id policy=$DIGEST epoch=$EPOCH holders=$(jq '.holders | length' "$LEDGER/remote-$id.cert")"
    else
      : > "$failed"
      echo "unreachable $id"
    fi
    unlock
  done < "$TMPD/serve-ids"
  exit 0
fi

# reserve at the root or a local home
DECLARATION=$POOLS
POOLS=$TMPD/reserve-policy
snapshot_policy "$DECLARATION" "$POOLS" || unavailable "$DECLARATION is malformed or unreadable (see docs/configuration.md \"Fleet seat pools\")"
require_explicit_model "$POOLS"
POOL_LINE=$(pool_for_model "$POOLS" "$MODEL")
DIGEST=$(policy_digest "$POOLS")
fm_pid_alive "$HOLDER" || unavailable "holder pid $HOLDER is not a running process"
[ -d "$ROOT_STATE" ] || unavailable "the fleet root state directory $ROOT_STATE is missing"
[ "$KIND" != secondmate ] || lifecycle_join "$HOLDER_STATE" "$TASK"
mkdir -p "$LEDGER/holders" 2>/dev/null || unavailable "cannot create $LEDGER/holders"
lock_or_refuse "$LOCK"
[ -e "$DECLARATION" ] && validate_pools "$DECLARATION" && [ "$(policy_digest "$DECLARATION")" = "$DIGEST" ] \
  || unavailable "the fleet seat policy changed before the reservation was decided"
load_or_refuse

if [ -z "$POOL_LINE" ]; then
  reserve_apply
  echo "fleet-seats: recorded id=$TASK generation=$GEN (model $MODEL is in no pool)"
  exit 0
fi
POOL=${POOL_LINE%%$'\t'*}
CAP=${POOL_LINE#*$'\t'}
pool_models "$POOLS" "$POOL" > "$TMPD/models"
if root_holders "$TMPD/models" > "$TMPD/holders"; then
  :
else
  rc=$?
  case "$rc" in
    3) unavailable "remote secondmate(s)$UNCONFIRMED have not confirmed the current seat policy, so their agents cannot be counted yet" ;;
    4) unavailable "$CONFLICT" ;;
    *) unavailable "${REGISTRY_ERROR:-${LEDGER_ERROR:-a fleet task record cannot be read}}" ;;
  esac
fi
load_or_refuse
USED=$(wc -l < "$TMPD/holders" | tr -d ' ')
KEY=$(printf '%s\t%s' "$HOLDER_STATE" "$TASK")
if ! inc_exists "$GEN" && ! grep -Fxq -- "$KEY" "$TMPD/holders" && [ "$USED" -ge "$CAP" ]; then
  print_full "$POOL" "$USED" "$CAP" "$TMPD/holders"
  exit "$EXIT_FULL"
fi
reserve_apply
if [ "$RESERVE_EXISTING" -eq 1 ]; then
  echo "fleet-seats: reserved pool=$POOL id=$TASK generation=$GEN (already reserved) used=$USED capacity=$CAP"
elif grep -Fxq -- "$KEY" "$TMPD/holders"; then
  echo "fleet-seats: reserved pool=$POOL id=$TASK generation=$GEN (already held) used=$USED capacity=$CAP"
else
  echo "fleet-seats: reserved pool=$POOL id=$TASK generation=$GEN used=$((USED + 1)) capacity=$CAP"
fi
