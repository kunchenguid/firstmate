# shellcheck shell=bash
# Shared resolution of the base directory for per-task temporary paths.
# Usage: . bin/fm-task-tmp-lib.sh
#
# A task's temp root (<base>/fm-<id>/) and the staged launch directory
# (<base>/fm-<id>+<home-token>/) both live under one base directory. This file
# is the single owner of that base: /tmp when /tmp is a usable directory, and
# the host's own temporary directory (TMPDIR) when it is not. A host without a
# usable /tmp - a Termux phone on Android has none, and exports
# TMPDIR=<prefix>/tmp instead - must still be able to launch a task, so the
# base follows the host instead of a fixed path.
#
# Every script that computes these paths resolves the base here, so the spawn
# that creates them and the teardown that later removes them always agree on
# where they live. The per-task directories stay private (0700, owned by this
# user, writable by nobody else) wherever the base is: the base only decides
# where they are placed.

# Set by fm_task_tmp_private_dir: 1 when it created the directory, 0 when it
# reused one.
# shellcheck disable=SC2034 # Output global, read by the sourcing caller.
FM_TASK_TMP_PRIVATE_DIR_CREATED=

# fm_task_tmp_usable <dir>
# Succeeds when <dir> is a directory this user can write in and search, so a
# private per-task directory can be created inside it.
fm_task_tmp_usable() {
  local dir=$1
  [ -n "$dir" ] || return 1
  [ -d "$dir" ] || return 1
  [ -w "$dir" ] || return 1
  [ -x "$dir" ] || return 1
  return 0
}

# fm_task_tmp_base_pick <candidate>...
# Prints the first candidate that is a usable directory. Fails when none is, so
# a caller reports the host's temporary-directory setup instead of building a
# path under a directory that cannot hold it.
fm_task_tmp_base_pick() {
  local candidate
  for candidate in "$@"; do
    [ -n "$candidate" ] || continue
    if fm_task_tmp_usable "$candidate"; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

# fm_task_tmp_base
# Prints the base directory for per-task temporary paths on this host: /tmp
# when it is usable, otherwise the host's own temporary directory (TMPDIR).
fm_task_tmp_base() {
  local fallback=${TMPDIR:-}
  # A trailing separator would only put a doubled separator in every path below.
  while [ "$fallback" != "/" ] && [ "${fallback%/}" != "$fallback" ]; do
    fallback=${fallback%/}
  done
  fm_task_tmp_base_pick /tmp "$fallback"
}

# fm_task_tmp_root <base> <task-id>
# Prints the per-task temp root path under <base>.
fm_task_tmp_root() {
  local base=$1 id=$2
  printf '%s/fm-%s' "$base" "$id"
}

# fm_task_launch_root <base> <task-id> <home-token>
# Prints the staged launch directory path under <base>. The home token keeps
# equal task ids of different Firstmate homes apart.
fm_task_launch_root() {
  local base=$1 id=$2 token=$3
  printf '%s/fm-%s+%s' "$base" "$id" "$token"
}

# fm_task_tmp_private_dir <path> <label>
# Creates <path> as a private directory (0700, owned by this user, writable by
# nobody else), or accepts an existing directory that already is one and
# tightens it. Sets FM_TASK_TMP_PRIVATE_DIR_CREATED=1 when it created the
# directory and 0 when it reused one.
#
# A path that cannot be created and a path that exists but is not private are
# different failures, and the refusal names which one happened: a caller that
# reported only the second one would claim that a path exists when it never
# did.
fm_task_tmp_private_dir() {
  local path=$1 label=$2
  FM_TASK_TMP_PRIVATE_DIR_CREATED=0
  if (umask 077 && mkdir "$path") 2>/dev/null; then
    FM_TASK_TMP_PRIVATE_DIR_CREATED=1
    return 0
  fi
  if [ ! -e "$path" ] && [ ! -L "$path" ]; then
    echo "error: could not create the $label $path; its parent directory does not allow creating it; refusing to stage the launch command there; inspect the host's temporary directory, then retry" >&2
    return 1
  fi
  if [ -L "$path" ] || [ ! -d "$path" ] || [ ! -O "$path" ] ||
    [ -n "$(find "$path" -prune \( -perm -g=w -o -perm -o=w \) -print 2>/dev/null)" ] ||
    ! chmod 700 "$path"; then
    echo "error: $label $path already exists and is not a private directory owned by this user; refusing to stage the launch command there; inspect and remove it, then retry" >&2
    return 1
  fi
  return 0
}
