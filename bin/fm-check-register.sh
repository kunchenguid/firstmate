#!/usr/bin/env bash
# Bind an intentional custom watcher check to its current bytes.
# Usage: fm-check-register.sh <id>
# Registration also normalizes an operator-owned check that no other user can
# write to mode 0700, so a freshly written 0600 check cannot be left armed but
# unregistered (the watcher refuses any check that is not mode 0700 with a
# matching trust record). A source that is group- or world-writable, or not
# owned by the operator, is refused before any copy or chmod, because another
# user could change its bytes and the watcher would then run them. A check
# under a directory another user can write is refused the same way, naming
# that directory; every refusal names the reason on stderr.
# Retire with fm-check-unregister.sh <id>; do not hand-compose an rm.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-check-lib.sh
. "$SCRIPT_DIR/fm-check-lib.sh"

if [ "$#" -ne 1 ] || ! fm_pr_task_id_valid "$1"; then
  echo "error: invalid custom check registration" >&2
  exit 2
fi

ID=$1
CHECK="$STATE/$ID.check.sh"
TRUST="$STATE/$ID.check-trust"
[ -d "$STATE" ] && [ ! -L "$STATE" ] || { echo "error: state directory is unavailable" >&2; exit 1; }
[ -f "$CHECK" ] && [ ! -L "$CHECK" ] || { echo "error: custom check is unavailable" >&2; exit 1; }
# Another user who can write any directory the path to state is looked up in
# could rename an entry there (a directory or a symlink) and swap in their own
# bytes, so every such directory, following each symlink on the way, must
# belong to the operator or root and refuse other writers (a sticky directory
# such as /tmp already stops them renaming entries they do not own).
UNSAFE_DIR=$(perl -e '
  use Cwd qw(getcwd);
  sub unsafe { print $_[0]; exit 1; }
  sub safe_dir {
    my @st = lstat($_[0]);
    @st && -d _ && ($st[4] == $> || $st[4] == 0) && (($st[2] & 022) == 0 || ($st[2] & 01000))
      or unsafe($_[0]);
  }
  my $path = $ARGV[0];
  if ($path !~ m{^/}) {
    my $cwd = getcwd();
    defined $cwd or unsafe($path);
    $path = "$cwd/$path";
  }
  WALK: for (my $hops = 0; $hops < 40; $hops++) {
    my @parts = grep { length } split m{/}, $path;
    my $dir = "";
    safe_dir("/");
    for my $i (0 .. $#parts) {
      my $next = "$dir/$parts[$i]";
      if (-l $next) {
        my $target = readlink($next);
        defined $target or unsafe($next);
        $target = "$dir/$target" if $target !~ m{^/};
        $path = join("/", $target, @parts[$i + 1 .. $#parts]);
        next WALK;
      }
      safe_dir($next);
      $dir = $next;
    }
    exit 0;
  }
  unsafe($path);
' "$STATE") \
  || { echo "error: custom check state/$ID.check.sh is under ${UNSAFE_DIR:-$STATE}, which another user can write; run chmod g-w,o-w ${UNSAFE_DIR:-$STATE} (or fix its owner) and register again; not registered, the watcher will refuse it" >&2; exit 1; }
STATE_DEVICE=$(fm_pr_file_device "$STATE") || exit 1
[ "$(fm_pr_file_device "$CHECK")" = "$STATE_DEVICE" ] && [ "$(fm_pr_file_link_count "$CHECK")" = 1 ] \
  || { echo "error: custom check state/$ID.check.sh must be a single-link file on the state device; not registered, the watcher will refuse it" >&2; exit 1; }
MODE=$(fm_pr_file_mode "$CHECK")
OWNER=$(if [ "$(uname)" = Darwin ]; then /usr/bin/stat -f %u "$CHECK" 2>/dev/null; else stat -c %u "$CHECK" 2>/dev/null; fi)
case "$MODE" in *[!0-7]*|'') MODE=777 ;; esac
[ "$OWNER" = "$(id -u)" ] && [ $(( 8#$MODE & 8#022 )) -eq 0 ] \
  || { echo "error: custom check state/$ID.check.sh must be owned by the operator and not group- or world-writable; not registered, the watcher will refuse it" >&2; exit 1; }
TMP=
trap '[ -z "$TMP" ] || rm -f -- "$TMP"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
if [ "$(fm_pr_file_mode "$CHECK")" != 700 ]; then
  if ! perl -MFile::Temp -MFcntl=O_RDONLY,O_NOFOLLOW,O_NONBLOCK -e '
    my ($tmp, $cleanup);
    END { unlink $tmp if $cleanup && defined $tmp; }
    $cleanup = 1;
    $SIG{HUP} = sub { exit 129; };
    $SIG{INT} = sub { exit 130; };
    $SIG{TERM} = sub { exit 143; };
    my ($out, $name) = File::Temp::tempfile(
      ".fm-custom-check.XXXXXX", DIR => $ARGV[1], UNLINK => 0, PERMS => 0700,
    );
    $tmp = $name;
    chmod 0700, $out or exit 1;
    sysopen(my $in, $ARGV[0], O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or exit 1;
    my @state = stat($ARGV[1]);
    my @input = stat($in);
    @state && @input && ($input[2] & 0170000) == 0100000 && $input[0] == $state[0] && $input[3] == 1
      && $input[4] == $< && ($input[2] & 022) == 0 or exit 1;
    binmode $in or exit 1;
    binmode $out or exit 1;
    my $previous = select($out);
    $| = 1;
    select($previous);
    while (1) {
      my $length = read($in, my $bytes, 8192);
      defined $length or exit 1;
      last if !$length;
      print {$out} $bytes or exit 1;
    }
    close $in or exit 1;
    my @file = stat($out);
    my @path = lstat($tmp);
    @file && @path && $file[0] == $path[0] && $file[1] == $path[1] && $path[3] == 1 or exit 1;
    rename $tmp, $ARGV[0] or exit 1;
    my @published = lstat($ARGV[0]);
    @file && @published && $file[0] == $published[0] && $file[1] == $published[1] && $published[3] == 1 or exit 1;
    close $out or exit 1;
    $cleanup = 0;
  ' "$CHECK" "$STATE"; then
    echo "error: could not set mode 0700 on state/$ID.check.sh; not registered, the watcher will refuse it" >&2
    exit 1
  fi
fi
fm_pr_private_file_valid "$CHECK" 700 "$STATE_DEVICE" \
  || { echo "error: custom check state/$ID.check.sh is not a private mode-0700 file; not registered, the watcher will refuse it" >&2; exit 1; }
fm_pr_regular_destination_on_device_or_absent "$TRUST" "$STATE_DEVICE" \
  || { echo "error: custom check trust path is unavailable" >&2; exit 1; }
HASH=$(fm_custom_check_sha256 "$CHECK") || { echo "error: custom check hash is unavailable" >&2; exit 1; }
umask 077
TMP=$(mktemp "$STATE/.fm-custom-check-trust.XXXXXX") || exit 1
printf '%s\n%s\n' fm-custom-check-v1 "$HASH" > "$TMP" || exit 1
chmod 0600 "$TMP" || exit 1
fm_pr_regular_destination_on_device_or_absent "$TRUST" "$STATE_DEVICE" || exit 1
mv -f -- "$TMP" "$TRUST" || exit 1
TMP=
fm_custom_check_registered "$STATE" "$ID" || { rm -f -- "$TRUST"; exit 1; }
printf 'registered: state/%s.check.sh\n' "$ID"
