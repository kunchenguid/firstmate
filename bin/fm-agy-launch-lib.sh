#!/usr/bin/env bash
# Antigravity startup proof for a canonical --prompt-interactive launch.

fm_agy_launch_log_started() {  # <private log for this launch>
  local log=$1
  [ -n "$log" ] && [ -f "$log" ] && [ ! -L "$log" ] && [ -s "$log" ] || return 1
  # A model request alone may be background work. Require the CLI's user
  # submission first, and reject an exited CLI even if it did start a turn.
  LC_ALL=C awk '
    /^I[0-9][0-9][0-9][0-9] / {
      if ($0 ~ / server\.go:[0-9]+\] Sending user message to conversation [[:xdigit:]-]+ \(items=[1-9][0-9]*, media=[0-9]+\)$/)
        submitted = 1
      if (submitted && $0 ~ / http_helpers\.go:[0-9]+\] URL: https:\/\/[^[:space:]]+:streamGenerateContent([?[:space:]]|$)/)
        requested = 1
      if ($0 ~ / common\.go:[0-9]+\] CLI program exited,/)
        exited = 1
    }
    END { exit !(requested && !exited) }
  ' "$log"
}
