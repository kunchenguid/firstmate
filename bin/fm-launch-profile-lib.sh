#!/usr/bin/env bash
# fm-launch-profile-lib.sh - shared parsing and applicability checks for
# config/crew-launch-profile, sourced by bin/fm-spawn.sh and bin/fm-control.sh.
# Depends on fm_tool_name_list from bin/fm-exclude-tools-lib.sh, sourced
# first by both callers.
#
# docs/configuration.md "Worker launch profile" owns the file formats and
# operator contract; bin/fm-spawn.sh's header owns launch-flag mechanics.

# Globals fm_launch_profile_resolve fills; call it directly, never through
# command substitution, so the globals reach the caller.
FM_LAUNCH_PROFILE_ACTIVE=0
# shellcheck disable=SC2034 # Output globals read by sourcing callers (bin/fm-spawn.sh, bin/fm-control.sh).
FM_LAUNCH_PROFILE_TOOLS=
# shellcheck disable=SC2034 # Output globals read by sourcing callers (bin/fm-spawn.sh, bin/fm-control.sh).
FM_LAUNCH_PROFILE_PLUGIN_DIR=
# shellcheck disable=SC2034 # Output globals read by sourcing callers (bin/fm-spawn.sh, bin/fm-control.sh).
FM_LAUNCH_PROFILE_SYSTEM_PROMPT=

# fm_launch_profile_resolve <config-dir>: resolve config/crew-launch-profile
# and its optional config/crew-launch-profile-plugin-dir and
# config/crew-launch-profile-system-prompt siblings, filling the globals
# above. FM_LAUNCH_PROFILE_ACTIVE is 1 only when config/crew-launch-profile is
# present and lists at least one tool name; the other globals stay empty when
# their own file is absent. Non-zero with the reason on stderr when a file is
# malformed, unreadable, or (crew-launch-profile only) present but empty.
fm_launch_profile_resolve() {
  local config=$1 tools_file plugin_file prompt_file present tools plugin_dir prompt_text
  FM_LAUNCH_PROFILE_ACTIVE=0
  FM_LAUNCH_PROFILE_TOOLS=
  FM_LAUNCH_PROFILE_PLUGIN_DIR=
  FM_LAUNCH_PROFILE_SYSTEM_PROMPT=
  tools_file=$config/crew-launch-profile
  present=$(perl -MErrno=ENOENT -e '
    if (lstat $ARGV[0]) { print 1 }
    elsif ($! == ENOENT) { print 0 }
    else { die "error: cannot inspect $ARGV[1]: $!\n" }
  ' -- "$tools_file" "config/crew-launch-profile") || return 1
  [ "$present" = 1 ] || return 0
  tools=$(fm_tool_name_list "$tools_file" "config/crew-launch-profile") || return 1
  if [ -z "$tools" ]; then
    echo "error: config/crew-launch-profile is present but lists no tools; a Claude worker launched under it would start with --allowedTools empty, denying every tool. List at least one allowed tool name, one per line." >&2
    return 1
  fi
  FM_LAUNCH_PROFILE_TOOLS=$tools
  FM_LAUNCH_PROFILE_ACTIVE=1

  plugin_file=$config/crew-launch-profile-plugin-dir
  present=$(perl -MErrno=ENOENT -e '
    if (lstat $ARGV[0]) { print 1 }
    elsif ($! == ENOENT) { print 0 }
    else { die "error: cannot inspect $ARGV[1]: $!\n" }
  ' -- "$plugin_file" "config/crew-launch-profile-plugin-dir") || return 1
  if [ "$present" = 1 ]; then
    if [ ! -f "$plugin_file" ] || [ ! -r "$plugin_file" ]; then
      echo "error: config/crew-launch-profile-plugin-dir must be a readable regular file" >&2
      return 1
    fi
    plugin_dir=$(cat -- "$plugin_file") || {
      echo "error: cannot read config/crew-launch-profile-plugin-dir" >&2
      return 1
    }
    plugin_dir=${plugin_dir%$'\n'}
    case "$plugin_dir" in
    *$'\n'*)
      echo "error: config/crew-launch-profile-plugin-dir must hold exactly one line, an absolute directory path" >&2
      return 1
      ;;
    /*) ;;
    *)
      echo "error: config/crew-launch-profile-plugin-dir must hold an absolute path, got '$plugin_dir'" >&2
      return 1
      ;;
    esac
    if [ ! -d "$plugin_dir" ]; then
      echo "error: config/crew-launch-profile-plugin-dir names '$plugin_dir', which is not an existing directory" >&2
      return 1
    fi
    FM_LAUNCH_PROFILE_PLUGIN_DIR=$plugin_dir
  fi

  prompt_file=$config/crew-launch-profile-system-prompt
  present=$(perl -MErrno=ENOENT -e '
    if (lstat $ARGV[0]) { print 1 }
    elsif ($! == ENOENT) { print 0 }
    else { die "error: cannot inspect $ARGV[1]: $!\n" }
  ' -- "$prompt_file" "config/crew-launch-profile-system-prompt") || return 1
  if [ "$present" = 1 ]; then
    if [ ! -f "$prompt_file" ] || [ ! -r "$prompt_file" ]; then
      echo "error: config/crew-launch-profile-system-prompt must be a readable regular file" >&2
      return 1
    fi
    prompt_text=$(cat -- "$prompt_file") || {
      echo "error: cannot read config/crew-launch-profile-system-prompt" >&2
      return 1
    }
    FM_LAUNCH_PROFILE_SYSTEM_PROMPT=$prompt_text
  fi
  return 0
}

# fm_launch_profile_check <harness> <kind> <raw-launch 0|1> <config-dir>:
# resolve config/crew-launch-profile (filling the FM_LAUNCH_PROFILE_* globals)
# and refuse when it is active but this launch cannot honor it. The profile
# supports only Claude ship and scout launches; a secondmate agent never
# reads or refuses on it, matching config/crew-exclude-tools. Call directly,
# never through command substitution.
fm_launch_profile_check() {
  local harness=$1 kind=$2 raw=$3 config=$4
  if [ "$kind" = secondmate ]; then
    FM_LAUNCH_PROFILE_ACTIVE=0
    # shellcheck disable=SC2034 # Output globals read by sourcing callers (bin/fm-spawn.sh, bin/fm-control.sh).
    FM_LAUNCH_PROFILE_TOOLS=
    # shellcheck disable=SC2034 # Output globals read by sourcing callers (bin/fm-spawn.sh, bin/fm-control.sh).
    FM_LAUNCH_PROFILE_PLUGIN_DIR=
    # shellcheck disable=SC2034 # Output globals read by sourcing callers (bin/fm-spawn.sh, bin/fm-control.sh).
    FM_LAUNCH_PROFILE_SYSTEM_PROMPT=
    return 0
  fi
  fm_launch_profile_resolve "$config" || return 1
  [ "$FM_LAUNCH_PROFILE_ACTIVE" = 1 ] || return 0
  if [ "$raw" = 1 ] || [ "$harness" != claude ]; then
    echo "error: config/crew-launch-profile is active, but this launch cannot honor it: it supports only the claude runtime (not $harness, and not a raw launch command). Remove the file or launch claude." >&2
    return 1
  fi
}
