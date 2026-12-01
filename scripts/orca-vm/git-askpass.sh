#!/bin/sh
# GIT_ASKPASS helper copied into the VM for one clone or fetch. It answers the
# username and returns the token from GH_TOKEN, so the token never enters a URL.
case "${1-}" in
  *[Uu]sername*) printf '%s\n' 'x-access-token' ;;
  *) printf '%s\n' "${GH_TOKEN-}" ;;
esac
