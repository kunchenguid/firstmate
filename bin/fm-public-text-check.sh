#!/usr/bin/env bash
# Public evidence policy and deterministic text check for Firstmate publication.
# Public PR descriptions, comments, review descriptions and Relay replies use
# self-contained factual explanations or verified public URLs as evidence.
# Keep machine-identifying paths and local-only evidence references in private
# task records, not in publication text, even when labeled "Private proof".
# Generic documentation paths (tilde, system paths, bare temporary files, and
# placeholders), repository-relative paths, and web routes remain valid.
# ~ or a <user>/<session> placeholder documents a personal or generic path only.
# A local evidence citation (Firstmate data/ or state/ material, task reports,
# logs) stays refused in any spelling: remove it or replace it with a
# self-contained summary of what it shows, or a verified public URL.
# This check rejects concrete user/session locations and private evidence roots;
# it does not prove a URL is public, inspect attachments, or classify arbitrary
# prose. Authors must verify URL accessibility and inspect remaining text.
# Run before create/edit/post on the exact outgoing text. Relay enforces this
# before transport; GitHub PR readiness checks are later detection, not prevention.
# GitLab and Gerrit receive written pre-publication instructions only, without
# automatic readiness refusal; provider read-back is separate follow-up work.
# no-mistakes and forge CLIs own their generated outbound text: Firstmate cannot
# intercept those publications with this check alone.
# Usage: fm-public-text-check.sh <text-file|->
# Exit 0: no recognized private reference; 1: unsafe/unreadable; 2: usage.
# Diagnostics name only line numbers, never echo sensitive input. No redaction
# or input mutation: retain the original privately and author useful public text.
set -eu
case "${1:-}" in
  --help|-h)
    printf '%s\n' 'Usage: fm-public-text-check.sh <text-file|->' \
      'Check exact outgoing publication text; rejected input is never changed.' \
      'Use verified public URLs or self-contained facts; retain local evidence privately.' \
      'Recognizes concrete user/session locations and private evidence roots, not all secrets.' \
      'Generic tilde, system and temporary-file paths, placeholders and repository paths remain valid.' \
      'Use ~ or a <user>/<session> placeholder only to document a personal or generic path.' \
      'Remove a local evidence citation (Firstmate data/state, task reports, logs), or replace it' \
      'with a self-contained summary of what it shows or a verified public URL.'
    exit 0 ;;
esac
[ "$#" -eq 1 ] || { echo 'error: expected one text file or stdin (-)' >&2; exit 2; }
if [ "$1" != - ]; then
  [ -f "$1" ] && [ -r "$1" ] || { echo 'error: publication text is unreadable' >&2; exit 1; }
  exec < "$1"
fi
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}}" awk '
function decode_host(value,    result, i, pair) {
  result = ""
  for (i = 1; i <= length(value); i++) {
    pair = substr(value, i + 1, 2)
    if (substr(value, i, 1) == "%" && pair ~ /^[0-9a-f][0-9a-f]$/) {
      result = result sprintf("%c", (index("0123456789abcdef", substr(pair, 1, 1)) - 1) * 16 + index("0123456789abcdef", substr(pair, 2, 1)) - 1)
      i += 2
    } else result = result substr(value, i, 1)
  }
  return result
}
function ipv4(value,    count, parts, i, base, digit, number, total, j) {
  sub(/\.$/, "", value)
  count = split(value, parts, ".")
  if (count > 4) return value
  total = 0
  for (i = 1; i <= count; i++) {
    base = 10
    if (parts[i] ~ /^0x/) { base = 16; parts[i] = substr(parts[i], 3) }
    else if (parts[i] ~ /^0[0-9]+$/) base = 8
    if (parts[i] == "") return value
    number = 0
    for (j = 1; j <= length(parts[i]); j++) {
      digit = index("0123456789abcdef", substr(parts[i], j, 1)) - 1
      if (digit < 0 || digit >= base) return value
      number = number * base + digit
    }
    if (number >= (i == count ? 256 ^ (5 - count) : 256)) return value
    total = total * (i == count ? 256 ^ (5 - count) : 256) + number
  }
  return int(total / 16777216) "." int(total / 65536) % 256 "." int(total / 256) % 256 "." total % 256
}
function normalize_path(path,    count, components, result, i, component) {
  count = split(path, components, "/")
  result = ""
  for (i = 1; i <= count; i++) {
    component = components[i]
    if (component == "" || component == ".") continue
    if (component == "..") sub(/\/[^\/]*$/, "", result)
    else result = result "/" component
  }
  return result == "" ? "/" : result
}
function add_component(base, component) {
  if (component == "" || component == ".") return base
  if (component == "..") {
    sub(/\/[^\/]*$/, "", base)
    return base
  }
  return base "/" component
}
function root_prefix(value,    i) {
  for (i = 1; i <= count; i++)
    if (roots[i] != "" && index(roots[i] "/", value) == 1) return 1
  return 0
}
function ends_reference(text, end,    char) {
  char = substr(text, end, 1)
  if (char == "" || char ~ /[\/[:space:]`"\047),;:!?\]}*]/) return 1
  if (char !~ /[._]/) return 0
  while ((char = substr(text, ++end, 1)) ~ /[._]/) {}
  return char == "" || char ~ /[[:space:]`"\047),;:!?\]}*]/
}
BEGIN {
  home = ENVIRON["FM_HOME"]
  split("DATA STATE CONFIG PROJECTS", dirs, " ")
  count = 8
  for (i = 1; i <= count; i++) {
    directory = dirs[(i - 1) % 4 + 1]
    root = i <= 4 ? home "/" tolower(directory) : ENVIRON["FM_" directory "_OVERRIDE"]
    if (root == "") continue
    if (root !~ /^\//) root = ENVIRON["PWD"] "/" root
    roots[i] = tolower(normalize_path(root))
  }
}
{
  text = tolower($0)
  # URL paths are not filesystem paths. Reject explicitly local URL hosts first.
  unsafe = text ~ /file:\/\//
  while (match(text, /(https?:|(^|[[:space:]|])[_*~\047"`([]*|\]\(|[:,={[][[:space:]]*["\047])\/\/([[:alnum:]_.~%!$&\047()*+,;=:-]*@)?(\[[[:alnum:]:.%_-]+\]|[[:alnum:]_.%~-]+)(:[0-9]+)?/)) {
    start = RSTART
    url = substr(text, start, RLENGTH)
    match(url, /(https?:)?\/\//)
    start += RSTART - 1
    url = substr(url, RSTART)
    prefix = substr(text, 1, start - 1)
    wrapper = match(prefix, /(\*+|_+|~+)$/) ? substr(prefix, RSTART, RLENGTH) : ""
    quote = substr(prefix, length(prefix), 1)
    if (wrapper != "" && substr(url, length(url) - length(wrapper) + 1) == wrapper)
      url = substr(url, 1, length(url) - length(wrapper))
    end = start + length(url)
    depth = 0
    if (substr(text, end, 1) ~ /[\/?#]/) {
      for (; end <= length(text); end++) {
        char = substr(text, end, 1)
        if (char ~ /[][[:space:]<>"`|]/ || (quote == "\047" && char == quote)) break
        if (wrapper != "" && substr(text, end, length(wrapper)) == wrapper &&
            (wrapper !~ /^_+$/ || substr(text, end + length(wrapper), 1) !~ /[[:alnum:]]/)) break
        if (char == "(") depth++
        if (char == ")") {
          if (depth == 0 && quote == "(") break
          if (depth > 0) depth--
        }
      }
    }
    if (wrapper != "" && substr(text, end, length(wrapper)) == wrapper)
      end += length(wrapper)
    text = prefix " " substr(text, end)
    sub(/^(https?:)?\/\//, "", url)
    sub(/^.*@/, "", url)
    sub(/[,;!.*_~]+$/, "", url)
    if (url ~ /^\[/) {
      sub(/\].*$/, "]", url)
      host = url
    } else {
      sub(/:.*$/, "", url)
      host = ipv4(tolower(decode_host(url)))
    }
    if (host ~ /^(localhost|(0+|0x0+)(\.(0+|0x0+))*|127\.[0-9.]+|10\.[0-9.]+|169\.254\.[0-9.]+|192\.168\.[0-9.]+|172\.(1[6-9]|2[0-9]|3[01])\.[0-9.]+|[^[:space:]]+\.(local|localhost))\.?$/ ||
        host ~ /^\[((0*:)+(0*|0\.0\.0\.0)|(0*:)*0*1|f[cd][0-9a-f:]+|fe[89ab][0-9a-f:]+)(%[^]]+)?\]$/ ||
        host ~ /^\[(0*:)*ffff:(0\.0\.0\.0|0+:0+|(127\.|10\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)[0-9.]+|0*(7f[0-9a-f][0-9a-f]|a[0-9a-f][0-9a-f]|a9fe|c0a8|ac1[0-9a-f]):[0-9a-f]+)(%[^]]+)?\]$/)
      unsafe = 1
  }
  gsub(/\/+/, "/", text)
  split("", walked)
  remainder = text
  while (match(remainder, /\/[^][<>"\047`|(){}*]+/)) {
    start = RSTART
    path = substr(remainder, start, RLENGTH)
    before = start == 1 ? "" : substr(remainder, start - 1, 1)
    if (before != "" && before ~ /[[:alnum:].\/~-]/) {
      remainder = substr(remainder, start + 1)
      continue
    }
    normalized = normalize_path(path)
    if (normalized != path) text = text " " normalized
    remainder = substr(remainder, start + length(path))
  }
  for (start = 1; start <= length(text); start++) {
    if (substr(text, start, 1) != "/") continue
    before = start == 1 ? "" : substr(text, start - 1, 1)
    if (before != "" && before ~ /[[:alnum:].\/~-]/) continue
    base = ""
    partial = ""
    live = 1
    for (end = start + 1; end <= length(text) + 1; end++) {
      if (live && ends_reference(text, end)) {
        normalized = add_component(base, partial)
        if (normalized == "") normalized = "/"
        for (i = 1; i <= count; i++)
          if (roots[i] != "" && normalized == roots[i]) unsafe = 1
      }
      char = substr(text, end, 1)
      if (char == "") break
      if (char == "/") {
        if (!live && substr(text, end - 1, 1) !~ /[[:alnum:].\/~-]/) {
          # Only a following .. can return a walk past punctuation to a root.
          for (after = end + 1; substr(text, after, 2) == "./"; after += 2) {}
          if (substr(text, after, 2) != ".." || !ends_reference(text, after + 2)) break
        }
        base = add_component(base, partial)
        partial = ""
        # The rest of a walk depends only on its position and base.
        if ((end, base) in walked) break
        walked[end, base] = 1
        live = root_prefix(base "/")
        continue
      }
      if (!live && char ~ /[][[:space:]<>"`|{}]/) break
      partial = partial char
      if (live || partial ~ /^\.\.?$/)
        live = root_prefix(base "/" partial) ||
          (partial ~ /^\.\.?$/ && root_prefix(add_component(base, partial) "/"))
    }
  }
  if (text ~ /(^|[^[:alnum:].-])\/(users|home)\/[^\/[:space:]<>$]+([[:space:][:punct:]]|$)/ ||
      text ~ /(^|[^[:alnum:].-])\/root\// ||
      text ~ /(^|[^[:alnum:].-])\/(private\/)?var\/folders\// ||
      text ~ /(^|[^[:alnum:].-])\/(private\/)?tmp\/claude-[[:alnum:]_-]+([[:space:][:punct:]]|$)/ ||
      text ~ /(^|[^[:alnum:].-])\/[^[:space:]<>]*firstmate\/(data|state)\// ||
      text ~ /(^|[^[:alnum:].-])[a-z]:[\\\/]users[\\\/][^\\\/[:space:]<>$]+([[:space:][:punct:]]|$)/ ||
      text ~ /\\\\[[:alnum:]_.-]+\\/ ||
      text ~ /(^|[^[:alnum:].-])(\.no-mistakes|\.treehouse)\// ||
      text ~ /(^|[^[:alnum:]])(private proof|private evidence|local proof|local evidence)[[:space:]]*:/)
    unsafe = 1
  if (unsafe) {
    printf "error: publication text contains a local or private reference at line %d; retain evidence privately and supply public facts or a verified public URL\n", NR > "/dev/stderr"
    failed = 1
  }
}
END { exit failed ? 1 : 0 }
'
