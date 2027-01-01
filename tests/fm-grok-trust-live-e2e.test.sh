#!/usr/bin/env bash
# Opt-in guard for Grok Build's folder-trust dialog.
#
# The dialog is vendor-rendered text. tests/fm-grok-harness.test.sh replays a
# fake pane through bin/fm-spawn.sh. This guard asks the installed binary,
# through the same tmux viewport capture and the same predicates in
# bin/fm-grok-trust-lib.sh the spawn uses: the dialog is recognized as the
# complete dialog without the training opt-in, one Enter clears it, the trust
# entry is the primary checkout's real path, and the linked worktree is not
# recorded. The training opt-in that may follow receives no key.
#
# It submits no prompt. It is opt-in because Grok records the decision in the
# operator's real ~/.grok/trusted_folders.toml (the binary names that path).
# The guard removes only its own throwaway primary-path entry before it exits,
# and only when the store is unchanged since cleanup read it, through a temp
# file renamed over the store. Otherwise it leaves the store untouched and
# prints the store path and the entry left behind.
# Run it after every Grok Build upgrade:
#   FM_GROK_TRUST_LIVE=1 bin/fm-test-run.sh tests/fm-grok-trust-live-e2e.test.sh
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_GROK_TRUST_LIVE grok tmux python3 git

GROK_BIN=$(command -v grok)
VERSION=$("$GROK_BIN" --version)
STORE=${HOME:-}/.grok/trusted_folders.toml
REAL_TMUX=$(command -v tmux)
SOCKET="fm-grok-trust-$$"
SESSION=grok
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-grok-trust-live.XXXXXX")
PRIMARY=$LAB/primary
LINKED=$LAB/linked
PRIMARY_REAL=
ORIGIN_ABSENT=0

remove_own_entry() {
  [ -n "$PRIMARY_REAL" ] && [ -f "$STORE" ] || return 0
  python3 - "$STORE" "$PRIMARY_REAL" "$ORIGIN_ABSENT" <<'PY'
import os, shutil, sys, tempfile
store, primary, origin_absent = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
header = '[folders."%s"]' % primary

def leave(reason):
    print("# left the trust entry %s in %s: %s" % (header, store, reason))
    sys.exit(0)

def read():
    with open(store, "rb") as f:
        return f.read()

try:
    original = read()
    lines = original.decode("utf-8").splitlines(keepends=True)
except (OSError, UnicodeDecodeError) as e:
    leave("could not read it (%s)" % e)
entries = sum(1 for line in lines if line.strip() == header)
if entries == 0:
    sys.exit(0)
if entries > 1:
    leave("it holds %d such tables" % entries)
kept, skipping = [], False
for line in lines:
    stripped = line.strip()
    if stripped.startswith("["):
        skipping = stripped == header
    if not skipping:
        kept.append(line)
text = "".join(kept)

tmp = None
try:
    if not (origin_absent and not text.strip()):
        fd, tmp = tempfile.mkstemp(prefix=".fm-grok-trust-", dir=os.path.dirname(store))
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        shutil.copymode(store, tmp)
    # Another Grok session may have saved a trust choice since the first read;
    # replacing the store then would erase it.
    if read() != original:
        leave("the store changed while the guard was cleaning up")
    if tmp is None:
        os.remove(store)
    else:
        os.replace(tmp, store)
        tmp = None
except OSError as e:
    leave("the rewrite failed (%s)" % e)
finally:
    if tmp is not None:
        os.unlink(tmp)
PY
}

session_for() {
  python3 -c 'import os,sys,urllib.parse; print(urllib.parse.quote(os.path.realpath(sys.argv[1]), safe=""))' "$1"
}

cleanup() {
  local rc=$? encoded dir
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  remove_own_entry
  if [ -d "$LINKED" ]; then
    for dir in "$LINKED" "$PRIMARY"; do
      [ -d "$dir" ] || continue
      encoded=$(session_for "$dir" 2>/dev/null || true)
      [ -n "$encoded" ] || continue
      dir="$HOME/.grok/sessions/$encoded"
      case "$dir" in
        "$HOME/.grok/sessions/"*) [ -d "$dir" ] && rm -rf -- "$dir" ;;
      esac
    done
  fi
  rm -rf -- "$LAB"
  fm_test_cleanup
  exit "$rc"
}
trap cleanup EXIT

[ -f "$STORE" ] || ORIGIN_ABSENT=1

git -C "$LAB" init -q -b main "$PRIMARY"
git -C "$PRIMARY" config user.email test@example.com
git -C "$PRIMARY" config user.name test
printf 'probe\n' > "$PRIMARY/README"
git -C "$PRIMARY" add README
git -C "$PRIMARY" commit -q -m 'probe'
git -C "$PRIMARY" worktree add -q -b probe-link "$LINKED"
PRIMARY_REAL=$(cd "$PRIMARY" && pwd -P)
LINKED_REAL=$(cd "$LINKED" && pwd -P)

mkdir -p "$LAB/shim"
cat > "$LAB/shim/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$SOCKET" "\$@"
SH
chmod +x "$LAB/shim/tmux"
PATH="$LAB/shim:$PATH"
export PATH

# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
fm_backend_source tmux || fail "fm_backend_source tmux failed"
# shellcheck source=bin/fm-busy-lib.sh
. "$ROOT/bin/fm-busy-lib.sh"
# shellcheck source=bin/fm-grok-trust-lib.sh
. "$ROOT/bin/fm-grok-trust-lib.sh"

"$REAL_TMUX" -L "$SOCKET" new-session -d -s "$SESSION" -x 120 -y 40 -c "$LINKED_REAL" \
  -- env -u GROK_HOME TERM=xterm-256color "$GROK_BIN" --always-approve --no-memory \
  || fail "grok $VERSION: could not launch a private tmux session"
"$REAL_TMUX" -L "$SOCKET" set-option -t "$SESSION" remain-on-exit on >/dev/null 2>&1 || true

pane_alive() {
  [ "$("$REAL_TMUX" -L "$SOCKET" display-message -p -t "$SESSION" '#{pane_dead}' 2>/dev/null)" = 0 ]
}

PANE=
dialog=0
for _ in $(seq 1 125); do
  PANE=$(fm_backend_visible_capture tmux "$SESSION" 2>/dev/null || true)
  if grok_pane_shows_trust_dialog "$PANE"; then
    dialog=1
    break
  fi
  sleep 0.2
done
[ "$dialog" -eq 1 ] || fail "grok $VERSION: the folder-trust dialog was not recognized within 25s; visible pane:
$PANE"
if grok_pane_shows_training_opt_in "$PANE"; then
  fail "grok $VERSION: the folder-trust dialog shared the screen with the training opt-in, so the spawn would send no key; visible pane:
$PANE"
fi

fm_backend_send_key tmux "$SESSION" Enter || fail "grok $VERSION: Enter could not be sent"
cleared=0
for _ in $(seq 1 25); do
  PANE=$(fm_backend_visible_capture tmux "$SESSION" 2>/dev/null || true)
  if [ -n "$PANE" ] && ! grok_pane_shows_trust_dialog "$PANE"; then
    cleared=1
    break
  fi
  sleep 0.2
done
[ "$cleared" -eq 1 ] || fail "grok $VERSION: one Enter did not clear the folder-trust dialog within 5s; visible pane:
$PANE"
sleep 0.5
pane_alive || fail "grok $VERSION: the process exited after Enter answered the folder-trust dialog"
if grok_pane_shows_training_opt_in "$PANE"; then
  printf '# grok %s: the training opt-in followed the dialog and received no key\n' "$VERSION"
fi

[ -f "$STORE" ] || fail "grok $VERSION: answering the dialog wrote no trust store at $STORE"
assert_grep "[folders.\"$PRIMARY_REAL\"]" "$STORE" \
  "grok $VERSION: the trust store has no entry for the primary checkout $PRIMARY_REAL"
assert_no_grep "[folders.\"$LINKED_REAL\"]" "$STORE" \
  "grok $VERSION: the trust store recorded the linked worktree $LINKED_REAL"

pass "grok $VERSION: the spawn's predicates recognize the folder-trust dialog, one Enter clears it, and only the primary path is trusted"
