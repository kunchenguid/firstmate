#!/usr/bin/env bash
# Shared watcher marker identity. Source this library, then call window_key
# with one backend endpoint to obtain its filename suffix.
#
# The derivation is the fork's long-standing one, owned by
# bin/fm-classify-lib.sh (which defines the same function for its own
# consumers): `:` `/` `.` fold to `_`. Live homes hold markers on disk under
# this format, so it does not change here. The donor's SHA-256 `v3.` key
# format (with its documented one-time marker reset in
# docs/configuration.md) is deferred to the part of the upstream sync that
# brings that note; until then this body must stay byte-identical in effect
# to fm-classify-lib.sh's window_key.
window_key() {  # <window>
  local __wk_key
  window_key_into __wk_key "$1"
  printf '%s' "$__wk_key"
}

# window_key_into <out-var> <window>: the same key assigned to <out-var>.
window_key_into() {  # <out-var> <window>
  local __wki_key=${2//:/_}
  __wki_key=${__wki_key//\//_}
  printf -v "$1" '%s' "${__wki_key//./_}"
}
