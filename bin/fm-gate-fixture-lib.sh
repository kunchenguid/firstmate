#!/usr/bin/env bash
# fm-gate-fixture-lib.sh - the fixture lifecycle a gate shard runner sources so
# each shard starts only with memory to spare and leaves no container behind.
#
# Usage, from a runner script:
#   . <firstmate>/bin/fm-gate-fixture-lib.sh
#   fm_gate_fixture_begin "$label" || exit $?
#   pg_id=$(fm_gate_fixture_run "$label" --name "$label-pg" ... pgvector/pgvector:pg16)
#
# fm_gate_fixture_begin <label>
#   Runs bin/fm-memory-gate.sh with its defaults and returns its status (75)
#   without arming anything when it defers, so a shard never starts on a host
#   short of memory; this is the memory term beside the runner's own load and
#   disk checks. When it admits, it gives this invocation its own docker label,
#   <label>-<pid>-<random> (FM_GATE_FIXTURE_LABEL), and a private file that
#   records the id of every fixture it starts, sets the shell's EXIT trap to
#   fm_gate_fixture_cleanup <label> and makes INT, TERM and HUP exit (130,
#   143, 129) so that trap runs. It replaces any EXIT trap the runner set; a
#   runner with its own exit work calls fm_gate_fixture_cleanup from it.
# fm_gate_fixture_run <label> <docker run arguments...>
#   docker run -d --rm --label firstmate-task=<invocation label> <arguments...>,
#   printing the container id and recording it. <label> must be the one given
#   to fm_gate_fixture_begin. --rm removes a fixture as soon as it stops for
#   any reason, including an engine restart or an out-of-memory kill.
# fm_gate_fixture_cleanup <label>
#   Removes (docker rm -f) only the containers this invocation started: the
#   recorded ids plus any container carrying this invocation's own label, each
#   kept only if docker still reports that exact label on it. Another run that
#   used the same <label>, and any container with another label or none, is
#   never touched. A failure is reported on stderr and returns 1.
#
# FM_GATE_FIXTURE_DOCKER names the docker command (default docker).

FM_GATE_FIXTURE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

fm_gate_fixture_label_ok() {
  case "$1" in '' | *[!A-Za-z0-9._-]*) echo "fm-gate-fixture: label must be letters, digits, dot, dash or underscore: '$1'" >&2; return 2 ;; esac
}

fm_gate_fixture_begin() {  # <label>
  local rc=0
  fm_gate_fixture_label_ok "${1:-}" || return 2
  "$FM_GATE_FIXTURE_DIR/fm-memory-gate.sh" || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  FM_GATE_FIXTURE_BASE=$1
  FM_GATE_FIXTURE_LABEL="$1-$$-$RANDOM$RANDOM"
  FM_GATE_FIXTURE_IDS=$(mktemp "${TMPDIR:-/tmp}/fm-gate-fixture.XXXXXX") || {
    echo "fm-gate-fixture: could not create the fixture id record" >&2
    return 1
  }
  # shellcheck disable=SC2064  # the label is fixed now, on purpose
  trap "fm_gate_fixture_cleanup '$1'" EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}

fm_gate_fixture_owned() {  # <label>: this invocation began with <label>
  fm_gate_fixture_label_ok "${1:-}" || return 2
  [ -n "${FM_GATE_FIXTURE_IDS:-}" ] && [ "$1" = "${FM_GATE_FIXTURE_BASE:-}" ] || {
    echo "fm-gate-fixture: fm_gate_fixture_begin '$1' has not run in this shell" >&2
    return 2
  }
}

fm_gate_fixture_run() {  # <label> <docker run arguments...>
  local id
  fm_gate_fixture_owned "${1:-}" || return 2
  shift
  id=$("${FM_GATE_FIXTURE_DOCKER:-docker}" run -d --rm --label "firstmate-task=$FM_GATE_FIXTURE_LABEL" "$@") || return
  printf '%s\n' "$id" >> "$FM_GATE_FIXTURE_IDS"
  printf '%s\n' "$id"
}

fm_gate_fixture_cleanup() {  # <label>
  local docker=${FM_GATE_FIXTURE_DOCKER:-docker} ids id owned='' rc=0
  fm_gate_fixture_owned "${1:-}" || return 2
  ids=$("$docker" ps -aq --filter "label=firstmate-task=$FM_GATE_FIXTURE_LABEL") || {
    echo "fm-gate-fixture: could not list the containers labelled $FM_GATE_FIXTURE_LABEL; nothing was removed" >&2
    return 1
  }
  for id in $(cat "$FM_GATE_FIXTURE_IDS" 2>/dev/null) $ids; do
    case " $owned " in *" $id "*) continue ;; esac
    # A recorded fixture --rm already removed is gone, and one whose label is
    # not this invocation's is not ours to remove.
    [ "$("$docker" inspect -f '{{index .Config.Labels "firstmate-task"}}' "$id" 2>/dev/null)" = "$FM_GATE_FIXTURE_LABEL" ] || continue
    owned="$owned $id"
  done
  if [ -n "$owned" ]; then
    # shellcheck disable=SC2086  # ids are docker's own word list
    "$docker" rm -f $owned >/dev/null || {
      echo "fm-gate-fixture: could not remove every container labelled $FM_GATE_FIXTURE_LABEL" >&2
      rc=1
    }
  fi
  [ "$rc" -ne 0 ] || rm -f "$FM_GATE_FIXTURE_IDS"
  return "$rc"
}
