#!/usr/bin/env bash
# fm-exclude-tools-lib.sh - shared parsing, runtime-support checks, and
# per-launch resolution for this home's worker tool lists, sourced by
# bin/fm-spawn.sh, bin/fm-control.sh, and bin/fm-promote.sh:
#   config/crew-exclude-tools  hard exclusions: tools no ship or scout worker gets
#   config/crew-opt-in-tools   lean worker tools: tools a worker gets only when
#                              its task opts in to them (opt_in_tools= in meta)
#
# docs/configuration.md "Worker tool exclusions" and "Lean worker tools" own the
# file formats, precedence, and operator contract; bin/fm-spawn.sh's header
# owns launch-flag mechanics. Name verification belongs inside the worker's
# loaded-tool registry, never in an out-of-band server connection from these
# launch-time checks.

# The one reserved entry: automatic claude.ai connector loading, which a Claude
# launch switches off with the disableClaudeAiConnectors setting rather than a
# tool name. It never reaches a runtime's tool-name flag.
FM_TOOLS_CONNECTORS_ENTRY=claude.ai-connectors
# A single claude.ai connector's tools are named mcp__claude_ai_<Name>.
FM_TOOLS_CONNECTOR_PREFIX=mcp__claude_ai_

# fm_tool_list_names <config-dir> <file-name>: print the comma-joined entries of
# config/<file-name>, empty when the file is absent or lists nothing. Non-zero
# with the reason on stderr when the file or an entry is invalid.
fm_tool_list_names() {
  local config=$1 name=$2 file line names='' present
  file=$config/$name
  present=$(perl -MErrno=ENOENT -e '
    if (lstat $ARGV[0]) { print 1 }
    elsif ($! == ENOENT) { print 0 }
    else { die "error: cannot inspect config/$ARGV[1]: $!\n" }
  ' -- "$file" "$name") || return 1
  [ "$present" = 1 ] || return 0
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    echo "error: config/$name must be a readable regular file" >&2
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    case "$line" in
    '' | '#'*) continue ;;
    esac
    if [ -n "${line//[A-Za-z0-9_.-]/}" ]; then
      echo "error: config/$name has a malformed entry '$line'; expected one tool name per line using only letters, digits, _ . and - (blank lines and # comment lines are allowed)" >&2
      return 1
    fi
    names="${names:+$names,}$line"
  done <"$file" || {
    echo "error: cannot read config/$name" >&2
    return 1
  }
  printf '%s' "$names"
}

# fm_exclude_tools_names <config-dir>: config/crew-exclude-tools entries.
fm_exclude_tools_names() {
  fm_tool_list_names "$1" crew-exclude-tools
}

# fm_tools_list_has <comma-list> <name>: succeed when the list holds the name.
fm_tools_list_has() {
  case ",$1," in
  *",$2,"*) return 0 ;;
  esac
  return 1
}

# fm_tools_runtime_hides <harness> <raw-launch 0|1> [<backend>]: succeed when
# this launch has a verified way to hide tools. T3 Code starts the agent
# itself, so a Firstmate-built flag never reaches it.
fm_tools_runtime_hides() {
  [ "$2" != 1 ] || return 1
  [ "${3:-}" != t3code ] || return 1
  case "$1" in
  claude | pi | pi-signed) return 0 ;;
  esac
  return 1
}

# fm_exclude_tools_check <harness> <raw-launch 0|1> <config-dir>: succeed when
# this launch can honor the home's hard exclusion list (empty list, or a
# runtime that hides tools); otherwise refuse naming the file. Prints the names
# on stdout. The backend is not consulted, so a T3 Code launch keeps its
# earlier behavior here.
fm_exclude_tools_check() {
  local harness=$1 raw=$2 config=$3 names
  names=$(fm_exclude_tools_names "$config") || return 1
  if [ -n "$names" ] && ! fm_tools_runtime_hides "$harness" "$raw"; then
    if [ "$raw" = 1 ]; then
      echo "error: config/crew-exclude-tools lists tools to hide, but a raw launch command cannot hide tools; remove the entries or launch a runtime that supports them (claude, pi, pi-signed)" >&2
    else
      echo "error: config/crew-exclude-tools lists tools to hide, but the $harness runtime cannot hide tools, so this launch is refused rather than running with them available; empty the file or launch a runtime that supports exclusion (claude, pi, pi-signed)" >&2
    fi
    return 1
  fi
  printf '%s' "$names"
}

# fm_opt_in_tools_request <config-dir> <comma-list>: validate a task's
# dispatch-time opt-in strictly and print it normalized (entries trimmed,
# duplicates dropped, order kept). Every entry must be listed in
# config/crew-opt-in-tools, because an opt-in only restores a tool that file
# hides, and none may be a hard exclusion, which no opt-in restores. An opt-in
# of a single claude.ai connector must pass fm_tools_connector_opt_in.
fm_opt_in_tools_request() {
  local config=$1 request=$2 policy hard entry out='' rest rc
  policy=$(fm_tool_list_names "$config" crew-opt-in-tools) || return 1
  hard=$(fm_exclude_tools_names "$config") || return 1
  rest=$request,
  while [ -n "$rest" ]; do
    entry=${rest%%,*}
    rest=${rest#*,}
    entry=${entry#"${entry%%[![:space:]]*}"}
    entry=${entry%"${entry##*[![:space:]]}"}
    if [ -z "$entry" ] || [ -n "${entry//[A-Za-z0-9_.-]/}" ]; then
      echo "error: --opt-in-tools has a malformed entry '$entry'; expected comma-separated entries of config/crew-opt-in-tools" >&2
      return 1
    fi
    if ! fm_tools_list_has "$policy" "$entry"; then
      echo "error: --opt-in-tools names '$entry', which config/crew-opt-in-tools does not list; an opt-in only restores a tool that file keeps from workers, so name one of its entries${policy:+ ($policy)}" >&2
      return 1
    fi
    if fm_tools_list_has "$hard" "$entry"; then
      echo "error: --opt-in-tools names '$entry', which config/crew-exclude-tools hides from every worker; an opt-in never restores a hard exclusion" >&2
      return 1
    fi
    fm_tools_list_has "$out" "$entry" || out="${out:+$out,}$entry"
  done
  rc=0
  fm_tools_connector_opt_in "$policy" "$hard" "$out" || rc=$?
  [ "$rc" != 2 ] || return 1
  printf '%s' "$out"
}

# fm_tools_connector_opt_in <lean> <hard> <opt-in>: decide whether a task's
# opt-in of individual claude.ai connector entries of the lean list
# (mcp__claude_ai_<Name>) turns automatic connector loading on for that task,
# while the lean list's other connector entries stay hidden. Returns 0 when it
# does, 1 when no such opt-in needs it (none named, or loading is on anyway),
# and 2 with the reason on stderr when it cannot: config/crew-exclude-tools
# hides the reserved entry, or the lean list hides no other connector
# individually, so loading would restore every connector.
fm_tools_connector_opt_in() {
  local lean=$1 hard=$2 optin=$3 entry rest named='' others=0
  rest=${lean:+$lean,}
  while [ -n "$rest" ]; do
    entry=${rest%%,*}
    rest=${rest#*,}
    case "$entry" in
    "$FM_TOOLS_CONNECTOR_PREFIX"*)
      if fm_tools_list_has "$optin" "$entry" && ! fm_tools_list_has "$hard" "$entry"; then
        named="${named:+$named,}$entry"
      else
        others=1
      fi
      ;;
    esac
  done
  [ -n "$named" ] || return 1
  if fm_tools_list_has "$hard" "$FM_TOOLS_CONNECTORS_ENTRY"; then
    echo "error: --opt-in-tools names the claude.ai connector '$named', but config/crew-exclude-tools hides $FM_TOOLS_CONNECTORS_ENTRY from every worker, so no claude.ai connector can load; an opt-in never restores a hard exclusion" >&2
    return 2
  fi
  if ! fm_tools_list_has "$lean" "$FM_TOOLS_CONNECTORS_ENTRY" || fm_tools_list_has "$optin" "$FM_TOOLS_CONNECTORS_ENTRY"; then
    return 1
  fi
  if [ "$others" = 0 ]; then
    echo "error: --opt-in-tools names the claude.ai connector '$named', but config/crew-opt-in-tools hides the account's other connectors only through $FM_TOOLS_CONNECTORS_ENTRY, so turning connector loading on for it would load every connector; list the account's connectors individually in config/crew-opt-in-tools (for example ${FM_TOOLS_CONNECTOR_PREFIX}Higgsfield) alongside $FM_TOOLS_CONNECTORS_ENTRY" >&2
    return 2
  fi
  return 0
}

# fm_worker_tools_resolve <harness> <raw-launch 0|1> <backend> <config-dir> <opt-in>:
# resolve one ship or scout launch's tool lists. Refuses (non-zero, reason on
# stderr) only for an invalid file or a hard exclusion list this launch cannot
# honor. The lean list is skipped, with a notice on stderr, where the launch
# cannot hide tools, so it never blocks such a launch. <opt-in> is the task's
# recorded opt-in; an entry the lean list no longer names is simply available,
# and a hard exclusion wins over it. An opted-in claude.ai connector entry turns
# connector loading on as fm_tools_connector_opt_in decides; where that refuses,
# the recorded entry stays hidden and loading stays off. Sets, in the caller's
# shell:
#   FM_TOOLS_HARD           hard exclusions, reserved entry removed
#   FM_TOOLS_HIDDEN         every tool name this launch hides, reserved entry removed
#   FM_TOOLS_CONNECTORS_OFF 1 when automatic claude.ai connector loading is off
#   FM_TOOLS_LEAN           none | applied | skipped
#   FM_TOOLS_LEAN_HIDDEN    lean entries hidden from this launch (reserved entry kept)
#   FM_TOOLS_OPTED_IN       lean entries this task's opt-in restores
# shellcheck disable=SC2034 # Output globals, read by the sourcing caller.
fm_worker_tools_resolve() {
  local harness=$1 raw=$2 backend=$3 config=$4 optin=$5 hard lean entry rest all='' connectors
  FM_TOOLS_HARD=
  FM_TOOLS_HIDDEN=
  FM_TOOLS_CONNECTORS_OFF=0
  FM_TOOLS_LEAN=none
  FM_TOOLS_LEAN_HIDDEN=
  FM_TOOLS_OPTED_IN=
  hard=$(fm_exclude_tools_check "$harness" "$raw" "$config") || return 1
  lean=$(fm_tool_list_names "$config" crew-opt-in-tools) || return 1
  if [ -n "$lean" ]; then
    if fm_tools_runtime_hides "$harness" "$raw" "$backend"; then
      FM_TOOLS_LEAN=applied
      connectors=0
      fm_tools_connector_opt_in "$lean" "$hard" "$optin" 2>/dev/null || connectors=$?
      rest=$lean,
      while [ -n "$rest" ]; do
        entry=${rest%%,*}
        rest=${rest#*,}
        [ "$connectors" != 0 ] || [ "$entry" != "$FM_TOOLS_CONNECTORS_ENTRY" ] || continue
        if fm_tools_list_has "$optin" "$entry" && ! fm_tools_list_has "$hard" "$entry" \
          && { [ "$connectors" != 2 ] || [ "${entry#"$FM_TOOLS_CONNECTOR_PREFIX"}" = "$entry" ]; }; then
          FM_TOOLS_OPTED_IN="${FM_TOOLS_OPTED_IN:+$FM_TOOLS_OPTED_IN,}$entry"
        else
          FM_TOOLS_LEAN_HIDDEN="${FM_TOOLS_LEAN_HIDDEN:+$FM_TOOLS_LEAN_HIDDEN,}$entry"
        fi
      done
    else
      FM_TOOLS_LEAN=skipped
      if [ "$raw" = 1 ]; then
        echo "notice: config/crew-opt-in-tools is not applied to this raw launch command, which cannot hide tools; the worker starts with its usual tools" >&2
      elif [ "$backend" = t3code ]; then
        echo "notice: config/crew-opt-in-tools is not applied on backend=t3code, which starts the agent itself and cannot hide tools; the worker starts with its usual tools" >&2
      else
        echo "notice: config/crew-opt-in-tools is not applied to this $harness launch: the $harness runtime has no verified way to hide tools, so the worker starts with its usual tools" >&2
      fi
    fi
  fi
  rest=${hard:+$hard,}${FM_TOOLS_LEAN_HIDDEN:+$FM_TOOLS_LEAN_HIDDEN,}
  while [ -n "$rest" ]; do
    entry=${rest%%,*}
    rest=${rest#*,}
    fm_tools_list_has "$all" "$entry" || all="${all:+$all,}$entry"
  done
  rest=${all:+$all,}
  while [ -n "$rest" ]; do
    entry=${rest%%,*}
    rest=${rest#*,}
    if [ "$entry" = "$FM_TOOLS_CONNECTORS_ENTRY" ]; then
      FM_TOOLS_CONNECTORS_OFF=1
    else
      FM_TOOLS_HIDDEN="${FM_TOOLS_HIDDEN:+$FM_TOOLS_HIDDEN,}$entry"
    fi
  done
  rest=${hard:+$hard,}
  while [ -n "$rest" ]; do
    entry=${rest%%,*}
    rest=${rest#*,}
    [ "$entry" = "$FM_TOOLS_CONNECTORS_ENTRY" ] \
      || FM_TOOLS_HARD="${FM_TOOLS_HARD:+$FM_TOOLS_HARD,}$entry"
  done
  return 0
}

# fm_worker_tools_brief_section: print the launch-brief section that tells a
# worker which lean tools it has, from fm_worker_tools_resolve's results.
# Prints nothing unless the lean list applies to this launch.
fm_worker_tools_brief_section() {
  local hidden opted
  [ "$FM_TOOLS_LEAN" = applied ] || return 0
  hidden=${FM_TOOLS_LEAN_HIDDEN//,/, }
  hidden=${hidden/$FM_TOOLS_CONNECTORS_ENTRY/$FM_TOOLS_CONNECTORS_ENTRY (automatic claude.ai connector loading)}
  opted=${FM_TOOLS_OPTED_IN//,/, }
  printf '\n# Worker tools\n'
  printf '%s\n' "This home keeps some extra tools out of its workers unless a task opts in to them."
  printf '%s\n' "Opted in for this task: ${opted:-none}."
  [ -z "$hidden" ] || printf '%s\n' "Not loaded for this task: $hidden."
  printf '%s\n' "If the work needs a tool that is not loaded, report \`blocked:\` naming it instead of working around its absence."
}
