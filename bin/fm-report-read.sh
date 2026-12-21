#!/usr/bin/env bash
# fm-report-read.sh <path> - print a file a sandboxed worker could write, such as
# its data/<id>/report.md, only when it opens as a regular file of at most 1 MiB
# without following a symlink or blocking on a FIFO; otherwise exit 1.
# One open does the check and the read, so a worker cannot swap a symlink in
# between them.
set -u
[ "$#" -eq 1 ] || { echo "usage: fm-report-read.sh <path>" >&2; exit 2; }
# shellcheck source=/dev/null
. "$(dirname "$0")/fm-task-inbox-lib.sh"
_fm_task_inbox_read "$1" || { echo "refused: $1 is not a regular file of at most $FM_TASK_INBOX_MAX_BYTES bytes, or is a symlink" >&2; exit 1; }
