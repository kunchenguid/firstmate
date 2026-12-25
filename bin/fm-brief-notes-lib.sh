# shellcheck shell=bash
# Single owner of ship and scout relaunch progress-note placement and archiving.
# Usage: . bin/fm-brief-notes-lib.sh
#
# When bin/fm-control.sh relaunches a ship or scout task, this library places
# the new progress note FIRST in data/<id>/brief.md (before # Task) so a
# prompt-tail truncation can never drop it, and moves every earlier progress
# note byte-for-byte into data/<id>/brief-notes/<stamp>.md with one
# newest-first index at data/<id>/brief-notes/INDEX.md.
#
# Safety invariants:
# - Never rewrites a secondmate charter (callers invoke this only for ship and
#   scout briefs).
# - Archives each prior note via idempotent byte comparison (cmp -s) so a
#   retried relaunch after rollback creates no duplicate archive file.
# - Preserves files without a trailing newline across split and reconstruction.
# - Reads archived files back from disk and proves byte-for-byte reconstruction
#   against the original brief.md (cmp -s) before atomically replacing brief.md.
# - Preserves ## Captain's intent, ## Firstmate spec, Delivery contract, Ship
#   branch, Base branch, # Current ship Firstmate spec, and # Definition of
#   done byte-for-byte as read by every downstream consumer. Before publishing,
#   the composed brief is checked with those consumers' own readers; if the
#   prepended note body would shadow a contract line, heading, fence, or
#   sentinel, the note body is indented by four spaces and re-checked (refusing
#   before the old agent stops if contract equality still fails).
# - Any brief whose older structure is unrecognized prints one warning naming
#   the brief, keeps every original byte untouched, and wraps the newly
#   prepended note in its own markers so later relaunches archive every note
#   this tool wrote.
# - Self-heals legacy briefs holding appended ## Progress note sections on the
#   next relaunch with no separate migration command.
#
# Bash 3.2 compatible.

FM_BRIEF_NOTES_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"

fm_brief_notes_load_heading() {
  if ! declare -F fm_brief_heading_present >/dev/null 2>&1 \
     || ! declare -F fm_brief_task_heading_body >/dev/null 2>&1; then
    # shellcheck source=bin/fm-brief-heading-lib.sh
    . "$FM_BRIEF_NOTES_LIB_DIR/fm-brief-heading-lib.sh"
  fi
}

fm_brief_notes_load_dod() {
  if ! declare -F fm_brief_base_branches >/dev/null 2>&1 \
     || ! declare -F fm_brief_marked_captain_words >/dev/null 2>&1; then
    # shellcheck source=bin/fm-dod-lib.sh
    . "$FM_BRIEF_NOTES_LIB_DIR/fm-dod-lib.sh"
  fi
}

FM_BRIEF_NOTE_START='<!-- fm-progress-note:start -->'
FM_BRIEF_NOTE_END='<!-- fm-progress-note:end -->'
FM_BRIEF_OLDER_START='<!-- fm-older-notes:start -->'
FM_BRIEF_OLDER_END='<!-- fm-older-notes:end -->'

fm_brief_notes_has_sentinel() {  # <file>
  grep -Fqx \
    -e "$FM_BRIEF_NOTE_START" \
    -e "$FM_BRIEF_NOTE_END" \
    -e "$FM_BRIEF_OLDER_START" \
    -e "$FM_BRIEF_OLDER_END" \
    "$1" 2>/dev/null
}

fm_brief_notes_ends_with_newline() {  # <file> -> 0 when empty or last byte is 0x0a
  local last_hex
  [ -s "$1" ] || return 0
  last_hex=$(tail -c 1 "$1" | LC_ALL=C od -An -tx1 | tr -d '[:space:]')
  [ "$last_hex" = 0a ]
}

# Return 0 when the free-text note body contains a sentinel line, a contract
# token, a top-level ATX heading, or an unclosed code fence that must be
# four-space indented so it cannot alter markers or downstream contract reads.
fm_brief_notes_body_needs_indent() {  # <note-body>
  printf '%s\n' "$1" | awk \
    -v s1="$FM_BRIEF_NOTE_START" \
    -v s2="$FM_BRIEF_NOTE_END" \
    -v s3="$FM_BRIEF_OLDER_START" \
    -v s4="$FM_BRIEF_OLDER_END" '
    BEGIN {
      needs = 0
      fenced = 0
      fence_marker = ""
      fence_len = 0
    }
    {
      line = $0
      if (line == s1 || line == s2 || line == s3 || line == s4) {
        needs = 1
        exit
      }
      if (line ~ /^Delivery contract: mode=/ || line ~ /^Ship branch: / || line ~ /^Base branch: /) {
        needs = 1
        exit
      }
      scan = line
      spaces = 0
      while (spaces < 3 && substr(scan, 1, 1) == " ") {
        scan = substr(scan, 2)
        spaces++
      }
      marker = substr(scan, 1, 1)
      marker_len = 0
      if (marker == "`" || marker == "~") {
        while (substr(scan, marker_len + 1, 1) == marker) marker_len++
      }
      is_fence = (marker_len >= 3)
      was_fenced = fenced
      if (is_fence) {
        rest = substr(scan, marker_len + 1)
        if (!fenced) {
          fenced = 1
          fence_marker = marker
          fence_len = marker_len
        } else if (marker == fence_marker && marker_len >= fence_len && rest ~ /^[[:space:]]*$/) {
          fenced = 0
        }
      }
      if (!is_fence && !was_fenced && scan ~ /^#([[:space:]]|$)/) {
        needs = 1
        exit
      }
    }
    END {
      if (needs || fenced) exit 0
      exit 1
    }
  '
}

fm_brief_notes_format_note() {  # <stamp> <inbox-path> <note-body> [indent:0|1]
  local stamp=$1 inbox=$2 body=$3 indent=${4:-0} inbox_q
  case "$inbox" in
    *"'"*) inbox_q=$(printf '%s' "$inbox" | sed "s/'/'\\\\''/g") ;;
    *) inbox_q=$inbox ;;
  esac
  printf '## Progress note (%s)\n' "$stamp"
  printf '\n'
  printf 'This task was relaunched. Continue from here; the local copy and every\n'
  printf 'uncommitted change are exactly as the previous worker left them.\n'
  printf '\n'
  printf 'First, check your instruction inbox: list it with\n'
  printf "\`find '%s' -maxdepth 1 -name '*.msg' 2>/dev/null | sort -V\`, act on\n" "$inbox_q"
  printf 'each message in numeric order, then mv each handled file into\n'
  printf "'%s/handled/'. A steer sent before the relaunch survives there.\n" "$inbox_q"
  printf '\n'
  if [ "$indent" -eq 1 ]; then
    printf '%s\n' "$body" | awk '{ if ($0 == "") print ""; else print "    " $0 }'
  else
    printf '%s\n' "$body"
  fi
}

fm_brief_notes_split_managed() {  # <brief> <work-dir> <trailing-nl:0|1> -> prints managed|unknown
  local brief=$1 work=$2 trailing_nl=$3
  : > "$work/middle.raw"
  : > "$work/fixed.raw"
  : > "$work/notes.manifest"
  awk \
    -v note_start="$FM_BRIEF_NOTE_START" \
    -v note_end="$FM_BRIEF_NOTE_END" \
    -v older_start="$FM_BRIEF_OLDER_START" \
    -v older_end="$FM_BRIEF_OLDER_END" \
    -v trailing_nl="$trailing_nl" \
    -v note_out="$work/note-1.raw" \
    -v middle_out="$work/middle.raw" \
    -v fixed_out="$work/fixed.raw" \
    -v manifest_out="$work/notes.manifest" '
    function is_sentinel(s) {
      return (s == note_start || s == note_end || s == older_start || s == older_end)
    }
    function is_note_heading(s) {
      return (s ~ /^## Progress note \([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z\)$/)
    }
    BEGIN {
      state = 0
      bad = 0
      note_lines = 0
      prev_stamp = ""
      fixed_lines = 0
      has_fixed_prev = 0
      fixed_prev = ""
    }
    {
      line = $0
      if (state == 0) {
        if (line != note_start) { bad = 1; exit }
        state = 1
        next
      }
      if (state == 1) {
        if (line == note_end) {
          if (note_lines == 0 || prev_stamp == "") { bad = 1; exit }
          close(note_out)
          state = 2
          next
        }
        if (is_sentinel(line)) { bad = 1; exit }
        note_lines++
        if (note_lines == 1) {
          if (!is_note_heading(line)) { bad = 1; exit }
          prev_stamp = substr(line, 19, 20)
        }
        print line > note_out
        next
      }
      if (state == 2) {
        if (line == "") {
          print line > middle_out
          next
        }
        if (line == older_start) {
          print line > middle_out
          state = 3
          next
        }
        close(middle_out)
        state = 5
      }
      if (state == 3) {
        if (line == older_end) {
          print line > middle_out
          state = 4
          next
        }
        if (is_sentinel(line)) { bad = 1; exit }
        print line > middle_out
        next
      }
      if (state == 4) {
        if (line == "") {
          print line > middle_out
          next
        }
        close(middle_out)
        state = 5
      }
      if (state == 5) {
        if (has_fixed_prev) print fixed_prev > fixed_out
        fixed_prev = line
        has_fixed_prev = 1
        fixed_lines++
      }
    }
    END {
      if (has_fixed_prev) {
        if (trailing_nl == 1) print fixed_prev > fixed_out
        else printf "%s", fixed_prev > fixed_out
      }
      close(note_out)
      close(middle_out)
      close(fixed_out)
      if (!bad && state == 5 && fixed_lines > 0 && prev_stamp != "") {
        printf "%s\t%s\n", prev_stamp, note_out > manifest_out
        close(manifest_out)
        print "managed"
      } else {
        close(manifest_out)
        print "unknown"
      }
    }
  ' "$brief"
}

fm_brief_notes_split_legacy() {  # <brief> <work-dir> <trailing-nl:0|1> -> prints fresh|legacy|unknown
  local brief=$1 work=$2 trailing_nl=$3 kind
  : > "$work/legacy-prefix.raw"
  : > "$work/notes.manifest"
  kind=$(awk \
    -v work="$work" \
    -v trailing_nl="$trailing_nl" \
    -v prefix_out="$work/legacy-prefix.raw" \
    -v manifest_out="$work/notes.manifest" '
    function is_note_heading(s) {
      return (s ~ /^## Progress note \([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z\)$/)
    }
    BEGIN {
      bad = 0
      note_count = 0
      prev_stamp = ""
      cur_out = ""
      has_note_prev = 0
      note_prev = ""
      fenced = 0
      fence_marker = ""
      fence_len = 0
      prefix_lines = 0
    }
    {
      line = $0
      scan = line
      spaces = 0
      while (spaces < 3 && substr(scan, 1, 1) == " ") {
        scan = substr(scan, 2)
        spaces++
      }
      marker = substr(scan, 1, 1)
      marker_len = 0
      if (marker == "`" || marker == "~") {
        while (substr(scan, marker_len + 1, 1) == marker) marker_len++
      }
      is_fence = (marker_len >= 3)
      was_fenced = fenced
      if (is_fence) {
        rest = substr(scan, marker_len + 1)
        if (!fenced) {
          fenced = 1
          fence_marker = marker
          fence_len = marker_len
        } else if (marker == fence_marker && marker_len >= fence_len && rest ~ /^[[:space:]]*$/) {
          fenced = 0
        }
      }

      if (!is_fence && !was_fenced && is_note_heading(line)) {
        cur_stamp = substr(line, 19, 20)
        if (note_count > 0 && cur_stamp < prev_stamp) {
          bad = 1
          exit
        }
        if (note_count == 0) {
          close(prefix_out)
        } else {
          if (has_note_prev) print note_prev > cur_out
          has_note_prev = 0
          note_prev = ""
          close(cur_out)
        }
        note_count++
        prev_stamp = cur_stamp
        cur_out = work "/note-" note_count ".raw"
        printf "%s\t%s\n", cur_stamp, cur_out > manifest_out
        note_prev = line
        has_note_prev = 1
        next
      }

      if (note_count == 0) {
        print line > prefix_out
        prefix_lines++
      } else {
        if (!is_fence && !was_fenced && line ~ /^# /) {
          bad = 1
          exit
        }
        if (has_note_prev) print note_prev > cur_out
        note_prev = line
        has_note_prev = 1
      }
    }
    END {
      if (note_count > 0 && has_note_prev) {
        if (trailing_nl == 1) print note_prev > cur_out
        else printf "%s", note_prev > cur_out
      }
      close(prefix_out)
      if (cur_out != "") close(cur_out)
      close(manifest_out)
      if (bad) {
        print "unknown"
      } else if (note_count == 0) {
        print "fresh"
      } else if (prefix_lines == 0) {
        print "unknown"
      } else {
        print "legacy"
      }
    }
  ' "$brief")
  case "$kind" in
    fresh)
      cp "$brief" "$work/fixed.raw" || return 1
      ;;
    legacy)
      awk '
        /^[[:space:]]*$/ { blanks[++nb] = $0; next }
        {
          for (i = 1; i <= nb; i++) print blanks[i]
          nb = 0
          print
        }
      ' "$work/legacy-prefix.raw" > "$work/fixed.raw" || return 1
      if [ ! -s "$work/fixed.raw" ]; then
        kind=unknown
      fi
      ;;
  esac
  printf '%s\n' "$kind"
}

fm_brief_notes_base_branches_equal() {  # <left> <right>
  local left=$1 right=$2 left_val right_val left_rc=0 right_rc=0
  if ! grep -q '^Base branch: ' "$left" "$right" 2>/dev/null; then
    return 0
  fi
  fm_brief_notes_load_dod
  left_val=$(fm_brief_base_branches "$left") || left_rc=$?
  right_val=$(fm_brief_base_branches "$right") || right_rc=$?
  [ "$left_rc" -eq "$right_rc" ] && [ "$left_val" = "$right_val" ]
}

# Verify that extracting older notes from <orig> into <fixed> preserved every
# contract read that downstream consumers perform.
fm_brief_notes_contract_preserved() {  # <orig> <fixed>
  local orig=$1 fixed=$2
  local orig_val fixed_val has_sub=0
  fm_brief_notes_load_heading
  if fm_brief_heading_present "$orig" "# Task"; then
    fm_brief_heading_present "$fixed" "# Task" || return 1
    if fm_brief_task_heading_present "$orig" "## Captain's intent"; then
      has_sub=1
      fm_brief_task_heading_present "$fixed" "## Captain's intent" || return 1
      orig_val=$(fm_brief_task_heading_body "$orig" "## Captain's intent")
      fixed_val=$(fm_brief_task_heading_body "$fixed" "## Captain's intent")
      [ "$orig_val" = "$fixed_val" ] || return 1
    fi
    if fm_brief_task_heading_present "$orig" "## Firstmate spec"; then
      has_sub=1
      fm_brief_task_heading_present "$fixed" "## Firstmate spec" || return 1
      orig_val=$(fm_brief_task_heading_body "$orig" "## Firstmate spec")
      fixed_val=$(fm_brief_task_heading_body "$fixed" "## Firstmate spec")
      [ "$orig_val" = "$fixed_val" ] || return 1
    fi
    if [ "$has_sub" -eq 0 ]; then
      fm_brief_notes_load_dod
      orig_val=$(fm_brief_marked_captain_words "$(fm_brief_heading_body "$orig" "# Task")")
      fixed_val=$(fm_brief_marked_captain_words "$(fm_brief_heading_body "$fixed" "# Task")")
      [ "$orig_val" = "$fixed_val" ] || return 1
    fi
  fi
  if fm_brief_heading_present "$orig" "# Current ship Firstmate spec"; then
    fm_brief_heading_present "$fixed" "# Current ship Firstmate spec" || return 1
    orig_val=$(fm_brief_heading_body "$orig" "# Current ship Firstmate spec")
    fixed_val=$(fm_brief_heading_body "$fixed" "# Current ship Firstmate spec")
    [ "$orig_val" = "$fixed_val" ] || return 1
  fi
  if fm_brief_heading_present "$orig" "# Definition of done"; then
    fm_brief_heading_present "$fixed" "# Definition of done" || return 1
  fi
  orig_val=$(sed -n '/^Delivery contract: mode=/p' "$orig" | head -n 1)
  fixed_val=$(sed -n '/^Delivery contract: mode=/p' "$fixed" | head -n 1)
  [ "$orig_val" = "$fixed_val" ] || return 1
  orig_val=$(sed -n '/^Ship branch: /p' "$orig" | head -n 1)
  fixed_val=$(sed -n '/^Ship branch: /p' "$fixed" | head -n 1)
  [ "$orig_val" = "$fixed_val" ] || return 1
  fm_brief_notes_base_branches_equal "$orig" "$fixed" || return 1
  return 0
}

# Verify that prepending the new progress note onto <baseline> to form
# <composed> leaves every downstream consumer's read byte-identical.
fm_brief_notes_composed_contract_matches() {  # <baseline> <composed>
  local base=$1 comp=$2
  local base_present comp_present base_val comp_val
  fm_brief_notes_load_heading

  base_present=0; comp_present=0
  fm_brief_heading_present "$base" "# Task" && base_present=1
  fm_brief_heading_present "$comp" "# Task" && comp_present=1
  [ "$base_present" -eq "$comp_present" ] || return 1
  if [ "$base_present" -eq 1 ]; then
    base_val=$(fm_brief_heading_body "$base" "# Task")
    comp_val=$(fm_brief_heading_body "$comp" "# Task")
    [ "$base_val" = "$comp_val" ] || return 1
  fi

  base_present=0; comp_present=0
  fm_brief_heading_present "$base" "# Current ship Firstmate spec" && base_present=1
  fm_brief_heading_present "$comp" "# Current ship Firstmate spec" && comp_present=1
  [ "$base_present" -eq "$comp_present" ] || return 1
  if [ "$base_present" -eq 1 ]; then
    base_val=$(fm_brief_heading_body "$base" "# Current ship Firstmate spec")
    comp_val=$(fm_brief_heading_body "$comp" "# Current ship Firstmate spec")
    [ "$base_val" = "$comp_val" ] || return 1
  fi

  base_present=0; comp_present=0
  fm_brief_heading_present "$base" "# Definition of done" && base_present=1
  fm_brief_heading_present "$comp" "# Definition of done" && comp_present=1
  [ "$base_present" -eq "$comp_present" ] || return 1
  if [ "$base_present" -eq 1 ]; then
    base_val=$(fm_brief_heading_body "$base" "# Definition of done")
    comp_val=$(fm_brief_heading_body "$comp" "# Definition of done")
    [ "$base_val" = "$comp_val" ] || return 1
  fi

  base_val=$(sed -n '/^Delivery contract: mode=/p' "$base" | head -n 1)
  comp_val=$(sed -n '/^Delivery contract: mode=/p' "$comp" | head -n 1)
  [ "$base_val" = "$comp_val" ] || return 1
  base_val=$(sed -n '/^Ship branch: /p' "$base" | head -n 1)
  comp_val=$(sed -n '/^Ship branch: /p' "$comp" | head -n 1)
  [ "$base_val" = "$comp_val" ] || return 1
  fm_brief_notes_base_branches_equal "$base" "$comp" || return 1
  return 0
}

fm_brief_notes_keep() {  # <notes-dir> <stamp> <src-file> -> prints archived path
  local notes_dir=$1 stamp=$2 src=$3 base n cand tmp
  mkdir -p "$notes_dir" || return 1
  base=$(printf '%s' "$stamp" | tr -d ':')
  n=1
  while :; do
    if [ "$n" -eq 1 ]; then
      cand="$notes_dir/$base.md"
    else
      cand="$notes_dir/$base-$n.md"
    fi
    if [ -e "$cand" ] || [ -L "$cand" ]; then
      if [ -f "$cand" ] && [ ! -L "$cand" ] && cmp -s "$src" "$cand"; then
        printf '%s\n' "$cand"
        return 0
      fi
      n=$((n + 1))
      continue
    fi
    tmp=$(mktemp "$notes_dir/.${base}.tmp.XXXXXX") || return 1
    if cp "$src" "$tmp" && mv -f "$tmp" "$cand"; then
      printf '%s\n' "$cand"
      return 0
    fi
    rm -f "$tmp"
    return 1
  done
}

fm_brief_notes_write_index() {  # <notes-dir> -> 0 indexed, 2 none to index, 1 write error
  local notes_dir=$1 f base stem sort_stamp sort_seq count=0
  local tmp_list tmp_index path stamp first_line
  [ -d "$notes_dir" ] || return 2
  tmp_list=$(mktemp "$notes_dir/.INDEX.list.XXXXXX") || return 1
  for f in "$notes_dir"/*.md; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    base=${f##*/}
    [ "$base" != INDEX.md ] || continue
    stem=${base%.md}
    case "$stem" in
      [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z-[0-9]*)
        sort_stamp=${stem%-*}
        sort_seq=${stem##*-}
        case "$sort_seq" in
          ''|*[!0-9]*) sort_stamp=$stem; sort_seq=0 ;;
        esac
        ;;
      [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z)
        sort_stamp=$stem
        sort_seq=1
        ;;
      *)
        sort_stamp=$stem
        sort_seq=0
        ;;
    esac
    printf '%s\t%09d\t%s\n' "$sort_stamp" "$sort_seq" "$f" >> "$tmp_list"
    count=$((count + 1))
  done
  if [ "$count" -eq 0 ]; then
    rm -f "$tmp_list"
    return 2
  fi
  tmp_index=$(mktemp "$notes_dir/.INDEX.md.tmp.XXXXXX") || {
    rm -f "$tmp_list"
    return 1
  }
  {
    printf '# Older progress notes\n\n'
    printf 'History from earlier relaunches, newest first.\n'
    printf 'Open one only for a named fact.\n\n'
    LC_ALL=C sort -r "$tmp_list" | while IFS=$'\t' read -r _ _ path; do
      [ -n "$path" ] || continue
      first_line=$(sed -n '1p' "$path")
      case "$first_line" in
        '## Progress note ('*')')
          stamp=${first_line#'## Progress note ('}
          stamp=${stamp%')'}
          ;;
        *)
          stamp=${path##*/}
          stamp=${stamp%.md}
          ;;
      esac
      printf -- "- %s: \`%s\`\n" "$stamp" "$path"
    done
  } > "$tmp_index" || {
    rm -f "$tmp_list" "$tmp_index"
    return 1
  }
  rm -f "$tmp_list"
  if ! mv -f "$tmp_index" "$notes_dir/INDEX.md"; then
    rm -f "$tmp_index"
    return 1
  fi
  return 0
}

fm_brief_notes_file_mode() {  # <file>
  case "${OSTYPE-}" in
    darwin*) /usr/bin/stat -f '%Lp' "$1" 2>/dev/null || printf '644\n' ;;
    *) stat -c '%a' "$1" 2>/dev/null || printf '644\n' ;;
  esac
}

fm_brief_notes_render_composed() {  # <out> <note-file> <has-index:0|1> <notes-dir> <tail-file>
  local out=$1 note_file=$2 has_index=$3 notes_dir=$4 tail_file=$5
  {
    printf '%s\n' "$FM_BRIEF_NOTE_START"
    cat "$note_file"
    printf '%s\n' "$FM_BRIEF_NOTE_END"
    if [ "$has_index" -eq 1 ]; then
      printf '\n%s\n' "$FM_BRIEF_OLDER_START"
      printf "Older progress notes (newest first): \`%s/INDEX.md\`\n" "$notes_dir"
      printf 'They are history from earlier relaunches; open one only for a named fact.\n'
      printf '%s\n' "$FM_BRIEF_OLDER_END"
    fi
    printf '\n'
    cat "$tail_file"
  } > "$out"
}

# Record a relaunch progress note for a ship or scout brief.md.
# Places the newest note first, moves earlier notes byte-for-byte into
# <brief-dir>/brief-notes/<stamp>.md with one newest-first INDEX.md link,
# preserves every consumer contract read, and warns while keeping every
# original byte untouched when older note structure is unrecognized.
fm_brief_notes_record() {  # <brief-file> <stamp> <inbox-path> <note-body>
  local brief=$1 stamp=$2 inbox=$3 body=$4
  local brief_dir notes_dir work orig_mode trailing_nl=1 mode has_index=0 idx_rc
  local row_stamp row_src archived_path tmp_brief tail_file indent=0
  [ -f "$brief" ] || return 1
  brief_dir=$(dirname "$brief")
  notes_dir="$brief_dir/brief-notes"
  orig_mode=$(fm_brief_notes_file_mode "$brief")
  work=$(mktemp -d "${TMPDIR:-/tmp}/fm-brief-notes.XXXXXX") || return 1

  if ! cp "$brief" "$work/orig.raw"; then
    rm -rf "$work"
    return 1
  fi
  if ! fm_brief_notes_ends_with_newline "$work/orig.raw"; then
    trailing_nl=0
  fi

  if fm_brief_notes_body_needs_indent "$body"; then
    indent=1
  fi
  if ! fm_brief_notes_format_note "$stamp" "$inbox" "$body" "$indent" > "$work/new-note.raw"; then
    rm -rf "$work"
    return 1
  fi

  if fm_brief_notes_has_sentinel "$work/orig.raw"; then
    mode=$(fm_brief_notes_split_managed "$work/orig.raw" "$work" "$trailing_nl")
  else
    mode=$(fm_brief_notes_split_legacy "$work/orig.raw" "$work" "$trailing_nl")
  fi

  if [ "$mode" = managed ] || [ "$mode" = legacy ]; then
    if ! fm_brief_notes_contract_preserved "$work/orig.raw" "$work/fixed.raw"; then
      mode=unknown
    fi
  fi

  if [ "$mode" = managed ]; then
    {
      printf '%s\n' "$FM_BRIEF_NOTE_START"
      cat "$work/note-1.raw"
      printf '%s\n' "$FM_BRIEF_NOTE_END"
      cat "$work/middle.raw"
      cat "$work/fixed.raw"
    } > "$work/reconstructed-stage.raw" || {
      rm -rf "$work"
      return 1
    }
    if ! cmp -s "$work/reconstructed-stage.raw" "$work/orig.raw"; then
      mode=unknown
    fi
  elif [ "$mode" = legacy ]; then
    {
      cat "$work/legacy-prefix.raw"
      while IFS=$'\t' read -r row_stamp row_src; do
        [ -n "$row_src" ] || continue
        cat "$row_src"
      done < "$work/notes.manifest"
    } > "$work/reconstructed-stage.raw" || {
      rm -rf "$work"
      return 1
    }
    if ! cmp -s "$work/reconstructed-stage.raw" "$work/orig.raw"; then
      mode=unknown
    fi
  fi

  if [ "$mode" = managed ]; then
    : > "$work/archived.paths"
    while IFS=$'\t' read -r row_stamp row_src; do
      [ -n "$row_stamp" ] && [ -n "$row_src" ] || continue
      if ! archived_path=$(fm_brief_notes_keep "$notes_dir" "$row_stamp" "$row_src"); then
        rm -rf "$work"
        return 1
      fi
      printf '%s\n' "$archived_path" >> "$work/archived.paths"
    done < "$work/notes.manifest"
    archived_path=$(sed -n '1p' "$work/archived.paths")
    if [ -z "$archived_path" ] || [ ! -f "$archived_path" ]; then
      rm -rf "$work"
      return 1
    fi
    {
      printf '%s\n' "$FM_BRIEF_NOTE_START"
      cat "$archived_path"
      printf '%s\n' "$FM_BRIEF_NOTE_END"
      cat "$work/middle.raw"
      cat "$work/fixed.raw"
    } > "$work/reconstructed.raw" || {
      rm -rf "$work"
      return 1
    }
    if ! cmp -s "$work/reconstructed.raw" "$work/orig.raw"; then
      rm -rf "$work"
      echo "error: archived note read-back for $brief did not match original bytes" >&2
      return 1
    fi
  elif [ "$mode" = legacy ]; then
    : > "$work/archived.paths"
    while IFS=$'\t' read -r row_stamp row_src; do
      [ -n "$row_stamp" ] && [ -n "$row_src" ] || continue
      if ! archived_path=$(fm_brief_notes_keep "$notes_dir" "$row_stamp" "$row_src"); then
        rm -rf "$work"
        return 1
      fi
      printf '%s\n' "$archived_path" >> "$work/archived.paths"
    done < "$work/notes.manifest"
    {
      cat "$work/legacy-prefix.raw"
      while IFS= read -r archived_path; do
        [ -n "$archived_path" ] || continue
        cat "$archived_path"
      done < "$work/archived.paths"
    } > "$work/reconstructed.raw" || {
      rm -rf "$work"
      return 1
    }
    if ! cmp -s "$work/reconstructed.raw" "$work/orig.raw"; then
      rm -rf "$work"
      echo "error: archived note read-back for $brief did not match original bytes" >&2
      return 1
    fi
  fi

  if [ "$mode" = unknown ]; then
    echo "warning: $brief has unrecognized note structure; older notes were not archived" >&2
    tail_file="$work/orig.raw"
    has_index=0
  else
    tail_file="$work/fixed.raw"
    idx_rc=0
    fm_brief_notes_write_index "$notes_dir" || idx_rc=$?
    case "$idx_rc" in
      0) has_index=1 ;;
      2) has_index=0 ;;
      *)
        rm -rf "$work"
        return 1
        ;;
    esac
  fi

  tmp_brief=$(mktemp "$brief_dir/.brief.md.tmp.XXXXXX") || {
    rm -rf "$work"
    return 1
  }
  if ! fm_brief_notes_render_composed "$tmp_brief" "$work/new-note.raw" "$has_index" "$notes_dir" "$tail_file"; then
    rm -f "$tmp_brief"
    rm -rf "$work"
    return 1
  fi
  if ! fm_brief_notes_composed_contract_matches "$tail_file" "$tmp_brief"; then
    if [ "$indent" -eq 0 ]; then
      indent=1
      if ! fm_brief_notes_format_note "$stamp" "$inbox" "$body" 1 > "$work/new-note.raw" \
         || ! fm_brief_notes_render_composed "$tmp_brief" "$work/new-note.raw" "$has_index" "$notes_dir" "$tail_file"; then
        rm -f "$tmp_brief"
        rm -rf "$work"
        return 1
      fi
    fi
    if ! fm_brief_notes_composed_contract_matches "$tail_file" "$tmp_brief"; then
      rm -f "$tmp_brief"
      rm -rf "$work"
      echo "error: progress note would alter the parsed contract of $brief; refusing before stopping the running agent" >&2
      return 1
    fi
  fi

  if ! cmp -s "$work/orig.raw" "$brief"; then
    rm -f "$tmp_brief"
    rm -rf "$work"
    echo "error: $brief changed while recording the progress note; refusing to overwrite it" >&2
    return 1
  fi
  chmod "$orig_mode" "$tmp_brief" 2>/dev/null || true
  if ! mv -f "$tmp_brief" "$brief"; then
    rm -f "$tmp_brief"
    rm -rf "$work"
    return 1
  fi
  rm -rf "$work"
  return 0
}
