# shellcheck shell=bash
# Shared resolution of the base directory for per-task temporary paths.
# Usage: . bin/fm-task-tmp-lib.sh
#
# A task's temp root (<base>/fm-<id>/) and the staged launch directory
# (<base>/fm-<id>+<home-token>/) both live under one base directory. This file
# is the single owner of that base: the host's system temporary root when it is
# usable, the host's own temporary directory (TMPDIR) when it is not, and a
# private per-user directory under $HOME when neither is. A host without a
# usable /tmp - a Termux phone on Android has none, and exports
# TMPDIR=<prefix>/tmp instead - must still be able to launch a task, so the
# base follows the host instead of a fixed path. The per-user directory is the
# last candidate because it is the only one that survives a scrubbed
# environment: the transport that starts a phone's second mate passes HOME but
# no TMPDIR, so the per-user directory is the only base that remains there.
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

# fm_task_tmp_system_root
# Prints the host's system temporary root: /tmp. A host that has none - a
# Termux phone on Android has none - reaches the next candidate instead.
fm_task_tmp_system_root() {
  printf '%s' '/tmp'
}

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

# fm_task_tmp_private_ok <dir>
# Succeeds when <dir> is a real directory this user owns that nobody else can
# write in.
fm_task_tmp_private_ok() {
  local dir=$1
  [ -n "$dir" ] || return 1
  [ -d "$dir" ] || return 1
  [ ! -L "$dir" ] || return 1
  [ -O "$dir" ] || return 1
  [ -z "$(find "$dir" -prune \( -perm -g=w -o -perm -o=w \) -print 2>/dev/null)" ] || return 1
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

# fm_task_tmp_user_base
# Prints the per-user temporary base: a private directory under this user's
# home directory ($HOME/.cache/firstmate/tmp). It is created here, private
# (0700, owned by this user), because a per-task directory can only be created
# under a base that already exists. An existing directory of this user is
# tightened to the same privacy the per-task directories get; one this user
# does not own is refused.
fm_task_tmp_user_base() {
  local home=${HOME:-} parent leaf
  [ -n "$home" ] || return 1
  case "$home" in
  /*) : ;;
  *) return 1 ;;
  esac
  parent="$home/.cache/firstmate"
  leaf="$parent/tmp"
  (umask 077 && mkdir -p "$parent") 2>/dev/null || return 1
  if ! (umask 077 && mkdir "$leaf") 2>/dev/null; then
    [ -d "$leaf" ] && [ ! -L "$leaf" ] && [ -O "$leaf" ] || return 1
    chmod 700 "$leaf" 2>/dev/null || return 1
  fi
  fm_task_tmp_private_ok "$leaf" || return 1
  printf '%s' "$leaf"
}

# fm_task_tmp_base
# Prints the base directory for per-task temporary paths on this host: the
# system temporary root when it is usable, the host's own temporary directory
# (TMPDIR) when it is not, and a private per-user directory under $HOME when
# neither is.
fm_task_tmp_base() {
  local fallback=${TMPDIR:-}
  # A trailing separator would only put a doubled separator in every path below.
  while [ "$fallback" != "/" ] && [ "${fallback%/}" != "$fallback" ]; do
    fallback=${fallback%/}
  done
  local base
  base=$(fm_task_tmp_base_pick "$(fm_task_tmp_system_root)" "$fallback") && {
    printf '%s' "$base"
    return 0
  }
  fm_task_tmp_user_base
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
    echo "error: could not create the $label $path; refusing to stage the launch command there; check the parent directory's permissions and the free space on its filesystem, then retry" >&2
    return 1
  fi
  if ! fm_task_tmp_private_ok "$path" || ! chmod 700 "$path"; then
    echo "error: $label $path already exists and is not a private directory owned by this user; refusing to stage the launch command there; inspect and remove it, then retry" >&2
    return 1
  fi
  return 0
}
