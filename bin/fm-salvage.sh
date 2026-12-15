#!/usr/bin/env bash
# Snapshot a task's copy so that its unlanded work survives the copy's removal.
#
# Usage:
#   fm-salvage.sh <task-id>
#   fm-salvage.sh --help
#
# salvage reads the task's owner record (state/<id>.meta) for its copy and
# saves, on branch salvage/<id> in the project's repository:
#   - commits not on any remote, which the branch keeps reachable;
#   - uncommitted edits, deletions and new files Git does not ignore, as one
#     snapshot commit on top of the copy's head, built through a private index,
#     so no hook runs and the copy's files and index are never written;
#   - a detached copy the same way, the branch starting at its commit.
# Git-ignored files are not saved; the closeout receipt lists them at removal.
# Stashes live in the main clone and are untouched.
#
# "On a remote" follows teardown's landed-work rule: every remote of the copy
# except the one named no-mistakes (the local gate mirror) counts, and a remote
# whose URL is a local path still counts. Each is fetched afresh, with prune,
# into a scratch repository, so the project's own remote-tracking refs are never
# trusted or changed; a commit counts as on a remote only if a branch that fetch
# confirmed reaches it. A remote that cannot be fetched refuses.
#
# The branch is exported as a bundle of what no remote holds, to
# data/salvage/<id>/, and copied over ssh to the host named on the first line of
# config/salvage-host, under firstmate-salvage/<project>/ in that account's home.
# The upload is stored under a temporary name. The local bundle is staged in
# the same directory. The temporary upload replaces the published file only
# after its SHA-256 matches; the staged file then replaces the local bundle and
# the receipt is written last. A failure before that published rename removes
# the temporary upload and the stage, and leaves the previous bundle, second
# copy and receipt unchanged. If the local rename after that published rename
# fails, the second copy is newer than the receipt, the stage is removed, the
# local bundle is left as it was, and the next run repairs it.
# No host is chosen when none is configured: a copy with work to save refuses
# before anything is written.
# The bundle is then fetched into a scratch repository, every object it should
# carry must be among the objects its own pack holds (a thin delta's base that
# indexing borrows does not count), the second copy's SHA-256 must match the
# first, and last
# the copy's files must match the fetched tree exactly.
#
# Refusals, each before or without touching the copy: an unreadable owner
# record or copy, a remote that cannot be fetched, a pool slot another task
# claims, a pending merge, rebase, cherry-pick, revert or bisect, a file over
# 50 MB, a staged or changed one included, a snapshot over 500 MB, a copy
# with a submodule or an untracked folder that is its own repository, checked
# again after the fetches (salvage does not handle those, and nothing is
# written or removed), an index that holds a change the worktree does not, no configured
# host, an existing salvage/<id> holding other content, and any failed check.
# A refusal after the branch exists leaves the branch, because it only keeps commits.
# A copy that is clean and whose head is on a remote needs nothing: the receipt
# says so and no host is contacted.
#
# Success writes data/salvage/<id>/receipt, ending in result=verified, with the
# branch, commit, tree, bundle, checksum and second-copy location. A repeat run
# on an unchanged copy reuses its own branch. Tests alone may lower the size
# limits, with FM_TEST_SEAM=1 and FM_SALVAGE_MAX_FILE_BYTES or
# FM_SALVAGE_MAX_TOTAL_BYTES; each changed or staged path counts once. With
# FM_TEST_SEAM=1, FM_SALVAGE_TEST_PACK_EXCLUDE=<tree> rebuilds the bundle's
# pack without that tree's objects, so tests can prove the missing-objects
# check.
#
# Exit 0: verified. 1: refused. 2: usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

usage() { sed -n '/^# Usage:/,/^#$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }
refuse() { echo "REFUSED: $*" >&2; exit 1; }

valid_id() { case "$1" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac; }

sha256_of() {  # <file>
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

MAX_FILE=52428800
MAX_TOTAL=524288000
if [ "${FM_TEST_SEAM:-}" = 1 ]; then
  case "${FM_SALVAGE_MAX_FILE_BYTES:-}" in ''|*[!0-9]*) ;; *) MAX_FILE=$FM_SALVAGE_MAX_FILE_BYTES ;; esac
  case "${FM_SALVAGE_MAX_TOTAL_BYTES:-}" in ''|*[!0-9]*) ;; *) MAX_TOTAL=$FM_SALVAGE_MAX_TOTAL_BYTES ;; esac
fi

case "${1:-}" in
  --help|-h) sed -n '2,/^set -u/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'; exit 0 ;;
esac
if [ "$#" -ne 1 ] || ! valid_id "$1"; then usage; fi
ID=$1
META="$STATE/$ID.meta"
BRANCH="salvage/$ID"
REF="refs/heads/$BRANCH"

[ -f "$META" ] || refuse "$ID has no owner record"
worktree=$(fm_meta_get "$META" worktree)
project=$(fm_meta_get "$META" project)
[ -n "$worktree" ] && [ -d "$worktree" ] || refuse "$ID's copy ${worktree:-(unrecorded)} does not exist"
top=$(git -C "$worktree" rev-parse --show-toplevel 2>/dev/null) || refuse "$worktree is not a Git copy"
[ "$(cd "$top" && pwd -P)" = "$(cd "$worktree" && pwd -P)" ] || refuse "$worktree is not the top of a Git copy"

if [ -n "$project" ] && fm_treehouse_pool_slot "$project" "$worktree"; then
  fm_treehouse_slot_owner_state "$worktree" "$ID"
  case "$FM_TREEHOUSE_SLOT_OWNER" in
    mine|absent) ;;
    *) refuse "$worktree is a pool slot claimed by ${FM_TREEHOUSE_SLOT_OWNER_ID:-an unreadable claim}" ;;
  esac
fi

g() { GIT_OPTIONAL_LOCKS=0 git -C "$worktree" "$@"; }

for op in MERGE_HEAD rebase-merge rebase-apply CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do
  path=$(g rev-parse --path-format=absolute --git-path "$op") || refuse "the copy's Git folder cannot be read"
  [ ! -e "$path" ] || refuse "the copy has a pending operation ($op)"
done
head=$(g rev-parse --verify -q HEAD) || refuse "the copy has no commit"
orig_branch=$(g symbolic-ref --quiet --short HEAD 2>/dev/null || echo detached)
common=$(g rev-parse --path-format=absolute --git-common-dir) || refuse "the copy's Git folder cannot be read"

refuse_submodules() {
  local entries untracked entry embedded=0
  entries=$(fm_run_timed 120 env GIT_OPTIONAL_LOCKS=0 git -C "$worktree" ls-files --stage) \
    || refuse "the copy's index could not be listed"
  if printf '%s\n' "$entries" | awk '$1 == "160000" { found = 1; exit } END { exit found ? 0 : 1 }'; then
    refuse "salvage does not handle copies with submodules; nothing was written or removed"
  fi
  entries=$(fm_run_timed 120 env GIT_OPTIONAL_LOCKS=0 git -C "$worktree" ls-tree -r HEAD) \
    || refuse "the copy's tree could not be listed"
  if printf '%s\n' "$entries" | awk '$1 == "160000" { found = 1; exit } END { exit found ? 0 : 1 }'; then
    refuse "salvage does not handle copies with submodules; nothing was written or removed"
  fi
  if [ -e "$worktree/.gitmodules" ]; then
    refuse "salvage does not handle copies with submodules; nothing was written or removed"
  fi
  # Git lists an untracked folder that is its own repository as one entry
  # ending in "/"; git add would record it as a submodule.
  untracked=$(mktemp "${TMPDIR:-/tmp}/fm-salvage.$$.XXXXXX") || refuse "no scratch file"
  fm_run_timed 120 env GIT_OPTIONAL_LOCKS=0 git -C "$worktree" ls-files -z -o --exclude-standard > "$untracked" \
    || { rm -f "$untracked"; refuse "the copy's untracked files could not be listed"; }
  while IFS= read -r -d '' entry; do
    case "$entry" in
      */) embedded=1; break ;;
    esac
  done < "$untracked"
  rm -f "$untracked"
  [ "$embedded" -eq 0 ] || refuse "salvage does not handle copies with submodules; nothing was written or removed"
}
refuse_submodules

# Sizes come from the files themselves, before Git stores any of them.
total=0
list=$(mktemp "${TMPDIR:-/tmp}/fm-salvage.$$.XXXXXX") || refuse "no scratch file"
WORK=
trap 'rm -f "$list"; [ -z "$WORK" ] || rm -rf "$WORK"' EXIT
fm_run_timed 120 env GIT_OPTIONAL_LOCKS=0 git -C "$worktree" ls-files -z -m -o --exclude-standard > "$list" 2>/dev/null \
  || refuse "the copy's changed files could not be listed"
fm_run_timed 120 env GIT_OPTIONAL_LOCKS=0 git -C "$worktree" diff --cached --name-only -z HEAD >> "$list" 2>/dev/null \
  || refuse "the copy's staged files could not be listed"
while IFS= read -r -d '' name; do
  file="$worktree/$name"
  [ -f "$file" ] && [ ! -L "$file" ] || continue
  size=$(wc -c < "$file" | tr -d ' ')
  [ "$size" -le "$MAX_FILE" ] || refuse "$name is $size bytes, over the $MAX_FILE-byte file limit"
  total=$((total + size))
  [ "$total" -le "$MAX_TOTAL" ] || refuse "the snapshot is over the $MAX_TOTAL-byte limit"
done < <(LC_ALL=C sort -zu "$list")

mark_uncommitted() {
  uncommitted=0
  fm_run_timed 120 env GIT_OPTIONAL_LOCKS=0 git -C "$worktree" -c diff.autoRefreshIndex=false diff --quiet HEAD
  case $? in
    0) ;;
    1) uncommitted=1 ;;
    *) refuse "the copy's changes could not be listed" ;;
  esac
  if [ "$uncommitted" -eq 0 ]; then
    extras=$(fm_run_timed 120 env GIT_OPTIONAL_LOCKS=0 git -C "$worktree" ls-files -o --exclude-standard) \
      || refuse "the copy's changed files could not be listed"
    [ -z "$extras" ] || uncommitted=1
  fi
}
refuse_unsaved() {  # [fail-fn]
  local fail=${1:-refuse} wt_rc cached_rc staged
  fm_run_timed 120 env GIT_OPTIONAL_LOCKS=0 git -C "$worktree" -c diff.autoRefreshIndex=false diff --quiet HEAD
  wt_rc=$?
  case $wt_rc in
    0|1) ;;
    *) "$fail" "the copy's changes could not be listed" ;;
  esac
  if [ "$wt_rc" -eq 0 ]; then
    fm_run_timed 120 env GIT_OPTIONAL_LOCKS=0 git -C "$worktree" -c diff.autoRefreshIndex=false diff --cached --quiet
    cached_rc=$?
    case $cached_rc in
      0) ;;
      1)
        staged=$(fm_run_timed 120 env GIT_OPTIONAL_LOCKS=0 git -C "$worktree" -c diff.autoRefreshIndex=false diff --cached --name-only) \
          || "$fail" "the copy's changes could not be listed"
        staged=${staged%%$'\n'*}
        "$fail" "${staged:-the index} is staged but the worktree matches HEAD, so it would not be saved"
        ;;
      *) "$fail" "the copy's changes could not be listed" ;;
    esac
  fi
}
require_host() {
  host=$(head -n 1 "$CONFIG/salvage-host" 2>/dev/null | tr -d '[:space:]')
  [ -n "$host" ] || refuse "no second-copy host is configured; write an ssh destination on the first line of config/salvage-host"
  case "$host" in -*|*[!A-Za-z0-9._@-]*) refuse "config/salvage-host names an unusable ssh destination" ;; esac
}
mark_uncommitted
if [ "$uncommitted" -eq 1 ]; then
  require_host
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-salvage.$$.XXXXXX") || refuse "no scratch folder"

# A scratch repository that borrows the project's objects holds the only
# remote-tracking refs salvage trusts, each fetched afresh with prune.
scratch="$WORK/scratch"
git init -q "$scratch" || refuse "no scratch repository"
printf '%s/objects\n' "$common" > "$scratch/.git/objects/info/alternates"
remotes=$(g remote) || refuse "the copy's remotes could not be listed"
for r in $remotes; do
  [ "$r" != no-mistakes ] || continue
  url=$(g remote get-url "$r" 2>/dev/null) || refuse "remote $r could not be refreshed"
  fm_run_timed 60 env GIT_TERMINAL_PROMPT=0 git -C "$scratch" fetch --quiet --prune --no-tags --no-recurse-submodules \
    "$url" "+refs/heads/*:refs/remotes/$r/*" </dev/null >/dev/null 2>&1 || refuse "remote $r could not be refreshed"
done
sg() { git -C "$scratch" "$@"; }
unpushed=$(sg rev-list --count "$head" --not --remotes) || refuse "the copy's unpushed commits could not be counted"
head_tree=$(g rev-parse "HEAD^{tree}")
receipt() {  # <fields...>
  {
    printf 'salvage v1 task=%s\n' "$ID"
    printf 'created_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'project=%s\nworktree=%s\nbranch=%s\nhead=%s\ntree=%s\nunpushed=%s\n' \
      "$project" "$worktree" "$orig_branch" "$head" "$tree" "$unpushed"
    printf '%s\n' "$@"
    printf 'ignored=not saved; the closeout receipt lists them\n'
    printf 'result=verified\n'
  } > "$DATA/salvage/$ID/receipt.tmp" || { rm -f "$DATA/salvage/$ID/receipt.tmp"; refuse "the receipt could not be written"; }
  mv -f "$DATA/salvage/$ID/receipt.tmp" "$DATA/salvage/$ID/receipt" || {
    rm -f "$DATA/salvage/$ID/receipt.tmp"
    refuse "the receipt could not be written"
  }
}
# Check again after the fetches, so a repository made meanwhile refuses before
# any write.
refuse_submodules
mark_uncommitted
refuse_unsaved
if [ "$uncommitted" -eq 0 ] && [ "$unpushed" -eq 0 ]; then
  tree=$head_tree
  mkdir -p "$DATA/salvage/$ID" || refuse "cannot create $DATA/salvage/$ID"
  receipt salvage_branch=none salvage_commit=none snapshot=none bundle=none sha256=none second_copy=none
  echo "salvage $ID: nothing to save; the copy is clean and its head is on a remote"
  exit 0
fi
require_host

mkdir -p "$DATA/salvage/$ID" || refuse "cannot create $DATA/salvage/$ID"
pname=$(basename "${project:-project}")
idx="$WORK/index"
real_index=$(g rev-parse --path-format=absolute --git-path index)
if [ -f "$real_index" ]; then
  cp "$real_index" "$idx" || refuse "the copy's index could not be read"
else
  GIT_INDEX_FILE=$idx g read-tree HEAD || refuse "the copy's head could not be read"
fi
GIT_INDEX_FILE=$idx fm_run_timed 600 env GIT_OPTIONAL_LOCKS=0 git -C "$worktree" add -A -- . >/dev/null 2>&1 \
  || refuse "the copy's changes could not be staged in a private index"
tree=$(GIT_INDEX_FILE=$idx g write-tree) || refuse "the snapshot tree could not be written"
if [ "$tree" = "$head_tree" ] && [ "$unpushed" -eq 0 ]; then
  refuse_unsaved
  receipt salvage_branch=none salvage_commit=none snapshot=none bundle=none sha256=none second_copy=none
  echo "salvage $ID: nothing to save; the copy is clean and its head is on a remote"
  exit 0
fi
case "$pname" in ''|.*|*[!A-Za-z0-9._-]*) pname=project ;; esac

# The branch: reuse our own from an earlier run, never move one with other content.
snapshot=none
if existing=$(g rev-parse -q --verify "$REF"); then
  if [ "$tree" = "$head_tree" ]; then
    [ "$existing" = "$head" ] || refuse "$BRANCH already exists at other content"
  else
    [ "$(g rev-parse "$existing^{tree}")" = "$tree" ] && [ "$(g rev-parse -q --verify "$existing^1")" = "$head" ] \
      || refuse "$BRANCH already exists at other content"
    snapshot=$existing
  fi
  commit=$existing
else
  commit=$head
  if [ "$tree" != "$head_tree" ]; then
    commit=$(GIT_AUTHOR_NAME="Firstmate salvage" GIT_AUTHOR_EMAIL=firstmate-salvage@localhost \
      GIT_COMMITTER_NAME="Firstmate salvage" GIT_COMMITTER_EMAIL=firstmate-salvage@localhost \
      g commit-tree --no-gpg-sign "$tree" -p "$head" -m "salvage: snapshot of task $ID") \
      || refuse "the snapshot commit could not be written"
    snapshot=$commit
  fi
  g update-ref -m "fm-salvage $ID" "$REF" "$commit" "" || refuse "$BRANCH could not be created"
fi

bundle="$DATA/salvage/$ID/$ID-${commit:0:12}.bundle"
sg update-ref "$REF" "$commit" || refuse "the bundle could not be created"
fm_run_timed 600 git -C "$scratch" bundle create -q "$WORK/b" "$REF" --not --remotes >/dev/null 2>&1 \
  || refuse "the bundle could not be created"
if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_SALVAGE_TEST_PACK_EXCLUDE:-}" ]; then
  # Fault injection: rebuild the bundle's pack without one tree's objects, so
  # the bundle lacks an object it owes while the ref checks still pass.
  bhead=$(LC_ALL=C awk '{ print } /^$/ { exit }' "$WORK/b")
  { printf '%s\n' "$commit" "^$FM_SALVAGE_TEST_PACK_EXCLUDE"
    printf '%s\n' "$bhead" | sed -n 's/^-\([0-9a-f]*\).*/^\1/p'
  } | sg pack-objects --revs --thin --stdout -q > "$WORK/thin.pack" || refuse "the test pack could not be built"
  { printf '%s\n\n' "$bhead"; cat "$WORK/thin.pack"; } > "$WORK/b"
fi
bsize=$(wc -c < "$WORK/b" | tr -d ' ')
[ "$bsize" -le "$MAX_TOTAL" ] || refuse "the bundle is $bsize bytes, over the $MAX_TOTAL-byte limit"

# Restore check: fetch into the scratch repository, which holds the history the
# remotes already hold. That repository sees the project's objects too, so the
# bundle's own pack is indexed again in a second repository, its thin deltas
# resolved from those bases, and must hold every object the bundle owes.
git -C "$scratch" bundle verify -q "$WORK/b" >/dev/null 2>&1 || refuse "the bundle does not verify"
git -C "$scratch" fetch -q "$WORK/b" "$REF:refs/heads/r" 2>/dev/null || refuse "the bundle could not be fetched"
[ "$(git -C "$scratch" rev-parse refs/heads/r)" = "$commit" ] || refuse "the bundle holds another commit"
header=$(LC_ALL=C awk '{ n += length($0) + 1 } /^$/ { print n; exit }' "$WORK/b")
case "$header" in ''|*[!0-9]*) refuse "the bundle header could not be read" ;; esac
tail -c +"$((header + 1))" "$WORK/b" > "$WORK/p.pack" || refuse "the bundle pack could not be read"
# The pack header (bytes 9-12, big-endian) counts the objects the bundle
# carried; --fix-thin appends its borrowed bases after them, so only that many
# entries, by offset, count as carried.
read -r c1 c2 c3 c4 < <(od -An -tu1 -j8 -N4 "$WORK/p.pack")
case "$c1$c2$c3$c4" in ''|*[!0-9]*) refuse "the bundle pack header could not be read" ;; esac
carried=$(( (c1 << 24) + (c2 << 16) + (c3 << 8) + c4 ))
[ "$carried" -gt 0 ] || refuse "the bundle is missing objects"
git init -q "$WORK/alone" || refuse "no scratch repository"
printf '%s/.git/objects\n%s/objects\n' "$scratch" "$common" > "$WORK/alone/.git/objects/info/alternates"
phash=$(git -C "$WORK/alone" index-pack --fix-thin --stdin < "$WORK/p.pack" 2>/dev/null | awk '{print $NF}')
[ -n "$phash" ] && [ -f "$WORK/alone/.git/objects/pack/pack-$phash.idx" ] || refuse "the bundle pack does not index"
git show-index < "$WORK/alone/.git/objects/pack/pack-$phash.idx" | LC_ALL=C sort -n -k1,1 \
  | awk -v n="$carried" 'NR <= n { print $2 }' | LC_ALL=C sort > "$WORK/have"
sg rev-list --objects "$commit" --not --remotes | cut -d' ' -f1 | LC_ALL=C sort > "$WORK/need"
[ -s "$WORK/need" ] && [ -z "$(LC_ALL=C comm -23 "$WORK/need" "$WORK/have")" ] || refuse "the bundle is missing objects"

sum=$(sha256_of "$WORK/b") || refuse "the bundle checksum could not be read"
rdir="firstmate-salvage/$pname"
rpath="$rdir/${bundle##*/}"
rtmp="$rpath.tmp"
stage="$bundle.stage"
drop_unpublished() {
  rm -f "$stage"
  fm_run_timed 60 ssh -o BatchMode=yes -o ConnectTimeout=20 "$host" \
    "rm -f '$rtmp'" </dev/null >/dev/null 2>&1 || true
  refuse "$1"
}
cp -f "$WORK/b" "$stage" || { rm -f "$stage"; refuse "the bundle could not be stored"; }
fm_run_timed 900 ssh -o BatchMode=yes -o ConnectTimeout=20 "$host" \
  "mkdir -p '$rdir' && cat > '$rtmp'" < "$WORK/b" >/dev/null 2>&1 \
  || drop_unpublished "the second copy could not be written to $host"
rsum=$(fm_run_timed 120 ssh -o BatchMode=yes -o ConnectTimeout=20 "$host" \
  "if command -v sha256sum >/dev/null 2>&1; then sha256sum '$rtmp'; else shasum -a 256 '$rtmp'; fi" </dev/null 2>/dev/null \
  | awk '{print $1}')
if [ "$rsum" != "$sum" ]; then
  drop_unpublished "the second copy's checksum on $host does not match the first"
fi

# Last, the copy's files as they are now must match the restored tree, so a copy
# that changed while salvage ran is refused rather than half saved.
check="$WORK/check-index"
GIT_INDEX_FILE=$check g read-tree "$(git -C "$scratch" rev-parse 'refs/heads/r^{tree}')" \
  || drop_unpublished "the restored tree could not be read"
GIT_INDEX_FILE=$check g update-index -q --refresh >/dev/null 2>&1 || true
GIT_INDEX_FILE=$check g diff-files --quiet \
  || drop_unpublished "the copy's files differ from the restored tree"
[ -z "$(GIT_INDEX_FILE=$check g ls-files -o --exclude-standard)" ] \
  || drop_unpublished "the copy has files the restored tree lacks"
refuse_unsaved drop_unpublished

fm_run_timed 60 ssh -o BatchMode=yes -o ConnectTimeout=20 "$host" \
  "mv -f '$rtmp' '$rpath'" </dev/null >/dev/null 2>&1 \
  || drop_unpublished "the second copy could not be written to $host"
mv -f "$stage" "$bundle" || {
  rm -f "$stage"
  refuse "the second copy on $host is newer than the receipt; the local bundle was left unchanged and the next run repairs it"
}
receipt "salvage_branch=$BRANCH" "salvage_commit=$commit" "snapshot=$snapshot" \
  "bundle=$bundle" "sha256=$sum" "second_copy=$host:$rpath"
echo "salvage $ID: saved on $BRANCH, bundle verified here and on $host"
