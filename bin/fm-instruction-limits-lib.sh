#!/usr/bin/env bash
# fm-instruction-limits-lib.sh - the single owner of the project-instruction
# size limit Firstmate gives Codex, and of the check that reports a Codex
# primary whose AGENTS.md did not fit.
#
# Sourced, never executed. Codex loads at most project_doc_max_bytes of the
# AGENTS.md files between the project root and its working directory, 32768 by
# default, and drops the rest with nothing on screen. This repository's
# AGENTS.md is larger than that default.
#
#   FM_CODEX_PROJECT_DOC_MAX_BYTES
#       The limit every Codex launch bin/fm-spawn.sh builds carries. It is a
#       ceiling, not a reservation, so a short AGENTS.md costs nothing extra.
#
#   fm_codex_launch_doc_limit
#       Prints the limit given on the command line of the Codex process this
#       one descends from, or nothing. That flag outranks every config file.
#
#   fm_codex_configured_doc_limit <dir>
#       Prints the limit the installed Codex resolves from its configuration
#       files for a session in <dir>, or nothing when it cannot say within
#       FM_CODEX_CONFIG_READ_TIMEOUT seconds (5). Codex answers this itself
#       through its app-server, because whether <dir>'s own .codex/config.toml
#       counts depends on Codex's trust records. No thread is started, so no
#       model, hook, or MCP server runs.
#
#   fm_codex_rules_truncation_report <dir>
#       Prints one CODEX_RULES_TRUNCATED line when the Codex session this runs
#       in loaded only part of <dir>/AGENTS.md, and nothing otherwise. A limit
#       that cannot be read counts as Codex's default.

FM_CODEX_PROJECT_DOC_DEFAULT_BYTES=32768
FM_CODEX_PROJECT_DOC_MAX_BYTES=131072

fm_codex_launch_doc_limit() {
  local pid=$$ hop=0 comm args
  while [ "$hop" -lt 32 ]; do
    hop=$((hop + 1))
    comm=$(ps -o comm= -p "$pid" 2>/dev/null) || comm=
    if [ "${comm##*/}" = codex ]; then
      args=$(ps -o args= -p "$pid" 2>/dev/null) || return 0
      _fm_codex_args_doc_limit "$args"
      return 0
    fi
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    case "$pid" in '' | 0 | *[!0-9]*) return 0 ;; esac
  done
}

# Reads <args> (ps's flattened argv) option by option and stops at the first
# positional argument, the opening prompt, so prompt text is never taken for
# configuration. The last -c project_doc_max_bytes=N wins, as in Codex. An
# option it cannot tell apart from the prompt ends the scan: the limit then
# counts as not given on the command line.
_fm_codex_args_doc_limit() {  # <ps args>
  local -a words
  local i=1 n word value limit=
  set -f
  # shellcheck disable=SC2206  # Splitting on whitespace is the point.
  words=($1)
  set +f
  n=${#words[@]}
  while [ "$i" -lt "$n" ]; do
    word=${words[$i]}
    case "$word" in
      -c | --config)
        i=$((i + 1))
        [ "$i" -lt "$n" ] || break
        value=${words[$i]}
        case "$value" in
          project_doc_max_bytes=*[!0-9]* | project_doc_max_bytes=) ;;
          project_doc_max_bytes=*) limit=${value#*=} ;;
          'notify=['*)
            # The notify command holds spaces; its value ends at the first word closing the JSON array.
            while [ "$i" -lt "$n" ]; do
              case "${words[$i]}" in *'\"]') ;; *'"]') break ;; esac
              i=$((i + 1))
            done
            [ "$i" -lt "$n" ] || break
            ;;
        esac
        ;;
      -c=project_doc_max_bytes=*[!0-9]* | --config=project_doc_max_bytes=*[!0-9]* | -c=project_doc_max_bytes= | --config=project_doc_max_bytes=) ;;
      -c=project_doc_max_bytes=* | --config=project_doc_max_bytes=*) limit=${word#*project_doc_max_bytes=} ;;
      -m | --model | -s | --sandbox | -a | --ask-for-approval | -p | --profile | --disable | --enable)
        i=$((i + 1))
        ;;
      -*) ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  [ -z "$limit" ] || printf '%s\n' "$limit"
}

fm_codex_configured_doc_limit() {  # <dir>
  # shellcheck disable=SC2016  # Single quotes are deliberate: ${...} belongs to the Node snippet.
  node -e '
const { spawn } = require("child_process");
const [dir, seconds] = process.argv.slice(1);
const codex = spawn("codex", ["app-server", "--stdio"], { cwd: dir, stdio: ["pipe", "pipe", "ignore"] });
const finish = () => { codex.stdin.destroy(); codex.kill(); process.exit(0); };
setTimeout(finish, Number(seconds) * 1000);
codex.on("error", finish);
codex.on("exit", finish);
codex.stdin.on("error", () => {});
const send = (message) => codex.stdin.write(JSON.stringify(message) + "\n");
require("readline").createInterface({ input: codex.stdout }).on("line", (line) => {
  let message;
  try { message = JSON.parse(line); } catch { return; }
  if (message.id === 1) {
    send({ method: "initialized" });
    send({ id: 2, method: "config/read", params: { cwd: dir, includeLayers: false } });
  } else if (message.id === 2) {
    const limit = message.result?.config?.project_doc_max_bytes;
    if (Number.isSafeInteger(limit)) require("fs").writeSync(1, `${limit}\n`);
    finish();
  }
});
send({ id: 1, method: "initialize", params: { clientInfo: { name: "firstmate", version: "1" } } });
' "$1" "${FM_CODEX_CONFIG_READ_TIMEOUT:-5}" 2>/dev/null
}

fm_codex_rules_truncation_report() {  # <dir>
  local file="$1/AGENTS.md" size limit needed=$FM_CODEX_PROJECT_DOC_MAX_BYTES
  [ -f "$file" ] || return 0
  size=$(wc -c < "$file" 2>/dev/null | tr -d ' ') || return 0
  # A file inside the default fits unless someone lowered the limit on purpose,
  # so the common small case never pays for a Codex process.
  [ "${size:-0}" -gt "$FM_CODEX_PROJECT_DOC_DEFAULT_BYTES" ] || return 0
  limit=$(fm_codex_launch_doc_limit)
  [ -n "$limit" ] || limit=$(fm_codex_configured_doc_limit "$1")
  [ -n "$limit" ] || limit=$FM_CODEX_PROJECT_DOC_DEFAULT_BYTES
  [ "$size" -gt "$limit" ] || return 0
  [ "$size" -le "$needed" ] || needed=$size
  printf 'CODEX_RULES_TRUNCATED: Codex loaded only the first %s of %s bytes of %s and dropped the rest without notice; read the rest now, before acting, with: tail -c +%s %q - then set project_doc_max_bytes = %s in %s so later sessions load all of it\n' \
    "$limit" "$size" "$file" "$((limit + 1))" "$file" "$needed" "${CODEX_HOME:-$HOME/.codex}/config.toml"
}
