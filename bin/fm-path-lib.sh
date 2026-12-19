#!/usr/bin/env bash
# fm-path-lib.sh - fork-free pathname and file-read helpers with no source-time
# side effects, so read-only callers can load them without any library's state
# setup.
#
# Each assigns <output-variable> exactly what `$(dirname -- <path>)`,
# `$(basename -- <path>)`, or `$(cat -- <file> 2>/dev/null)` would: POSIX
# component rules, and the command substitution's removal of trailing newlines.

fm_dirname_to() {  # <output-variable> <path>
  local fm_path=$2
  case "$fm_path" in
    '') fm_path=. ;;
    *[!/]*)
      fm_path=${fm_path%"${fm_path##*[!/]}"}
      case "$fm_path" in
        */*)
          fm_path=${fm_path%/*}
          fm_path=${fm_path%"${fm_path##*[!/]}"}
          [ -n "$fm_path" ] || fm_path=/
          ;;
        *) fm_path=. ;;
      esac
      ;;
    *) fm_path=/ ;;
  esac
  while [ "${fm_path%$'\n'}" != "$fm_path" ]; do fm_path=${fm_path%$'\n'}; done
  printf -v "$1" '%s' "$fm_path"
}

fm_basename_to() {  # <output-variable> <path>
  local fm_path=$2
  case "$fm_path" in
    '') ;;
    *[!/]*) fm_path=${fm_path%"${fm_path##*[!/]}"}; fm_path=${fm_path##*/} ;;
    *) fm_path=/ ;;
  esac
  while [ "${fm_path%$'\n'}" != "$fm_path" ]; do fm_path=${fm_path%$'\n'}; done
  printf -v "$1" '%s' "$fm_path"
}

# A text file's whole content, as `$(cat -- <file> 2>/dev/null)` would read it,
# without the fork: returns 1 and assigns empty when the file is missing,
# unreadable, or a directory. Meant for small text records (pid, counter, hash,
# marker, capture files); a NUL byte ends the read, where the substitution
# would drop it.
fm_read_file_into() {  # <output-variable> <file>
  local __fm_rfi_content='' __fm_rfi_ok=0
  # A failed redirection is not negated by `!`, so the read's status is tested
  # through `||` instead.
  [ -d "$2" ] || { { IFS= read -r -d '' __fm_rfi_content || :; } 2>/dev/null < "$2" && __fm_rfi_ok=1; }
  if [ "$__fm_rfi_ok" -eq 0 ]; then
    printf -v "$1" '%s' ''
    return 1
  fi
  while :; do
    case "$__fm_rfi_content" in
      *$'\n') __fm_rfi_content=${__fm_rfi_content%$'\n'} ;;
      *) break ;;
    esac
  done
  printf -v "$1" '%s' "$__fm_rfi_content"
}
