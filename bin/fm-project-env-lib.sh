#!/usr/bin/env bash
# Per-project forge environment: the login and git identity Firstmate applies to
# a registered project's workers and to every forge operation it performs for
# that project, declared once per project in the home's private configuration.
#
# Declaration: config/project-env/<project>, where <project> is the registered
# project name (the clone directory's basename, as bin/fm-project-mode.sh reads
# data/projects.md). An absent file means no declaration and leaves every
# operation on the ambient environment exactly as before. A present path must
# be a readable regular file; anything else (a directory, a symlink, an
# unreadable file) refuses instead of silently falling back to the default
# account. docs/configuration.md "Project environment" owns the operator
# contract; this header owns the grammar and resolution mechanics.
#
# Grammar, one entry per line; blank lines and lines whose first non-blank
# character is # are ignored:
#   NAME=VALUE                          literal value, the rest of the line verbatim:
#                                       no quoting, expansion, or trailing-space trim
#   NAME from gh-account <host> <login> `gh auth token --hostname <host> --user <login>`
#                                       at use time, with any ambient GH_TOKEN,
#                                       GITHUB_TOKEN, GH_ENTERPRISE_TOKEN, and
#                                       GITHUB_ENTERPRISE_TOKEN removed so the stored
#                                       login answers, never another token
#   NAME from direnv                    NAME as the project's own .envrc exports it:
#                                       `direnv exec <project-dir> printenv NAME`, with
#                                       any ambient NAME cleared first
#   NAME from dotenv                    NAME's last plain assignment in the project's
#                                       own .env; `export ` and one pair of matching
#                                       outer quotes are stripped, nothing is
#                                       expanded or executed
# <project-dir> is the project's registered clone (state/<id>.meta project=),
# never a worker copy, because a worker copy carries none of the project's
# untracked .envrc or .env. Entries resolve in file order, and each resolver
# runs with the entries above it already exported, so a literal GH_CONFIG_DIR
# line selects the gh store a later gh-account line reads. External resolvers
# (gh, direnv) run with stdin from /dev/null, so nothing they or the project's
# .envrc start can consume the rest of the declaration.
# NAME must be a POSIX environment name, appear once, and not be one Firstmate
# or the shell depends on (PATH, HOME, SHELL, USER, LOGNAME, IFS, ENV, BASH_ENV,
# CDPATH, PS1, PS2, PS4, TERM, TMPDIR, GOTMPDIR, COMPACT_ADVISER_DISABLE,
# TRACEPARENT, GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE, GIT_OBJECT_DIRECTORY,
# GIT_COMMON_DIR, or any FM_*, TMUX*, HERDR_*, LD_*, DYLD_*, BASH_FUNC_*, or
# GIT_CONFIG* name).
# Every resolved value must be nonempty: a declared name that resolves empty
# refuses rather than reaching a tool that would then use the default account.
#
# Secrecy: values live only in the FM_PROJECT_ENV shell array of the process
# that loaded them and in the environments of the processes it starts. They are
# never written to a file, never placed on a command line (fm_project_env_export
# uses the export builtin), and never printed in a diagnostic: every refusal
# names the file, line, variable, and source, never a value.
#
# API (callers pass the config directory explicitly; nothing is guessed):
#   fm_project_env_name_valid <project>         registry name usable as one file name
#   fm_project_env_path <config> <project>      prints the declaration path
#   fm_project_env_declared <config> <project>  0 declared, 1 none (including a name
#                                               that cannot key a file), 2 unusable path
#   fm_project_env_check <config> <project>     validate the grammar without resolving;
#                                               prints "<NAME> <source>" per entry
#   fm_project_env_load <config> <project> <project-dir>
#                                               resolve into FM_PROJECT_ENV (empty when
#                                               undeclared); 1 with a diagnostic on failure
#   fm_project_env_export                       export every loaded entry here and
#                                               unset fm_project_env_cleared_names
#   fm_project_env_cleared_names                print the GitHub token names a loaded
#                                               declaration clears (see below)
#   fm_project_env_task_project <state> <task-id>
#                                               print the project path recorded in
#                                               state/<task-id>.meta; nothing for a task
#                                               with no readable meta or project=, or a
#                                               secondmate
#   fm_project_env_load_task <config> <state> <task-id>
#                                               load the declaration of the project
#                                               recorded in state/<task-id>.meta; a task
#                                               with no readable meta or project=, or a
#                                               secondmate, loads nothing
#   fm_project_env_apply_task <config> <state> <task-id>    load_task, then export
# bin/fm-project-env.sh is the command-line surface over this library.

FM_PROJECT_ENV=()

fm_project_env_name_valid() {  # <project>
  local name=${1-}
  case "$name" in
    '' | . | .. | */* | *[[:cntrl:]]*) return 1 ;;
  esac
  return 0
}

fm_project_env_path() {  # <config> <project>
  printf '%s/project-env/%s\n' "$1" "$2"
}

fm_project_env_declared() {  # <config> <project>
  local file
  fm_project_env_name_valid "${2-}" || return 1
  file=$(fm_project_env_path "$1" "$2")
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    return 1
  fi
  if [ -L "$file" ] || [ ! -f "$file" ] || [ ! -r "$file" ]; then
    printf 'error: project environment declaration %s must be a readable regular file, not a symlink; fix or remove it\n' "$file" >&2
    return 2
  fi
  return 0
}

_fm_project_env_var_allowed() {  # <NAME>
  local name=$1
  case "$name" in
    '' | [0-9]* | *[!A-Za-z0-9_]*) return 1 ;;
    PATH | HOME | SHELL | USER | LOGNAME | IFS | ENV | BASH_ENV | CDPATH | PS1 | PS2 | PS4 | TERM | \
      TMPDIR | GOTMPDIR | COMPACT_ADVISER_DISABLE | TRACEPARENT | GIT_DIR | GIT_WORK_TREE | \
      GIT_INDEX_FILE | GIT_OBJECT_DIRECTORY | GIT_COMMON_DIR) return 1 ;;
    FM_* | TMUX* | HERDR_* | LD_* | DYLD_* | BASH_FUNC_* | GIT_CONFIG*) return 1 ;;
  esac
  return 0
}

_fm_project_env_host_valid() {  # <host>
  case "${1-}" in
    '' | .* | *..* | *[!A-Za-z0-9.:-]*) return 1 ;;
  esac
  return 0
}

_fm_project_env_login_valid() {  # <login>
  case "${1-}" in
    '' | -* | *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

# Parse one non-comment line into _FM_PE_NAME, _FM_PE_KIND (literal|gh-account|
# direnv|dotenv), and _FM_PE_ARGS (literal value or source operands). Prints a
# diagnostic naming <file>:<line> and returns 1 on a malformed entry.
_fm_project_env_parse_line() {  # <file> <lineno> <line>
  local file=$1 n=$2 line=$3
  local -a words
  _FM_PE_NAME=
  _FM_PE_KIND=
  _FM_PE_ARGS=()
  case "$line" in
    *$'\r'*)
      printf 'error: %s:%s contains a carriage return; save the declaration with plain newlines\n' "$file" "$n" >&2
      return 1
      ;;
  esac
  if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
    _FM_PE_NAME=${BASH_REMATCH[1]}
    _FM_PE_KIND=literal
    _FM_PE_ARGS=("${BASH_REMATCH[2]}")
    if [ -z "${BASH_REMATCH[2]}" ]; then
      printf 'error: %s:%s declares %s with an empty value; an empty value would fall back to the default account\n' "$file" "$n" "$_FM_PE_NAME" >&2
      return 1
    fi
  else
    read -r -a words <<<"$line"
    if [ "${#words[@]}" -lt 3 ] || [ "${words[1]}" != from ]; then
      printf 'error: %s:%s is not NAME=VALUE or NAME from <gh-account|direnv|dotenv> ...\n' "$file" "$n" >&2
      return 1
    fi
    _FM_PE_NAME=${words[0]}
    _FM_PE_KIND=${words[2]}
    _FM_PE_ARGS=("${words[@]:3}")
    case "$_FM_PE_KIND" in
      gh-account)
        if [ "${#_FM_PE_ARGS[@]}" -ne 2 ] || ! _fm_project_env_host_valid "${_FM_PE_ARGS[0]}" ||
          ! _fm_project_env_login_valid "${_FM_PE_ARGS[1]}"; then
          printf 'error: %s:%s must read "%s from gh-account <host> <login>" with a plain hostname and account login\n' "$file" "$n" "$_FM_PE_NAME" >&2
          return 1
        fi
        ;;
      direnv | dotenv)
        if [ "${#_FM_PE_ARGS[@]}" -ne 0 ]; then
          printf 'error: %s:%s must read "%s from %s" with nothing after it\n' "$file" "$n" "$_FM_PE_NAME" "$_FM_PE_KIND" >&2
          return 1
        fi
        ;;
      *)
        printf 'error: %s:%s names unknown source %s; use gh-account, direnv, or dotenv\n' "$file" "$n" "$_FM_PE_KIND" >&2
        return 1
        ;;
    esac
  fi
  if ! _fm_project_env_var_allowed "$_FM_PE_NAME"; then
    printf 'error: %s:%s declares %s, which a project environment may not set\n' "$file" "$n" "$_FM_PE_NAME" >&2
    return 1
  fi
  return 0
}

# Walk the declaration, calling <callback> <lineno> after each parsed entry.
_fm_project_env_walk() {  # <file> <callback>
  local file=$1 callback=$2 line n=0 seen=$'\n' trimmed
  # shellcheck disable=SC2094  # diagnostics only name the file; nothing writes it
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    trimmed=${line#"${line%%[![:space:]]*}"}
    case "$trimmed" in '' | '#'*) continue ;; esac
    _fm_project_env_parse_line "$file" "$n" "$trimmed" || return 1
    case "$seen" in
      *$'\n'"$_FM_PE_NAME"$'\n'*)
        printf 'error: %s:%s declares %s a second time\n' "$file" "$n" "$_FM_PE_NAME" >&2
        return 1
        ;;
    esac
    seen+="$_FM_PE_NAME"$'\n'
    "$callback" "$n" || return 1
  done <"$file"
}

_fm_project_env_check_entry() {
  printf '%s %s\n' "$_FM_PE_NAME" "$_FM_PE_KIND"
}

fm_project_env_check() {  # <config> <project>
  local status=0 file
  fm_project_env_declared "$1" "$2" || status=$?
  [ "$status" -ne 1 ] || return 0
  [ "$status" -eq 0 ] || return 1
  file=$(fm_project_env_path "$1" "$2")
  _fm_project_env_walk "$file" _fm_project_env_check_entry
}

_fm_project_env_dotenv_value() {  # <file> <NAME>: prints the last plain assignment
  local file=$1 name=$2 line value found=1 trimmed
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    trimmed=${line#"${line%%[![:space:]]*}"}
    trimmed=${trimmed#export }
    trimmed=${trimmed#"${trimmed%%[![:space:]]*}"}
    case "$trimmed" in
      "$name="*)
        value=${trimmed#"$name="}
        case "$value" in
          \"*\") value=${value#\"}; value=${value%\"} ;;
          \'*\') value=${value#\'}; value=${value%\'} ;;
        esac
        found=0
        ;;
    esac
  done <"$file"
  [ "$found" -eq 0 ] || return 1
  printf '%s' "$value"
}

# Resolve the current parsed entry with the entries above it exported, then
# append NAME=VALUE to FM_PROJECT_ENV.
_fm_project_env_resolve_entry() {  # <lineno>
  local value='' status=0 where="$_FM_PE_FILE:$1" target
  case "$_FM_PE_KIND" in
    literal) value=${_FM_PE_ARGS[0]} ;;
    gh-account)
      if ! command -v gh >/dev/null 2>&1; then
        printf 'error: %s resolves %s from a gh account but gh is not on PATH\n' "$where" "$_FM_PE_NAME" >&2
        return 1
      fi
      value=$(
        fm_project_env_export
        unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
        GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1 \
          gh auth token --hostname "${_FM_PE_ARGS[0]}" --user "${_FM_PE_ARGS[1]}" </dev/null 2>/dev/null
      ) || status=$?
      if [ "$status" -ne 0 ] || [ -z "$value" ]; then
        printf 'error: %s resolves %s from gh account %s on %s, but gh has no stored login for it; run gh auth login --hostname %s for that account\n' \
          "$where" "$_FM_PE_NAME" "${_FM_PE_ARGS[1]}" "${_FM_PE_ARGS[0]}" "${_FM_PE_ARGS[0]}" >&2
        return 1
      fi
      ;;
    direnv)
      if [ -z "$_FM_PE_DIR" ] || [ ! -d "$_FM_PE_DIR" ]; then
        printf 'error: %s resolves %s from direnv, but the project directory %s does not exist\n' "$where" "$_FM_PE_NAME" "${_FM_PE_DIR:-(unknown)}" >&2
        return 1
      fi
      if ! command -v direnv >/dev/null 2>&1; then
        printf 'error: %s resolves %s from direnv but direnv is not on PATH\n' "$where" "$_FM_PE_NAME" >&2
        return 1
      fi
      # The name is cleared first, so only the .envrc can supply it: direnv
      # passes the caller's environment through, and an ambient value must not
      # pass for the project's own.
      value=$(
        fm_project_env_export
        unset "$_FM_PE_NAME"
        direnv exec "$_FM_PE_DIR" printenv "$_FM_PE_NAME" </dev/null 2>/dev/null
      ) || status=$?
      if [ "$status" -ne 0 ] || [ -z "$value" ]; then
        printf 'error: %s resolves %s from direnv, but %s/.envrc did not export it; check that the .envrc sets it and is allowed (direnv allow)\n' \
          "$where" "$_FM_PE_NAME" "$_FM_PE_DIR" >&2
        return 1
      fi
      ;;
    dotenv)
      target="$_FM_PE_DIR/.env"
      if [ -z "$_FM_PE_DIR" ] || [ -L "$target" ] || [ ! -f "$target" ] || [ ! -r "$target" ]; then
        printf 'error: %s resolves %s from %s, which is not a readable regular file in the project directory\n' "$where" "$_FM_PE_NAME" "$target" >&2
        return 1
      fi
      value=$(_fm_project_env_dotenv_value "$target" "$_FM_PE_NAME") || status=$?
      if [ "$status" -ne 0 ] || [ -z "$value" ]; then
        printf 'error: %s resolves %s from %s, which does not assign it a nonempty value\n' "$where" "$_FM_PE_NAME" "$target" >&2
        return 1
      fi
      ;;
  esac
  FM_PROJECT_ENV+=("$_FM_PE_NAME=$value")
}

fm_project_env_load() {  # <config> <project> <project-dir>
  local status=0
  FM_PROJECT_ENV=()
  fm_project_env_declared "$1" "$2" || status=$?
  [ "$status" -ne 1 ] || return 0
  [ "$status" -eq 0 ] || return 1
  _FM_PE_FILE=$(fm_project_env_path "$1" "$2")
  _FM_PE_DIR=${3-}
  if ! _fm_project_env_walk "$_FM_PE_FILE" _fm_project_env_resolve_entry; then
    FM_PROJECT_ENV=()
    printf 'error: project %s declares a forge environment that could not be resolved; refusing to continue on the default account\n' "$2" >&2
    return 1
  fi
}

# gh reads its account from GH_TOKEN before GITHUB_TOKEN (GH_ENTERPRISE_TOKEN
# before GITHUB_ENTERPRISE_TOKEN on an enterprise host), so a declaration that
# sets any of these names owns them all: wherever it is applied, the token names
# it does not set are cleared, or an ambient one would still select the
# machine's default account. Prints those names, nothing when the loaded
# entries set none.
fm_project_env_cleared_names() {
  local kv name declared=0 cleared=()
  for name in GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN; do
    for kv in ${FM_PROJECT_ENV[@]+"${FM_PROJECT_ENV[@]}"}; do
      if [ "${kv%%=*}" = "$name" ]; then
        declared=1
        continue 2
      fi
    done
    cleared+=("$name")
  done
  [ "$declared" -eq 1 ] || return 0
  printf '%s\n' "${cleared[@]}"
}

fm_project_env_export() {
  local kv name
  for kv in ${FM_PROJECT_ENV[@]+"${FM_PROJECT_ENV[@]}"}; do
    export "${kv?}"
  done
  for name in $(fm_project_env_cleared_names); do
    unset "$name"
  done
}

fm_project_env_task_project() {  # <state> <task-id>
  local meta="$1/$2.meta"
  [ -f "$meta" ] && [ ! -L "$meta" ] && [ -r "$meta" ] || return 0
  [ "$(sed -n 's/^kind=//p' "$meta" | tail -n 1)" != secondmate ] || return 0
  sed -n 's/^project=//p' "$meta" | tail -n 1
}

fm_project_env_load_task() {  # <config> <state> <task-id>
  local project
  FM_PROJECT_ENV=()
  project=$(fm_project_env_task_project "$2" "$3")
  [ -n "$project" ] || return 0
  fm_project_env_load "$1" "$(basename "$project")" "$project"
}

fm_project_env_apply_task() {  # <config> <state> <task-id>
  fm_project_env_load_task "$@" || return 1
  fm_project_env_export
}
