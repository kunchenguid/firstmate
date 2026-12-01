#!/usr/bin/env bash
# Command-line surface over bin/fm-project-env-lib.sh, the per-project forge
# environment (login and git identity) declared in config/project-env/<project>.
# The library header owns the declaration grammar and resolution rules;
# docs/configuration.md "Project environment" owns the operator contract.
#
# Usage:
#   fm-project-env.sh check <project>
#       Validate the declaration's grammar without resolving any value, and
#       print one "<NAME> <source>" line per entry. Prints nothing and exits 0
#       when the project declares nothing.
#   fm-project-env.sh resolve <project> [--project-dir <dir>]
#       Resolve every entry and print one "<NAME> <source>" line per entry,
#       never a value; exit 1 with the library's diagnostic when any entry
#       cannot be resolved. This is the dry run an operator uses after editing
#       a declaration.
#   fm-project-env.sh exports <project> [--project-dir <dir>]
#       Print one POSIX `export NAME='value'` line per resolved entry, for
#       `eval` in the shell that runs a worker. It refuses when stdout is a
#       terminal, so a value is never displayed; bin/fm-spawn.sh captures it
#       in the worker's launch command and evaluates it there.
#   fm-project-env.sh exec <project> [--project-dir <dir>] -- <command> [args...]
#       Run one command with the project's environment exported, for example
#       `fm-project-env.sh exec myapp -- gh pr create ...`.
#   fm-project-env.sh exec-task <task-id> -- <command> [args...]
#       The same, for the project recorded in state/<task-id>.meta.
# <dir> defaults to the registered clone, $FM_HOME/projects/<project>
# (FM_PROJECTS_OVERRIDE when set); it is only read by direnv and dotenv entries.
# The configuration directory is FM_CONFIG_OVERRIDE when nonempty, otherwise
# $FM_HOME/config, otherwise config/ under this checkout. A project with no
# declaration runs exec unchanged, and exports prints nothing.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"

# shellcheck source=bin/fm-project-env-lib.sh
. "$SCRIPT_DIR/fm-project-env-lib.sh"

usage() { sed -n '7,32s/^# \{0,1\}//p' "$0" >&2; exit 2; }

[ "$#" -ge 1 ] || usage
cmd=$1
shift

if [ "$cmd" = exec-task ]; then
  [ "$#" -ge 3 ] && [ "$2" = -- ] || usage
  task_id=$1
  case "$task_id" in
    '' | .* | */* | *[!A-Za-z0-9._-]*) echo "error: invalid task id: $task_id" >&2; exit 2 ;;
  esac
  shift 2
  fm_project_env_apply_task "$CONFIG" "$STATE" "$task_id" || exit 1
  exec "$@"
fi

[ "$#" -ge 1 ] || usage
project=$1
shift
fm_project_env_name_valid "$project" || { echo "error: invalid project name: $project" >&2; exit 2; }
project_dir="$PROJECTS/$project"
if [ "$#" -ge 2 ] && [ "$1" = --project-dir ]; then
  project_dir=$2
  shift 2
fi

case "$cmd" in
  check)
    [ "$#" -eq 0 ] || usage
    fm_project_env_check "$CONFIG" "$project"
    ;;
  resolve)
    [ "$#" -eq 0 ] || usage
    fm_project_env_load "$CONFIG" "$project" "$project_dir"
    fm_project_env_check "$CONFIG" "$project"
    ;;
  exports)
    [ "$#" -eq 0 ] || usage
    if [ -t 1 ]; then
      echo "error: exports prints secret values; capture it for eval instead of displaying it (use resolve to test a declaration)" >&2
      exit 2
    fi
    fm_project_env_load "$CONFIG" "$project" "$project_dir"
    for kv in ${FM_PROJECT_ENV[@]+"${FM_PROJECT_ENV[@]}"}; do
      name=${kv%%=*}
      value=${kv#*=}
      printf "export %s='%s'\n" "$name" "${value//\'/\'\\\'\'}"
    done
    ;;
  exec)
    [ "$#" -ge 2 ] && [ "$1" = -- ] || usage
    shift
    fm_project_env_apply "$CONFIG" "$project" "$project_dir"
    exec "$@"
    ;;
  *) usage ;;
esac
