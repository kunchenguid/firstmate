#!/usr/bin/env bash
# fm-review-file-lib.sh - the exact-head non-author review a merge needs.
#
# No merge lands without a review, saved before the merge, of the exact head
# the merge lands, by a reviewer whose model and seat both differ from the
# author's. bin/fm-pr-merge.sh, bin/fm-merge-local.sh, and bin/fm-self-land.sh
# call fm_review_file_check before any merge write and refuse when it fails.
# There is no waiver flag.
#
# Callers source bin/fm-pr-lib.sh first and set FM_HOME.
#
# The author is read from the task record (state/<task-id>.meta) of the merge:
#   author tool   its harness= line
#   author model  its model= line; "default", "-", or no line means the record
#                 does not name the model
#   author seat   "<harness>:<account>", where <account> is its account= line,
#                 or "default" when the record has none
# A record with no harness= line refuses, because the author cannot be named.
#
# The review file is the only proof. There is one per merge target and head,
# in this home:
#   data/review-file/<provider>/<host>/<path>/<number>/<head>.review
#     for a pull or merge request; GitHub, GitLab, and Forgejo paths use
#     lowercase identity, as the merge review receipts do
#   data/review-file/local/<task-id>/<head>.review
#     for a local-only landing through bin/fm-merge-local.sh
# The reviewer writes it as key=value lines. Blank lines and lines that start
# with # are ignored, a key named twice is an error, and unknown keys are
# ignored. Leading and trailing spaces are trimmed from each value. Every
# key below is required and holds one value that is not empty after trimming:
#   format=fm-review-file-v1
#   target=<canonical pull request URL>, or local:<task-id>
#   head=<the full commit sha that was reviewed>
#   tool=<the reviewer's tool or harness>
#   model=<the reviewer's model>
#   seat=<the reviewer's seat: <harness>:<account>, or <harness>:default>
#   author_tool=<the author's harness>
#   author_model=<the author's model>
#   author_seat=<the author's seat, in the same form>
#   verdict=APPROVE | APPROVE-WITH-NONBLOCKING | BLOCK
# The file proves the rule when its target and head are the merge's, its
# author fields match the task record, its verdict approves, and the
# reviewer's model and seat each differ from the author's, and its seat has
# the <harness>:<account> form with neither part empty. When the task
# record names no author model, the file's author_model is not trusted: the
# reviewer's tool must then differ from the author's harness instead. Tools,
# models, and seats compare without regard to letter case, and a reviewer
# model of "default" proves nothing. A file that is malformed, says BLOCK, or
# fails any of these refuses the merge. An approved two-model merge review
# (bin/fm-merge-review.sh) is a separate requirement and never stands in for
# this file.
#
# Limits. The file is a local record: the check proves it is whole and bound
# to the head, the target, and the author, not who wrote it. Two names for
# one model, such as an alias and a full id, compare as different models.
#
# Functions:
#   fm_review_file_author <meta>
#     Set FM_REVIEW_FILE_AUTHOR_TOOL, FM_REVIEW_FILE_AUTHOR_MODEL (empty when
#     the record does not name it), and FM_REVIEW_FILE_AUTHOR_SEAT. Return 1
#     when the record cannot be read or names no harness.
#   fm_review_file_path <target> <head>
#     Print the review file path for a pull request URL or local:<task-id>.
#   fm_review_file_check <target> <head> <meta>
#     Return 0 when the rule holds, with FM_REVIEW_FILE_PROOF saying what
#     proved it. Return 1 otherwise, with FM_REVIEW_FILE_REFUSAL naming the
#     missing requirement.

FM_REVIEW_FILE_FORMAT=fm-review-file-v1

_fm_rf_lower() {  # <text>
  printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]'
}

# The last value of one key in a task record, as the merge gates read pr=.
_fm_rf_meta_get() {  # <meta> <key>
  sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -n 1
}

fm_review_file_author() {  # <meta>
  local meta=$1 harness model account
  FM_REVIEW_FILE_AUTHOR_TOOL=
  FM_REVIEW_FILE_AUTHOR_MODEL=
  FM_REVIEW_FILE_AUTHOR_SEAT=
  [ -f "$meta" ] && [ -r "$meta" ] || return 1
  harness=$(_fm_rf_meta_get "$meta" harness)
  model=$(_fm_rf_meta_get "$meta" model)
  account=$(_fm_rf_meta_get "$meta" account)
  [ -n "$harness" ] || return 1
  case "$model" in '' | - | default) model= ;; esac
  FM_REVIEW_FILE_AUTHOR_TOOL=$harness
  FM_REVIEW_FILE_AUTHOR_MODEL=$model
  FM_REVIEW_FILE_AUTHOR_SEAT="$harness:${account:-default}"
}

fm_review_file_path() {  # <target> <head>
  local target=$1 head=$2 id
  fm_pr_head_valid "$head" || return 1
  case "$target" in
    local:*)
      id=${target#local:}
      fm_pr_task_id_valid "$id" || return 1
      printf '%s/data/review-file/local/%s/%s.review\n' "$FM_HOME" "$id" "$head"
      ;;
    *)
      (
        local path
        fm_pr_url_parse "$target" || exit 1
        path=$FM_PR_PATH
        case "$FM_PR_PROVIDER" in github | gitlab | forgejo) path=$(_fm_rf_lower "$path") ;; esac
        printf '%s/data/review-file/%s/%s/%s/%s/%s.review\n' \
          "$FM_HOME" "$FM_PR_PROVIDER" "$FM_PR_HOST" "$path" "$FM_PR_NUMBER" "$head"
      )
      ;;
  esac
}

# The canonical form of a target, for comparing a file's target with the
# merge's: a pull request URL as fm_pr_url_parse prints it, lowercased.
_fm_rf_target_key() {  # <target>
  case "$1" in
    local:*) printf '%s' "$1" ;;
    *) ( fm_pr_url_parse "$1" || exit 1; _fm_rf_lower "$FM_PR_URL" ) ;;
  esac
}

# Validate one review file against the merge. Sets _FM_RF_PROBLEM and returns
# 1 when the file does not prove the rule.
_fm_rf_file_ok() {  # <file> <target> <head>
  local file=$1 target=$2 head=$3 line key value seen=' '
  local f_format='' f_target='' f_head='' f_tool='' f_model='' f_seat=''
  local f_author_tool='' f_author_model='' f_author_seat='' f_verdict=''
  local want got
  _FM_RF_PROBLEM=
  if [ -L "$file" ] || [ ! -f "$file" ] || [ ! -r "$file" ]; then
    _FM_RF_PROBLEM="the review file $file is not a readable regular file"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in '' | '#'*) continue ;; esac
    if ! [[ "$line" =~ ^([a-z_]+)=(.+)$ ]]; then
      _FM_RF_PROBLEM="the review file $file has a line that is not key=value"
      return 1
    fi
    key=${BASH_REMATCH[1]}
    value=${BASH_REMATCH[2]}
    case "$value" in
      *[[:cntrl:]]*)
        _FM_RF_PROBLEM="the review file $file has a control character in $key"
        return 1
        ;;
    esac
    value=${value#"${value%%[![:space:]]*}"}
    value=${value%"${value##*[![:space:]]}"}
    case "$key:$value" in
      format: | target: | head: | tool: | model: | seat: | author_tool: | author_model: | author_seat: | verdict:)
        _FM_RF_PROBLEM="the review file $file names an empty $key"
        return 1
        ;;
    esac
    case "$seen" in
      *" $key "*)
        _FM_RF_PROBLEM="the review file $file names $key twice"
        return 1
        ;;
    esac
    seen="$seen$key "
    case "$key" in
      format) f_format=$value ;;
      target) f_target=$value ;;
      head) f_head=$value ;;
      tool) f_tool=$value ;;
      model) f_model=$value ;;
      seat) f_seat=$value ;;
      author_tool) f_author_tool=$value ;;
      author_model) f_author_model=$value ;;
      author_seat) f_author_seat=$value ;;
      verdict) f_verdict=$value ;;
    esac
  done < "$file"
  for key in format target head tool model seat author_tool author_model author_seat verdict; do
    case "$seen" in
      *" $key "*) ;;
      *)
        _FM_RF_PROBLEM="the review file $file names no $key"
        return 1
        ;;
    esac
  done
  [ "$f_format" = "$FM_REVIEW_FILE_FORMAT" ] || {
    _FM_RF_PROBLEM="the review file $file is format \"$f_format\", not $FM_REVIEW_FILE_FORMAT"
    return 1
  }
  want=$(_fm_rf_target_key "$target") || want=
  got=$(_fm_rf_target_key "$f_target") || got=
  [ -n "$want" ] && [ "$got" = "$want" ] || {
    _FM_RF_PROBLEM="the review file $file reviewed target \"$f_target\", not $target"
    return 1
  }
  [ "$f_head" = "$head" ] || {
    _FM_RF_PROBLEM="the review file $file reviewed head \"$f_head\", not the merge's expected head $head"
    return 1
  }
  case "$f_verdict" in
    APPROVE | APPROVE-WITH-NONBLOCKING) ;;
    BLOCK)
      _FM_RF_PROBLEM="the review file $file says BLOCK at head $head"
      return 1
      ;;
    *)
      _FM_RF_PROBLEM="the review file $file has verdict \"$f_verdict\", not APPROVE, APPROVE-WITH-NONBLOCKING, or BLOCK"
      return 1
      ;;
  esac
  [ "$(_fm_rf_lower "$f_author_tool")" = "$(_fm_rf_lower "$FM_REVIEW_FILE_AUTHOR_TOOL")" ] || {
    _FM_RF_PROBLEM="the review file $file names author tool \"$f_author_tool\", but the task record names $FM_REVIEW_FILE_AUTHOR_TOOL"
    return 1
  }
  [ "$(_fm_rf_lower "$f_author_seat")" = "$(_fm_rf_lower "$FM_REVIEW_FILE_AUTHOR_SEAT")" ] || {
    _FM_RF_PROBLEM="the review file $file names author seat \"$f_author_seat\", but the task record names $FM_REVIEW_FILE_AUTHOR_SEAT"
    return 1
  }
  if [ -n "$FM_REVIEW_FILE_AUTHOR_MODEL" ]; then
    [ "$(_fm_rf_lower "$f_author_model")" = "$(_fm_rf_lower "$FM_REVIEW_FILE_AUTHOR_MODEL")" ] || {
      _FM_RF_PROBLEM="the review file $file names author model \"$f_author_model\", but the task record names $FM_REVIEW_FILE_AUTHOR_MODEL"
      return 1
    }
  elif [ "$(_fm_rf_lower "$f_tool")" = "$(_fm_rf_lower "$FM_REVIEW_FILE_AUTHOR_TOOL")" ]; then
    _FM_RF_PROBLEM="the task record names no author model, so a reviewer on another tool than the author's $FM_REVIEW_FILE_AUTHOR_TOOL must review, not $f_tool"
    return 1
  fi
  case "$(_fm_rf_lower "$f_model")" in
    - | default)
      _FM_RF_PROBLEM="the review file $file names no concrete reviewer model, so it cannot prove the reviewer is not the author"
      return 1
      ;;
  esac
  [ -z "$FM_REVIEW_FILE_AUTHOR_MODEL" ] || [ "$(_fm_rf_lower "$f_model")" != "$(_fm_rf_lower "$FM_REVIEW_FILE_AUTHOR_MODEL")" ] || {
    _FM_RF_PROBLEM="the reviewer's model $f_model is the author's model; a non-author model must review"
    return 1
  }
  [[ "$f_seat" =~ ^[A-Za-z0-9._-]+:[^[:space:]](.*[^[:space:]])?$ ]] || {
    _FM_RF_PROBLEM="the review file $file names seat \"$f_seat\", which is not <harness>:<account>"
    return 1
  }
  [ "$(_fm_rf_lower "$f_seat")" != "$(_fm_rf_lower "$FM_REVIEW_FILE_AUTHOR_SEAT")" ] || {
    _FM_RF_PROBLEM="the reviewer's seat $f_seat is the author's seat; a non-author seat must review"
    return 1
  }
  FM_REVIEW_FILE_PROOF="review file $file: $f_verdict at $head by $f_tool/$f_model on seat $f_seat; author $FM_REVIEW_FILE_AUTHOR_TOOL/${FM_REVIEW_FILE_AUTHOR_MODEL:-unnamed model} on seat $FM_REVIEW_FILE_AUTHOR_SEAT"
}

fm_review_file_check() {  # <target> <head> <meta>
  local target=$1 head=$2 meta=$3 file
  FM_REVIEW_FILE_REFUSAL=
  # shellcheck disable=SC2034 # The merge scripts that source this library print it.
  FM_REVIEW_FILE_PROOF=
  if ! fm_pr_head_valid "$head"; then
    FM_REVIEW_FILE_REFUSAL="the merge names no exact full commit head to bind a review to"
    return 1
  fi
  if ! fm_review_file_author "$meta"; then
    FM_REVIEW_FILE_REFUSAL="the task record $meta cannot be read or names no author harness, so a non-author review cannot be proven"
    return 1
  fi
  file=$(fm_review_file_path "$target" "$head") || {
    FM_REVIEW_FILE_REFUSAL="no review file path can be formed for $target at $head"
    return 1
  }
  if [ -e "$file" ] || [ -L "$file" ]; then
    if _fm_rf_file_ok "$file" "$target" "$head"; then
      return 0
    fi
    FM_REVIEW_FILE_REFUSAL=$_FM_RF_PROBLEM
    return 1
  fi
  # shellcheck disable=SC2034 # The merge scripts that source this library print it.
  FM_REVIEW_FILE_REFUSAL="no exact-head non-author review file exists at $file (tool, model, seat, author, head $head, and verdict, saved before the merge)"
  return 1
}
