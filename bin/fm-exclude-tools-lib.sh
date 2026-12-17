#!/usr/bin/env bash
# fm-exclude-tools-lib.sh - shared parsing and runtime-support checks for
# config/crew-exclude-tools, sourced by bin/fm-spawn.sh and bin/fm-control.sh.
# fm_tool_name_list is also the shared parser for config/crew-launch-profile
# (bin/fm-launch-profile-lib.sh), since both files use one tool name per line.
#
# docs/configuration.md "Worker tool exclusions" owns the file format and
# operator contract; bin/fm-spawn.sh's header owns launch-flag mechanics.
# Name verification belongs inside the worker's loaded-tool registry, never
# in an out-of-band server connection from these launch-time checks.

# fm_tool_name_list <file> <label>: print the comma-joined tool names from
# <file>, one name per line, in the format config/crew-exclude-tools and
# config/crew-launch-profile share. Empty when the file is absent or lists
# nothing. Non-zero with the reason on stderr when the file or an entry is
# invalid; <label> names the file in the message, e.g.
# "config/crew-exclude-tools".
fm_tool_name_list() {
  local file=$1 label=$2 line names='' present
  present=$(perl -MErrno=ENOENT -e '
    if (lstat $ARGV[0]) { print 1 }
    elsif ($! == ENOENT) { print 0 }
    else { die "error: cannot inspect $ARGV[1]: $!\n" }
  ' -- "$file" "$label") || return 1
  [ "$present" = 1 ] || return 0
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    echo "error: $label must be a readable regular file" >&2
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    case "$line" in
    '' | '#'*) continue ;;
    esac
    if [ -n "${line//[A-Za-z0-9_.-]/}" ]; then
      echo "error: $label has a malformed entry '$line'; expected one tool name per line using only letters, digits, _ . and - (blank lines and # comment lines are allowed)" >&2
      return 1
    fi
    names="${names:+$names,}$line"
  done <"$file" || {
    echo "error: cannot read $label" >&2
    return 1
  }
  printf '%s' "$names"
}

# fm_exclude_tools_names <config-dir>: print the comma-joined names, empty when
# the file is absent or lists nothing. Non-zero with the reason on stderr when
# the file or an entry is invalid.
fm_exclude_tools_names() {
  fm_tool_name_list "$1/crew-exclude-tools" "config/crew-exclude-tools"
}

# fm_exclude_tools_check <harness> <raw-launch 0|1> <config-dir> <strict-mcp
# 0|1>: succeed when this launch can honor the home's list (empty list, or a
# runtime that hides tools); otherwise refuse naming the file. Prints the
# names on stdout. <strict-mcp> states whether this same launch already
# confines MCP servers to an explicit, empty --mcp-config (true only under an
# active config/crew-launch-profile, bin/fm-launch-profile-lib.sh); omit or
# pass 0 otherwise. Hiding ToolSearch without that confinement refuses: a
# Claude worker with no ToolSearch tool loads every configured MCP server's
# full tool schema up front instead of deferring it, measured at +87-99k
# tokens of context (docs/verification/runtime-backends.md).
fm_exclude_tools_check() {
  local harness=$1 raw=$2 config=$3 strict_mcp=${4:-0} names
  names=$(fm_exclude_tools_names "$config") || return 1
  if [ -n "$names" ]; then
    if [ "$raw" = 1 ]; then
      echo "error: config/crew-exclude-tools lists tools to hide, but a raw launch command cannot hide tools; remove the entries or launch a runtime that supports them (claude, pi, pi-signed)" >&2
      return 1
    fi
    case "$harness" in
    claude | pi | pi-signed) ;;
    *)
      echo "error: config/crew-exclude-tools lists tools to hide, but the $harness runtime cannot hide tools, so this launch is refused rather than running with them available; empty the file or launch a runtime that supports exclusion (claude, pi, pi-signed)" >&2
      return 1
      ;;
    esac
    case "$harness,$names," in
    claude,*,ToolSearch,* | claude,ToolSearch,*)
      if [ "$strict_mcp" != 1 ]; then
        echo "error: config/crew-exclude-tools hides ToolSearch, but this launch is not confining MCP servers to an explicit, empty --mcp-config; without ToolSearch deferring MCP tool search, every configured MCP server's full tool schema loads up front instead (measured regression: +87-99k tokens, docs/verification/runtime-backends.md). Remove ToolSearch from the list, or launch under an active config/crew-launch-profile, which always pairs an empty, strict MCP config with the launch." >&2
        return 1
      fi
      ;;
    esac
  fi
  printf '%s' "$names"
}
