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
# where they live. A path that processes must share to exclude each other, such
# as a lock namespace, takes fm_task_tmp_account_base instead, which never
# depends on TMPDIR. The per-task directories stay private (0700, owned by this
# user, writable by nobody else) wherever the base is: the base only decides
# where they are placed.
#
# A base also has to hold those per-task directories safely. Another local
# user who can write in the base may move a directory Firstmate created there
# and put their own in its place, and the pane sources the launch file that
# path names. So a candidate is only accepted when it keeps other users out of
# it (a directory this user owns that nobody else can write in) or when it is
# sticky and owned by root or by this user (there only the owner of an entry
# may remove it), and the private per-user directory is the fallback when no
# candidate qualifies. Every ancestor of a candidate, and of the per-user
# directory, is checked too, since whoever can rename one can replace the whole
# base below it: an ancestor is refused when other users can write in it and it
# is not sticky. A group-writable ancestor is trusted, because the
# administrator controls group membership, and an ancestor's owner is not
# checked: Android owns /data and /data/data, above every Termux directory,
# with a system account.
#
# The base is always an absolute path. The pane that sources the staged
# launch file and the teardown that removes it run in another directory, so a
# relative base would name a different directory there.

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
# Succeeds when <dir> can hold the per-task directories: it is a directory
# this user can write in and search, and it protects the names of the
# directories created inside it.
#
# The second half is what keeps a staged launch directory ours. Another local
# user who can write in the base may move a directory Firstmate created there
# and put their own in its place, and the pane sources the file that path
# names. A base this user owns that nobody else can write in keeps every other
# user out of it; a sticky directory keeps other users from removing or
# renaming an entry they do not own, so a sticky directory owned by root or by
# this user protects the staged directories too. A sticky directory owned by
# another ordinary user does not: its owner may remove any entry in it.
fm_task_tmp_usable() {
  local dir=$1
  [ -n "$dir" ] || return 1
  [ -d "$dir" ] || return 1
  [ -w "$dir" ] || return 1
  [ -x "$dir" ] || return 1
  fm_task_tmp_base_protects_children "$dir" || return 1
  return 0
}

# fm_task_tmp_base_protects_children <dir>
# Succeeds when <dir> protects the names of the per-task directories created
# inside it. The directory is judged by the one it points at, so a symlinked
# system temporary root is judged by the directory behind it. Every ancestor of
# that directory must be sticky when other users (the mode's "other" class) can
# write in it; its group bits and its owner are not checked.
fm_task_tmp_base_protects_children() {
  local dir=$1 physical ancestor info mode uid
  physical=$(cd -- "$dir" 2>/dev/null && pwd -P) || return 1
  ancestor=$physical
  while [ "$ancestor" != "/" ]; do
    ancestor=${ancestor%/*}
    ancestor=${ancestor:-/}
    info=$(fm_task_tmp_dir_mode_uid "$ancestor") || return 1
    mode=${info%% *}
    case "$mode" in
    *[2367]) fm_task_tmp_mode_sticky "$mode" || return 1 ;;
    esac
  done
  info=$(fm_task_tmp_dir_mode_uid "$physical") || return 1
  mode=${info%% *}
  uid=${info##* }
  # Owned by this user, and nobody else may write in it.
  if [ -O "$physical" ] && ! fm_task_tmp_mode_shared_writable "$mode"; then
    return 0
  fi
  # Sticky: only the owner of an entry may remove it. The owner of the
  # directory may remove any entry in it, so only root or this user may own it.
  if fm_task_tmp_mode_sticky "$mode" && { [ "$uid" = 0 ] || [ -O "$physical" ]; }; then
    return 0
  fi
  return 1
}

# fm_task_tmp_dir_mode_uid <dir>
# Prints "<mode> <owner-uid>" for <dir>, the mode in octal including the
# sticky bit. GNU stat answers first; BSD stat (macOS) spells the whole mode as
# its two fields %Mp (special bits) and %Lp (permissions).
fm_task_tmp_dir_mode_uid() {
  stat -c '%a %u' "$1" 2>/dev/null || /usr/bin/stat -f '%Mp%Lp %u' "$1" 2>/dev/null
}

# fm_task_tmp_mode_shared_writable <mode>
# Succeeds when <mode> lets anybody but the owner write in the directory.
fm_task_tmp_mode_shared_writable() {
  local mode=$1 perms group_bits other_bits
  perms=${mode#"${mode%???}"}
  [ "${#perms}" -eq 3 ] || return 0
  group_bits=${perms:1:1}
  other_bits=${perms:2:1}
  case "$group_bits" in 2|3|6|7) return 0 ;; esac
  case "$other_bits" in 2|3|6|7) return 0 ;; esac
  return 1
}

# fm_task_tmp_mode_sticky <mode>
# Succeeds when <mode> has the sticky bit set.
fm_task_tmp_mode_sticky() {
  local mode=$1 high
  high=${mode%???}
  case "$high" in
  *[1357]) return 0 ;;
  esac
  return 1
}

# fm_task_tmp_absolute <path>
# Prints <path> as an absolute path. A relative path is resolved against the
# current working directory, and a path that cannot be resolved is refused.
fm_task_tmp_absolute() {
  local path=$1 dir
  [ -n "$path" ] || return 1
  case "$path" in
  /*)
    printf '%s' "$path"
    return 0
    ;;
  esac
  dir=$(cd -- "$path" 2>/dev/null && pwd -P) || return 1
  [ -n "$dir" ] || return 1
  printf '%s' "$dir"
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
# Prints the first candidate that can hold the per-task directories, as an
# absolute path. Fails when none is, so a caller reports the host's
# temporary-directory setup instead of building a path under a directory that
# cannot hold it.
fm_task_tmp_base_pick() {
  local candidate absolute
  for candidate in "$@"; do
    [ -n "$candidate" ] || continue
    fm_task_tmp_usable "$candidate" || continue
    absolute=$(fm_task_tmp_absolute "$candidate") || continue
    printf '%s' "$absolute"
    return 0
  done
  return 1
}

# fm_task_tmp_user_base
# Prints the per-user temporary base: a private directory under this user's
# home directory ($HOME/.cache/firstmate/tmp). It is created here, private
# (0700, owned by this user), because a per-task directory can only be created
# under a base that already exists. An existing directory of this user is
# tightened to the same privacy the per-task directories get; one this user
# does not own is refused, and so is one whose ancestors let other users
# replace it.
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
  fm_task_tmp_base_protects_children "$leaf" || return 1
  printf '%s' "$leaf"
}

# fm_task_tmp_account_base
# Prints the base for a path that every process of this account must resolve
# identically, such as a lock namespace: the system temporary root when it is
# usable, else the private per-user directory under $HOME. TMPDIR is left out
# on purpose: it differs between login contexts of one account and is absent
# from some, which would give two processes two different locks.
fm_task_tmp_account_base() {
  fm_task_tmp_base_pick "$(fm_task_tmp_system_root)" || fm_task_tmp_user_base
}

# fm_task_tmp_base
# Prints the base directory for per-task temporary paths on this host: the
# system temporary root when it is usable, the host's own temporary directory
# (TMPDIR) when it is not, and a private per-user directory under $HOME when
# neither is. A candidate that is usable but cannot protect the names of the
# per-task directories is not a base, so the private per-user directory is
# used instead. The printed path is absolute.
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
