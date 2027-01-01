#!/usr/bin/env bash
# bin/fm-grok-trust-lib.sh - Grok Build folder-trust and training opt-in
# predicates over one visible-pane capture. Sourced by bin/fm-spawn.sh's Grok
# post-launch gate and by the live guard tests/fm-grok-trust-live-e2e.test.sh,
# so one owner answers "is the complete folder-trust dialog on screen" and "is
# the training opt-in on screen" for the spawn and for the installed binary.
# The dialog verdict reads Grok's busy footer through fm_busy_grok_tail_busy,
# so a caller sources bin/fm-busy-lib.sh first.
#
# Every function takes one plain pane capture as $1 and prints nothing.
# The wording was recorded from Grok Build 1.0.122 on 2027-01-01: the question
# `Do you trust the contents of this directory?` on its own line, a warning
# containing `posing security risks`, and option rows ending in `y`
# (`Yes, proceed`) and `n` (`No, quit`).

# grok_pane_shows_trust_dialog <plain-pane-capture>
# True only for the complete dialog. A launch brief can quote the question and
# both option labels on one line, so the question must sit on a line without
# an option label. A pane showing Grok's busy footer is a running turn, never
# the dialog, even when the brief quotes every dialog line. Rows are compared
# after trailing whitespace is dropped, so a capture that pads rows to the
# pane width still matches.
grok_pane_shows_trust_dialog() {
  if printf '%s\n' "$1" | fm_busy_grok_tail_busy; then
    return 1
  fi
  printf '%s\n' "$1" | awk '
    {
      gsub(/\r/, "")
      sub(/[[:space:]]+$/, "")
      if (index($0, "posing security risks")) risk = 1
      if (index($0, "Do you trust the contents of this directory?") && index($0, "Yes, proceed") == 0) q = 1
      if (index($0, "Yes, proceed")) {
        n = split($0, f, /[[:space:]]+/)
        if (n > 0 && f[n] == "y") yes = 1
      }
      if (index($0, "No, quit")) {
        n = split($0, f, /[[:space:]]+/)
        if (n > 0 && f[n] == "n") no = 1
      }
    }
    END { exit !(q && yes && no && risk) }
  '
}

# grok_pane_shows_training_opt_in <plain-pane-capture>
# Distinctive live strings of the "Help improve Grok" screen. A brief's prose
# can name "Help improve Grok" and "off by default", so those substrings alone
# must not match.
grok_pane_shows_training_opt_in() {
  case "$1" in
    *'[Opt out]'*|*'[Opt in]'*|*'Off by default. Opt-in to allow SpaceXSI to retain coding data'*) return 0 ;;
  esac
  return 1
}
