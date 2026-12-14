#!/usr/bin/env bash
# Sourced by spawn, relaunch, and teardown. Treehouse records predate the
# allocator field. Only Worktrunk allocations have a separate ownership record.

# shellcheck source=bin/fm-bash-compat-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; CDPATH='' cd -- "${d:-/}" && pwd)/fm-bash-compat-lib.sh"

fm_worktree_allocator() { # <config directory>
  local allocator=${FM_WORKTREE_ALLOCATOR:-}
  if [ -z "$allocator" ] && [ -f "$1/worktree-allocator" ]; then
    IFS= read -r allocator < "$1/worktree-allocator" || [ -n "$allocator" ] || return 1
  fi
  case "${allocator:-treehouse}" in
    treehouse|worktrunk) printf '%s\n' "${allocator:-treehouse}" ;;
    *) printf 'error: unknown worktree allocator %s; choose treehouse or worktrunk\n' "$allocator" >&2; return 1 ;;
  esac
}

fm_worktrunk_binary() {
  local binary version major minor version_pattern
  binary=$(command -v wt) || {
    echo 'error: Worktrunk wt v0.83.0 or newer is required' >&2
    return 1
  }
  version=$("$binary" --version 2>/dev/null) || return 1
  version_pattern='^wt[[:space:]]v?([0-9]+)\.([0-9]+)\.[0-9]+'
  if [[ ! "$version" =~ $version_pattern ]]; then
    echo 'error: wt on PATH is not the Worktrunk CLI' >&2
    return 1
  fi
  major=${BASH_REMATCH[1]}
  minor=${BASH_REMATCH[2]}
  if [ "$major" -eq 0 ] && [ "$minor" -lt 83 ]; then
    echo 'error: Worktrunk wt v0.83.0 or newer is required' >&2
    return 1
  fi
  printf '%s\n' "$binary"
}

fm_worktrunk_common_dir() { # <worktree>
  local path
  path=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir) || return 1
  (CDPATH='' cd -- "$path" && pwd -P)
}

fm_worktrunk_managed_path() { # <recorded worktree>
  case "$1" in */.firstmate-worktrunk/*/checkout) return 0 ;; *) return 1 ;; esac
}

fm_worktrunk_dependencies() {
  if ! command -v git >/dev/null || ! command -v jq >/dev/null; then
    echo 'error: Worktrunk allocation requires git and jq' >&2
    return 1
  fi
  fm_worktrunk_binary
}

# Only a clone whose object store lives inside the owning home's projects
# can disappear when that home retires.
fm_worktrunk_project_is_owned() { # <canonical project> <common dir> <canonical home>
  case "$1" in "$3/projects/"*) ;; *) return 1 ;; esac
  [ "$2" = "$1/.git" ]
}

fm_worktrunk_enrollment_matches() { # <common dir> <home>
  local marker="$1/firstmate-worktrunk-project.json"
  [ -f "$marker" ] && [ ! -L "$marker" ] &&
    jq -e --arg common "$1" --arg home "$2" \
      '.version == 1 and .project == $common and .home == $home' "$marker" >/dev/null
}

# Callers hold the common-directory custody lock.
fm_worktrunk_enroll() { # <canonical project> <common dir> <canonical home>
  local marker="$2/firstmate-worktrunk-project.json" stage
  if ! fm_worktrunk_project_is_owned "$1" "$2" "$3"; then
    case "$2" in
      "$3/"*)
        echo 'REFUSED: Worktrunk cannot enroll this in-home object store outside a managed project clone' >&2
        return 1 ;;
      *) return 0 ;;
    esac
  fi
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    fm_worktrunk_enrollment_matches "$2" "$3"
    return
  fi
  stage=$(mktemp "$2/.firstmate-worktrunk-project.XXXXXXXX") || return 1
  if jq -n --arg project "$2" --arg home "$3" \
    '{version:1, project:$project, home:$home}' > "$stage" &&
    mv -- "$stage" "$marker"; then
    return 0
  fi
  rm -f -- "$stage"
  return 1
}

fm_worktrunk_allocate() ( # <project> <task id> <owning home> [copy ignored]
  local project id=$2 home common base binary root reservation path token branch reply gitdir
  local copy_ignored=${4:-0} source_branch lock
  case "$id" in ''|*[!a-zA-Z0-9._-]*|.|..) return 1 ;; esac
  project=$(CDPATH='' cd -- "$1" && pwd -P) || return 1
  home=$(CDPATH='' cd -- "$3" && pwd -P) || return 1
  case "$project$home" in *$'\n'*|*$'\r'*) return 1 ;; esac
  binary=$(fm_worktrunk_dependencies) || return 1
  common=$(fm_worktrunk_common_dir "$project") || return 1
  base=$(git -C "$project" rev-parse --verify 'HEAD^{commit}') || return 1

  lock="$common/firstmate-worktrunk-backup.lock"
  fm_lock_try_acquire "$lock" || return 1
  trap 'fm_lock_release "$lock"' EXIT
  if [ "$#" -ge 4 ] || fm_worktrunk_project_is_owned "$project" "$common" "$home"; then
    fm_worktrunk_enroll "$project" "$common" "$home" || return 1
  fi

  # Each allocation uses its own directory. Even if the worker or Firstmate
  # exits unexpectedly, no later task can get the same checkout.
  root="$(dirname "$project")/.firstmate-worktrunk"
  if [ "$#" -ge 4 ] && [ -f "$home/.fm-secondmate-home" ]; then
    [ ! -L "$home/projects" ] && [ -d "$home/projects" ] || return 1
    root="$home/projects/.firstmate-worktrunk"
  elif fm_worktrunk_managed_path "$project"; then
    # A secondmate can seed another home from its own linked checkout.
    # Keep both reservations independent so either can be retired cleanly.
    root=$(dirname "$(dirname "$project")")
  fi
  [ ! -L "$root" ] && (umask 077; mkdir -p -- "$root") || return 1
  reservation=$(mktemp -d "$root/$id.XXXXXXXX") || return 1
  path="$reservation/checkout"
  token=${reservation##*/}
  branch="firstmate/worktrunk/$token"
  jq -n --arg project "$common" --arg home "$home" --arg task "$id" \
    --arg checkout "$path" --arg token "$token" \
    '{version:1, project:$project, home:$home, task:$task, checkout:$checkout, token:$token, phase:"reserved"}' \
    > "$reservation/.owner.json" &&
    mv -- "$reservation/.owner.json" "$reservation/owner.json" || return 1

  if reply=$(GIT_CONFIG_PARAMETERS="${GIT_CONFIG_PARAMETERS:+$GIT_CONFIG_PARAMETERS }'core.hooksPath'='/dev/null'" \
      "$binary" -C "$project" switch --create "$branch" --base "$base" \
      --path "$path" --no-hooks --no-cd --format json) &&
    jq -e --arg branch "$branch" --arg path "$path" \
      '.action == "created" and .created_branch == true and .branch == $branch and .path == $path' \
      >/dev/null <<< "$reply" &&
    [ "$(fm_worktrunk_common_dir "$path")" = "$common" ] &&
    [ "$(git -C "$path" rev-parse HEAD)" = "$base" ] &&
    gitdir=$(git -C "$path" rev-parse --absolute-git-dir) &&
    [ "$gitdir" != "$common" ] &&
    git -C "$path" -c core.hooksPath=/dev/null switch --quiet --detach &&
    git -C "$project" -c core.hooksPath=/dev/null update-ref -d "refs/heads/$branch" "$base" &&
    printf '%s\n' "$token" > "$gitdir/firstmate-worktrunk-owner"; then
    if [ "$copy_ignored" = 1 ] && [ -f "$project/.worktreeinclude" ]; then
      source_branch=$(git -C "$project" branch --show-current) || source_branch=
      if [ -z "$source_branch" ] ||
        ! "$binary" -C "$path" step copy-ignored --from "$source_branch" --require-include >&2; then
        echo "warning: could not copy ignored files into $path; starting with the fresh checkout" >&2
      fi
    fi
    printf '%s\n' "$path"
  else
    # A failure can occur after Worktrunk created both the branch and checkout.
    # Preserve the journal and any resulting files for exact recovery.
    printf 'error: Worktrunk allocation for %s could not be verified; inspect %s\n' "$id" "$reservation" >&2
    return 1
  fi
)

fm_worktrunk_require_owner() { # <project> <worktree> <task id> <owning home>
  local path=$2 common gitdir token marker
  fm_worktrunk_managed_path "$path" || return 1
  [ ! -L "$path" ] && [ "$(CDPATH='' cd -- "$path" 2>/dev/null && pwd -P)" = "$path" ] || return 1
  [ "$(git -C "$path" rev-parse --show-toplevel)" = "$path" ] || return 1
  common=$(fm_worktrunk_common_dir "$1") || return 1
  gitdir=$(git -C "$path" rev-parse --absolute-git-dir) || return 1
  [ "$gitdir" != "$common" ] && [ "$(fm_worktrunk_common_dir "$path")" = "$common" ] || return 1
  marker="$gitdir/firstmate-worktrunk-owner"
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  IFS= read -r token < "$marker" || return 1
  [ -n "$token" ] || return 1
  fm_worktrunk_journal_matches "$common" "$path" "$3" "$4" "$token"
}

fm_worktrunk_journal_matches() { # <common dir> <checkout> <task> <home> <token>
  local owner="${2%/*}/owner.json" home
  home=$(CDPATH='' cd -- "$4" && pwd -P) || return 1
  [ -f "$owner" ] && [ ! -L "$owner" ] &&
    jq -e --arg project "$1" --arg path "$2" --arg task "$3" --arg home "$home" --arg token "$5" \
      '.version == 1 and .checkout == $path and .task == $task and
       .home == $home and .project == $project and .token == $token and
       (.phase == null or .phase == "reserved" or .phase == "releasing")' "$owner" >/dev/null
}

# Only a release recorded before native removal is replayable after the
# worktree-specific ownership marker has disappeared.
fm_worktrunk_finish_release() { # <project> <checkout> <task> <home>
  local common reservation=${2%/*}
  common=$(fm_worktrunk_common_dir "$1") || return 1
  fm_worktrunk_checkout_absent "$1" "$2" || return 1
  if [ ! -e "$reservation" ] && [ ! -L "$reservation" ]; then
    return 0
  fi
  [ -d "$reservation" ] && [ ! -L "$reservation" ] || return 1
  if [ ! -e "$reservation/owner.json" ] && [ ! -L "$reservation/owner.json" ]; then
    rmdir -- "$reservation"
    return
  fi
  fm_worktrunk_journal_matches "$common" "$2" "$3" "$4" "${reservation##*/}" &&
    jq -e '.phase == "releasing"' "$reservation/owner.json" >/dev/null || return 1
  [ "$(find "$reservation" -mindepth 1 -maxdepth 1 -print)" = "$reservation/owner.json" ] || return 1
  rm -- "$reservation/owner.json" && rmdir -- "$reservation"
}

fm_worktrunk_checkout_absent() { # <project> <worktree>
  local path=$2 rows common admin marker token
  fm_worktrunk_managed_path "$path" || return 1
  [ ! -e "$path" ] && [ ! -L "$path" ] || return 1
  rows=$(set -o pipefail; git -C "$1" worktree list --porcelain -z | tr '\000' '\n') || return 1
  if grep -Fxq -- "worktree $path" <<< "$rows"; then
    return 1
  fi
  # Git moves retain their per-worktree administration directory and marker.
  common=$(fm_worktrunk_common_dir "$1") || return 1
  token=${path%/*}
  token=${token##*/}
  admin="$common/worktrees"
  [ ! -L "$admin" ] || return 1
  [ -e "$admin" ] || return 0
  [ -d "$admin" ] && [ -r "$admin" ] && [ -x "$admin" ] || return 1
  for marker in "$admin"/* "$admin"/.[!.]* "$admin"/..?*; do
    [ -e "$marker" ] || [ -L "$marker" ] || continue
    [ -d "$marker" ] && [ ! -L "$marker" ] && [ -r "$marker" ] && [ -x "$marker" ] || return 1
    marker="$marker/firstmate-worktrunk-owner"
    [ -e "$marker" ] || [ -L "$marker" ] || continue
    [ -f "$marker" ] && [ ! -L "$marker" ] && [ -r "$marker" ] || return 1
    rows=$(cat -- "$marker") || return 1
    [ -n "$rows" ] && [ "$rows" != "$token" ] || return 1
  done
}

fm_worktrunk_remove() ( # <project> <worktree> <task id> <owning home> [--force]
  local project=$1 path=$2 binary reply common backup_lock dirty branch head refs home stage
  local -a options=()
  case "${5:-}" in
    '') ;;
    --force) options+=(--force) ;;
    *) return 1 ;;
  esac
  fm_worktrunk_require_owner "$project" "$path" "$3" "$4" || {
    printf 'error: cannot verify Worktrunk ownership for %s at %s\n' "$3" "$path" >&2
    return 1
  }
  project=$(CDPATH='' cd -- "$project" && pwd -P) || return 1
  home=$(CDPATH='' cd -- "$4" && pwd -P) || return 1
  common=$(fm_worktrunk_common_dir "$project") || return 1
  backup_lock="$common/firstmate-worktrunk-backup.lock"
  fm_lock_try_acquire "$backup_lock" || {
    printf 'REFUSED: Worktrunk backup lock is held for %s\n' "$project" >&2
    return 1
  }
  trap 'fm_lock_release "$backup_lock"' EXIT
  fm_worktrunk_require_owner "$project" "$path" "$3" "$home" || return 1
  if fm_worktrunk_project_is_owned "$project" "$common" "$home" &&
    ! fm_worktrunk_enrollment_matches "$common" "$home"; then
    printf 'REFUSED: verify legacy enrollment with fm-worktrunk-adopt.sh before releasing %s\n' "$path" >&2
    return 1
  fi
  binary=$(fm_worktrunk_binary) || return 1
  branch=$(git -C "$path" branch --show-current) || return 1
  if [ -z "$branch" ]; then
    common=$(fm_worktrunk_common_dir "$project") || return 1
    head=$(git -C "$path" rev-parse --verify HEAD) || return 1
    refs=$(git --git-dir="$common" for-each-ref --contains="$head" --format='%(refname)') || return 1
    if ! grep -Eqv '^refs/(bisect/|rewritten/|worktree/)|^$' <<< "$refs"; then
      printf 'REFUSED: detached HEAD at %s has no durable ref\n' "$path" >&2
      return 1
    fi
  fi
  dirty=$(GIT_OPTIONAL_LOCKS=0 git -C "$path" status --porcelain=v2 --ignore-submodules=none --untracked-files=all) || return 1
  if grep -Eq '^[12u] [^ ]+ S' <<< "$dirty"; then
    printf 'REFUSED: Worktrunk removal cannot preserve submodule changes at %s\n' "$path" >&2
    return 1
  fi
  if [ "${5:-}" = --force ]; then
    if [ -n "$dirty" ]; then
      refs=$(git -C "$project" for-each-ref --format='%(refname)' refs/wt-backup) || return 1
      if grep -Fxq "refs/wt-backup/${branch:-HEAD}" <<< "$refs"; then
        printf 'REFUSED: Worktrunk removal would replace recovery ref refs/wt-backup/%s in %s\n' "${branch:-HEAD}" "$project" >&2
        printf 'Inspect it with git -C %q show --stat refs/wt-backup/%s, preserve or recover its contents, then clear it with git -C %q update-ref -d refs/wt-backup/%s <verified-oid> (see docs/configuration.md "Worktrunk recovery refs").\n' \
          "$project" "${branch:-HEAD}" "$project" "${branch:-HEAD}" >&2
        return 1
      fi
    else
      options=()
    fi
  fi
  stage=$(mktemp "${path%/*}/.owner-release.XXXXXXXX") || return 1
  if ! jq '.phase = "releasing"' "${path%/*}/owner.json" > "$stage" ||
    ! mv -- "$stage" "${path%/*}/owner.json"; then
    rm -f -- "$stage"
    return 1
  fi
  reply=$("$binary" -C "$project" remove --foreground --no-delete-branch \
    --no-hooks --format json ${options[@]+"${options[@]}"} "$path") || return 1
  jq -e --arg path "$path" \
    'length == 1 and .[0].kind == "worktree" and .[0].path == $path and
     .[0].branch_outcome == "not_attempted"' >/dev/null <<< "$reply" || return 1
  fm_worktrunk_finish_release "$project" "$path" "$3" "$home"
)
