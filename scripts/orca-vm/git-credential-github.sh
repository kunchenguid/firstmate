#!/bin/sh
# Git credential helper scoped to https://github.com. It answers a `get` request
# with x-access-token and the token from the GH_TOKEN environment variable, and
# only when the request is for protocol=https and host=github.com; any other
# request gets no answer. It holds no secret itself.
action=${1-}
protocol=
host=
while IFS= read -r line; do
  [ -n "$line" ] || break
  case "$line" in
    protocol=*) protocol=${line#protocol=} ;;
    host=*) host=${line#host=} ;;
  esac
done
[ "$action" = get ] || exit 0
[ "$protocol" = https ] || exit 0
[ "$host" = github.com ] || exit 0
[ -n "${GH_TOKEN-}" ] || exit 0
printf 'username=x-access-token\npassword=%s\n' "$GH_TOKEN"
