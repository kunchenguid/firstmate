#!/usr/bin/env bash
# fm-tasks-axi.sh - run tasks-axi against THIS home's backlog from any working directory.
#
# Usage: fm-tasks-axi.sh [<tasks-axi command> [args...]]
#        fm-tasks-axi.sh --help
#
# Every routine firstmate backlog read or mutation goes through this command
# rather than a bare `tasks-axi`; `fm-tasks-axi.sh <command> --help` prints
# tasks-axi's own help. Arguments reach tasks-axi as given, apart from the
# note-replacement safeguards below (`update`/`edit` gains `--archive-body` and
# loses the wrapper-only `--deliberate-shorten`) and one rewrite that keeps
# file arguments meaning what the caller meant: a relative
# value of `--to` or any `--*-file` flag (`--body-file`, `--relation-file`, ...)
# is made absolute against the caller's working directory, because tasks-axi
# starts from the backlog root instead. `--report` stays as given: tasks-axi
# stores it verbatim as a link, which lifecycle transitions record relative to
# that same root.
#
# `show` (including `view`) and `list` decode stored captain-hold reasons
# through bin/fm-hold-reason-lib.sh, which owns the field-only decoding contract.
# Decoded reasons use quoted strings so embedded line breaks remain intact.
#
# Note-replacement safeguards on `update` (and its `edit` alias):
#   - Automatic archiving: whenever `update`/`edit` carries `--body` or
#     `--body-file` (either `--flag value` or `--flag=value`), this wrapper adds
#     `--archive-body` if it is not already present so the superseded note is
#     preserved in `note-archive.md` beside the backlog. No other subcommand
#     changes behaviour.
#   - Shortening guard: before replacing a note, this wrapper reads the task's
#     current note directly from the markdown backlog (`<data>/backlog.md`,
#     matching tasks-axi's markdown storage, never by parsing `show` output) and
#     compares normalized byte lengths (CRLF normalized to LF, trailing blank
#     lines and newlines stripped, whitespace-only counted as 0 bytes). It
#     refuses (exit 2, nothing written) when the replacement is empty while the
#     current note is non-empty, or when the current note is at least 80 bytes
#     and the replacement is strictly under half of it (`new_bytes * 2 <
#     old_bytes`, i.e., under 50%). Rationale: an 80-byte floor (~one full
#     prose line) avoids friction when rewriting short one-line stubs, while
#     < 50% catches a failed-read overwrite (empty read plus a few new lines
#     wiping a multi-line note) without blocking ordinary edits.
#   - Deliberate opt-out: pass `--deliberate-shorten` (wrapper-only flag,
#     stripped before tasks-axi sees it) to allow a deliberate shortening;
#     `--archive-body` is still ensured so the superseded note is archived.
#   - Non-markdown backends (or an unreadable markdown backlog): fails closed
#     (exit 2, nothing written) because the wrapper cannot read the current note
#     directly to verify its length; pass `--deliberate-shorten` to proceed
#     (`--archive-body` is still ensured).
#
# Why it exists: a bare `tasks-axi` resolves the tracked `.tasks.toml` paths
# against its working directory, so from the code root it forks the queue
# whenever the home lives elsewhere; docs/configuration.md ("Backlog backend")
# owns that rationale.
#
# Addressing is bin/fm-backlog-transition-lib.sh's fm_backlog_tasks_axi_addressing,
# the same resolution the lifecycle transitions use: tasks-axi runs from the
# configured data directory's parent, so that home's own `.tasks.toml` (or
# tasks-axi's built-in defaults, which keep the archive beside the backlog)
# supplies the adapter, done_keep, and the archive path; a markdown backlog is
# additionally pinned to `<data>/backlog.md` through TASKS_AXI_FILE. The
# environment carries the pin rather than a trailing --file so the no-command
# dashboard works too. A configured non-markdown adapter is addressed by that
# root alone, so an inherited TASKS_AXI_FILE is cleared for it.
#
# The data directory is FM_DATA_OVERRIDE, else $FM_HOME/data, else the code
# root's data/ (FM_HOME unset keeps the single-home layout unchanged).
#
# Refusals (exit 2, nothing run):
#   - tasks-axi missing from PATH;
#   - a caller-supplied --file, because this command owns the addressing and
#     tasks-axi would silently let the last --file win;
#   - `add` (or its `create` alias) with --start, so neither spelling places a
#     row In flight without the dispatch artifacts bin/fm-spawn.sh creates -
#     the task record, status file, and inbox that go with the row - which such
#     a row would lack, counting as live work nobody is doing that nothing
#     later would notice (`start <id>` stays a documented direct transition);
#   - `update`/`edit` replacing a note with an empty or much shorter note (under
#     50% of a current note of at least 80 bytes) without `--deliberate-shorten`,
#     or targeting a non-markdown backend or unreadable backlog without
#     `--deliberate-shorten`, or supplying invalid/duplicate/unreadable
#     `--body`/`--body-file` arguments;
#   - a data directory that cannot be resolved, or whose backend configuration
#     cannot be read (bin/fm-tasks-axi-lib.sh owns that diagnostic);
#   - a markdown `<data>/backlog.md` that is itself a symlink, because the
#     first write would replace the link with a private copy, exactly the fork
#     this command exists to prevent. Lifecycle transitions refuse the same file.
# Otherwise the exit status is tasks-axi's own, unless decoding a read fails;
# in that case the decoder's nonzero status is returned.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
# shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {
  printf 'fm-tasks-axi: %s\n' "$*" >&2
  exit 2
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
esac

CALLER_DIR=$(pwd)

FM_NOTE_SHORTEN_FLOOR_BYTES=80

absolute_from_caller() {  # <path-value>
  case "$1" in
    ''|-|/*) printf '%s' "$1" ;;
    *) printf '%s/%s' "$CALLER_DIR" "$1" ;;
  esac
}

note_new_byte_length() {  # <inline|file> <value-or-path>
  # shellcheck disable=SC2016 # Perl, not the shell, expands $ARGV and variables.
  LC_ALL=C perl -e '
    use strict;
    use warnings;
    my ($mode, $arg) = @ARGV;
    my $text = "";
    if ($mode eq "file") {
      if ($arg ne "/dev/null") {
        exit 3 unless -f $arg && -r $arg;
        open(my $fh, "<", $arg) or exit 3;
        binmode($fh, ":raw");
        local $/;
        $text = <$fh>;
        $text = "" unless defined $text;
        close($fh);
      }
    } else {
      $text = $arg;
    }
    $text =~ s/\r\n/\n/g;
    $text =~ s/(?:\n[ \t]*)+\z//;
    my $len = ($text =~ /\S/) ? length($text) : 0;
    print "$len\n";
  ' -- "$1" "$2"
}

note_current_markdown_byte_length() {  # <backlog-path> <task-id>
  # shellcheck disable=SC2016 # Perl, not the shell, expands $ARGV and variables.
  LC_ALL=C perl -e '
    use strict;
    use warnings;
    my ($backlog_path, $target_id) = @ARGV;
    exit 3 unless -f $backlog_path && -r $backlog_path;
    open(my $fh, "<", $backlog_path) or exit 3;
    binmode($fh, ":raw");

    my $section = "";
    my $found = 0;
    my @body_lines = ();
    my @pending_blanks = ();

    while (my $line = <$fh>) {
      $line =~ s/\r?\n\z//;

      if ($found) {
        if ($line =~ /\A[ \t]*\z/) {
          push @pending_blanks, "";
          next;
        }
        if (substr($line, 0, 2) eq "  ") {
          if (@pending_blanks) {
            push @body_lines, @pending_blanks;
            @pending_blanks = ();
          }
          push @body_lines, substr($line, 2);
          next;
        }
        last;
      }

      if ($line =~ /\A## (.+?)[ \t]*\z/) {
        my $heading = lc($1);
        if ($heading eq "in flight") {
          $section = "in_flight";
        } elsif ($heading eq "queued") {
          $section = "queued";
        } elsif ($heading eq "done") {
          $section = "done";
        } else {
          $section = "";
        }
        next;
      }

      next if $section eq "";

      my $prefix = ($section eq "done") ? "- [x] " : "- [ ] ";
      if (substr($line, 0, length($prefix)) eq $prefix) {
        my $rest = substr($line, length($prefix));
        my $sep = index($rest, " - ");
        if ($sep > 0 && $sep + 3 < length($rest)) {
          my $id = substr($rest, 0, $sep);
          if ($id eq $target_id) {
            $found = 1;
          }
        }
      }
    }
    close($fh);

    if (!$found) {
      print "not_found\n";
      exit 0;
    }

    my $body = join("\n", @body_lines);
    $body =~ s/(?:\n[ \t]*)+\z//;
    my $len = ($body =~ /\S/) ? length($body) : 0;
    print "found $len\n";
  ' -- "$1" "$2"
}

SUBCOMMAND="${1:-}"
IS_UPDATE=0
case "$SUBCOMMAND" in
  update|edit) IS_UPDATE=1 ;;
esac

ARGS=()
path_value_next=0
arg_index=0
pending_flag=''
update_help=0
update_id=''
has_archive_body=0
deliberate_shorten=0
body_mode=''
body_count=0
body_value=''
cli_backend=''

for arg in "$@"; do
  arg_index=$((arg_index + 1))
  if [ "$arg_index" -eq 1 ] && [ "$IS_UPDATE" = 1 ]; then
    ARGS+=("$arg")
    continue
  fi
  if [ "$path_value_next" = 1 ]; then
    if [ "$IS_UPDATE" = 1 ] && [ "$pending_flag" = --body-file ]; then
      case "$arg" in
        --*)
          fail "--body-file requires a value; pass --body-file=... if the path begins with --"
          ;;
      esac
    fi
    resolved_path=$(absolute_from_caller "$arg")
    ARGS+=("$resolved_path")
    if [ "$IS_UPDATE" = 1 ] && [ "$pending_flag" = --body-file ]; then
      body_value=$resolved_path
    fi
    path_value_next=0
    pending_flag=''
    continue
  fi
  if [ "$IS_UPDATE" = 1 ] && [ -n "$pending_flag" ]; then
    case "$arg" in
      --file|--file=*)
        fail "this command always addresses this home's backlog at $DATA; drop --file, or run tasks-axi directly for another backlog"
        ;;
    esac
    case "$pending_flag" in
      --body)
        case "$arg" in
          --*)
            fail "--body requires a value; pass --body=... if the value begins with --"
            ;;
        esac
        body_value=$arg
        ;;
      --backend)
        cli_backend=$arg
        ;;
    esac
    ARGS+=("$arg")
    pending_flag=''
    continue
  fi
  case "$arg" in
    --file|--file=*)
      fail "this command always addresses this home's backlog at $DATA; drop --file, or run tasks-axi directly for another backlog"
      ;;
    --start)
      case "$SUBCOMMAND" in
        add|create)
          fail "add --start would place a row In flight with no dispatch record; add it Queued and let bin/fm-spawn.sh start it"
          ;;
      esac
      ARGS+=("$arg")
      ;;
    --to|--*-file)
      if [ "$IS_UPDATE" = 1 ] && [ "$arg" = --body-file ]; then
        body_count=$((body_count + 1))
        body_mode='file'
        pending_flag=--body-file
      fi
      ARGS+=("$arg")
      path_value_next=1
      ;;
    --to=*|--*-file=*)
      resolved_path=$(absolute_from_caller "${arg#*=}")
      if [ "$IS_UPDATE" = 1 ] && [ "${arg%%=*}" = --body-file ]; then
        body_count=$((body_count + 1))
        body_mode='file'
        body_value=$resolved_path
      fi
      ARGS+=("${arg%%=*}=$resolved_path")
      ;;
    *)
      if [ "$IS_UPDATE" = 1 ]; then
        case "$arg" in
          -h|--help)
            update_help=1
            ARGS+=("$arg")
            ;;
          --archive-body)
            has_archive_body=1
            ARGS+=("$arg")
            ;;
          --deliberate-shorten)
            deliberate_shorten=1
            ;;
          --body)
            body_count=$((body_count + 1))
            body_mode='inline'
            pending_flag=--body
            ARGS+=("$arg")
            ;;
          --body=*)
            body_count=$((body_count + 1))
            body_mode='inline'
            body_value=${arg#*=}
            ARGS+=("$arg")
            ;;
          --backend)
            pending_flag=--backend
            ARGS+=("$arg")
            ;;
          --backend=*)
            cli_backend=${arg#*=}
            ARGS+=("$arg")
            ;;
          --title|--repo|--kind|--priority|--pr|--report)
            pending_flag=$arg
            ARGS+=("$arg")
            ;;
          -*)
            ARGS+=("$arg")
            ;;
          *)
            if [ -z "$update_id" ]; then
              update_id=$arg
            fi
            ARGS+=("$arg")
            ;;
        esac
      else
        ARGS+=("$arg")
      fi
      ;;
  esac
done

command -v tasks-axi >/dev/null 2>&1 || fail "tasks-axi is not on PATH; run bin/fm-bootstrap.sh for the install command"

FM_BACKLOG_TRANSITION_ERROR=
if ! fm_backlog_tasks_axi_addressing "$DATA"; then
  fail "${FM_BACKLOG_TRANSITION_ERROR:-data directory cannot be resolved: $DATA}"
fi

if [ -n "$FM_BACKLOG_AXI_FILE" ]; then
  if [ -L "$FM_BACKLOG_AXI_FILE" ]; then
    fail "$FM_BACKLOG_AXI_FILE is a symlink; a tasks-axi write would replace it with a regular file and fork the backlog - make it this home's real file"
  fi
  export TASKS_AXI_FILE="$FM_BACKLOG_AXI_FILE"
else
  unset TASKS_AXI_FILE
fi

if [ "$IS_UPDATE" = 1 ] && [ "$update_help" = 0 ] && [ "$body_count" -gt 0 ]; then
  if [ "$body_count" -gt 1 ]; then
    fail "use only one of --body or --body-file"
  fi
  if [ "$pending_flag" = --body ] || [ "$pending_flag" = --body-file ]; then
    fail "$pending_flag requires a value"
  fi
  if [ -z "$update_id" ]; then
    fail "$SUBCOMMAND requires a task id"
  fi
  if [ "$deliberate_shorten" = 0 ]; then
    if ! new_bytes=$(note_new_byte_length "$body_mode" "$body_value"); then
      fail "cannot read --body-file: $body_value"
    fi
    effective_backend=markdown
    if [ -n "$cli_backend" ]; then
      effective_backend=$cli_backend
    elif [ -z "$FM_BACKLOG_AXI_FILE" ]; then
      effective_backend=$(fm_tasks_axi_backend "$FM_BACKLOG_AXI_ROOT" 2>/dev/null || printf 'non-markdown')
    fi
    if [ "$effective_backend" != markdown ]; then
      fail "refusing to replace note for $update_id: cannot verify current note length for non-markdown backend '$effective_backend' (new note is $new_bytes bytes); pass --deliberate-shorten to allow replacement"
    fi
    if [ -z "$FM_BACKLOG_AXI_FILE" ]; then
      fail "refusing to replace note for $update_id: cannot resolve markdown backlog path to verify current note length (new note is $new_bytes bytes); pass --deliberate-shorten to allow replacement"
    fi
    if [ -e "$FM_BACKLOG_AXI_FILE" ]; then
      if ! current_probe=$(note_current_markdown_byte_length "$FM_BACKLOG_AXI_FILE" "$update_id"); then
        fail "refusing to replace note for $update_id: cannot read current note from $FM_BACKLOG_AXI_FILE; pass --deliberate-shorten to bypass shortening check"
      fi
      case "$current_probe" in
        found\ *)
          old_bytes=${current_probe#found }
          if [ "$old_bytes" -gt 0 ] && [ "$new_bytes" -eq 0 ]; then
            fail "refusing to replace note for $update_id: new note (0 bytes) is empty while current note is $old_bytes bytes; pass --deliberate-shorten to allow shortening (old note will still be archived)"
          fi
          if [ "$old_bytes" -ge "$FM_NOTE_SHORTEN_FLOOR_BYTES" ] && [ $((new_bytes * 2)) -lt "$old_bytes" ]; then
            fail "refusing to replace note for $update_id: new note ($new_bytes bytes) is much shorter than current note ($old_bytes bytes; minimum $(( (old_bytes + 1) / 2 )) bytes without opt-out); pass --deliberate-shorten to allow shortening (old note will still be archived)"
          fi
          ;;
      esac
    fi
  fi
  if [ "$has_archive_body" = 0 ]; then
    if [ -n "$pending_flag" ]; then
      ARGS=("${ARGS[0]}" --archive-body "${ARGS[@]:1}")
    else
      ARGS+=(--archive-body)
    fi
  fi
fi

cd "$FM_BACKLOG_AXI_ROOT" || fail "cannot enter the backlog root $FM_BACKLOG_AXI_ROOT"
case "${1:-}" in
  show|view|list)
    set -o pipefail
    tasks-axi ${ARGS[@]+"${ARGS[@]}"} | fm_hold_reason_decode_stream
    exit $?
    ;;
esac
exec tasks-axi ${ARGS[@]+"${ARGS[@]}"}
