#!/usr/bin/env bash
# Antigravity CLI (agy) session-open adapter: the RUN tier transport for agy.
#
# Registered in tracked .agents/hooks.json for Antigravity's SessionStart step.
# It is a thin transport around bin/fm-sessionstart-run.sh, which remains the
# single owner of source routing, eligibility, and the digest itself.
#
# Antigravity injects a hook's `injectSteps[].systemMessage.systemMessage`
# straight into model context before the first turn. In a linked crewmate
# worktree without .fm-secondmate-home, fm-sessionstart-run.sh stands down
# silently and this wrapper prints empty JSON ({}).
#
# Every path exits 0 and prints valid JSON.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SOURCE=
while [ $# -gt 0 ]; do
  case "$1" in
    --source)
      SOURCE=${2:-}
      if [ $# -ge 2 ]; then shift 2; else shift; fi
      ;;
    --source=*) SOURCE=${1#--source=}; shift ;;
    *) shift ;;
  esac
done

if [ -z "$SOURCE" ] && [ ! -t 0 ]; then
  PAYLOAD=$(cat 2>/dev/null || true)
  SOURCE=$(printf '%s' "$PAYLOAD" | awk '
    BEGIN { RS = "\"" }
    seen == 2 { print; exit }
    seen == 1 && $0 ~ /^[[:space:]]*:[[:space:]]*$/ { seen = 2; next }
    seen == 1 { seen = 0 }
    $0 == "source" { seen = 1 }
  ')
fi

DIGEST=$("$SCRIPT_DIR/fm-sessionstart-run.sh" --source "${SOURCE:-startup}" </dev/null 2>/dev/null || true)
if [ -z "$DIGEST" ] || ! command -v jq >/dev/null 2>&1; then
  printf '{}\n'
  exit 0
fi

# agy loads only the first 24,000 bytes of a rule file, cut on a line boundary
# (its bundled rules reference states the limit; docs/verification/agy.md records
# the observation). The workspace AGENTS.md is longer, so the lines agy dropped
# are injected beside the digest: every line whose end lies past the limit, no
# earlier line. Counting bytes in the C locale keeps the cut on a line boundary,
# so a multi-byte character is never split. The text reaches jq on stdin because
# a long one overflows a single argument.
AGY_RULE_BYTES=24000
RULES_FILE="$SCRIPT_DIR/../AGENTS.md"
if [ -f "$RULES_FILE" ] && [ "$(LC_ALL=C wc -c <"$RULES_FILE" 2>/dev/null || echo 0)" -gt "$AGY_RULE_BYTES" ]; then
  LC_ALL=C awk -v cap="$AGY_RULE_BYTES" '
    { n += length($0) + 1 }
    n > cap { printf "%s\n", $0 }
  ' "$RULES_FILE" 2>/dev/null |
    jq -Rsc --arg msg "$DIGEST" '
      def step: {systemMessage:{systemMessage:.}};
      {injectSteps: [
        (select(. != "") |
          "AGENTS.md, continued. agy loads only the first 24,000 bytes of a rule file, so the rest of the workspace AGENTS.md follows. It is part of those instructions and carries the same authority.\n\n" + . | step),
        ($msg | step)
      ]}'
else
  jq -cn --arg msg "$DIGEST" '{injectSteps:[{systemMessage:{systemMessage:$msg}}]}'
fi
exit 0
