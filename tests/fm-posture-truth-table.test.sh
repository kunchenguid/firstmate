#!/usr/bin/env bash
# tests/fm-posture-truth-table.test.sh - the supervision-posture truth table.
#
# Posture is derived from five inputs by five readers that never consult one
# another. This suite enumerates the inputs (state/.afk flag x state/.afk-contract
# record x daemon x supervision host x primary tool kind = 4*4*2*2*3 = 192
# combinations), asks every reader what it implies in an isolated temp home, and
# PINS today's answers, so a later change to any reader must change this table
# on purpose. It fixes nothing: rows where two readers disagree are recorded as
# they are.
#
# Inputs
#   flag    absent | away | quiet | other (a directory: present but unreadable)
#   record  absent | away | quiet | malformed (present, no recognisable mode)
#   daemon  alive | dead (a lock naming a live, identity-matched pid or a dead one)
#   host    on (claude home, engine stub, session lock, valid mirror) | off
#           (config/supervision-host-off)
#   kind    claude (host primary) | pi (never launches the daemon) | kimi (a
#           primary that is neither, so it never runs the host)
#
# Readers (what each claims; "-" means it makes no claim)
#   S  the session-start summary line: bin/fm-supervision-instructions.sh given
#      what bin/fm-session-start.sh feeds it (-e state/.afk and fm_afk_mode)
#   R  fm_afk_contract_mode on the record ("-" with no record)
#   D  fm_afk_daemon_owns_supervision (y|n)
#   Q  fm_afk_launch_quiet_check exit code: 2 reads away, 0 reads attended, 1 "-"
#   F  fm_afk_launch_daemon_allowed (y|n)
# Disagreement codes: S~R and S~Q (two postures differ), S~D (the summary names
# the daemon as owner while D says no daemon does), D~F (a daemon owns
# supervision where F forbids launching one).
#
# Unreachable, skipped: a verified dialog mirror writer exists only for the
# host primaries (bin/fm-host-mirror.sh `verified`), so "host on and ready" on a
# pi or kimi primary cannot occur (2 kinds x 32 = 64 combinations).
#
# FM_POSTURE_TABLE_DUMP=1 prints the table in the pinned format and exits.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# "Host on" rows need fm_supervision_host_attended_ready, which requires these tools.
for tool in node jq; do
  command -v "$tool" >/dev/null 2>&1 || { echo "skip: $tool not found (host-on rows need it)"; exit 0; }
done
command -v perl >/dev/null 2>&1 || command -v timeout >/dev/null 2>&1 || command -v gtimeout >/dev/null 2>&1 \
  || { echo "skip: none of perl, timeout, gtimeout found (host-on rows need one)"; exit 0; }

TMP=$(fm_test_tmproot fm-posture-table)
SLEEPER=
cleanup() {
  [ -z "$SLEEPER" ] || kill "$SLEEPER" 2>/dev/null || true
  fm_test_cleanup
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

sleep 600 &
SLEEPER=$!
ALIVE_IDENTITY=$(fm_test_pid_identity "$SLEEPER") || fail "no identity for the live daemon stand-in"
true &
DEAD_PID=$!
wait "$DEAD_PID" 2>/dev/null || true

# pt_home <flag> <record> <daemon> <host>: build the isolated home under $TMP/home.
pt_home() {
  local h=$TMP/home
  rm -rf "$h"
  mkdir -p "$h/state/.supervise-daemon.lock" "$h/config"
  case $1 in
    away) echo away > "$h/state/.afk" ;;
    quiet) echo quiet > "$h/state/.afk" ;;
    other) mkdir "$h/state/.afk" ;;
  esac
  case $2 in
    away) printf 'version: 2\nmode: away\nwords: -\n' > "$h/state/.afk-contract" ;;
    quiet) printf 'version: 2\nmode: quiet\nwords: -\n' > "$h/state/.afk-contract" ;;
    malformed) printf 'garbage\n' > "$h/state/.afk-contract" ;;
  esac
  if [ "$3" = alive ]; then
    printf '%s' "$SLEEPER" > "$h/state/.supervise-daemon.lock/pid"
    printf '%s' "$ALIVE_IDENTITY" > "$h/state/.supervise-daemon.lock/pid-identity"
  else
    printf '%s' "$DEAD_PID" > "$h/state/.supervise-daemon.lock/pid"
    printf 'dead' > "$h/state/.supervise-daemon.lock/pid-identity"
  fi
  if [ "$4" = on ]; then
    printf '#!/usr/bin/env bash\nexit 0\n' > "$h/engine"
    chmod +x "$h/engine"
    echo claude > "$h/config/supervision-host"
    echo "$$" > "$h/state/.lock"
    echo '{"seq":1,"key":"k","tag":"captain","text":"watch the fleet"}' > "$h/state/.host-mirror.jsonl"
  else
    : > "$h/config/supervision-host-off"
  fi
}

# The readers run in this shell, sourced once against the one temp home, so the
# 128-row table stays fast; only the summary line is a subprocess, and it is a
# pure function of (flag presence, flag mode, host, kind), so it is cached by that key.
export FM_TEST_SEAM=1 FM_HOME="$TMP/home" FM_STATE_OVERRIDE="$TMP/home/state" \
  FM_CONFIG_OVERRIDE="$TMP/home/config" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$TMP/home/engine"
mkdir -p "$TMP/home/state"
# shellcheck source=bin/fm-afk-launch.sh
. "$ROOT/bin/fm-afk-launch.sh"
set +e
mkdir -p "$TMP/summary"

# pt_summary <flag> <kind> <host>: the summary line's posture, "/daemon" when it names the owner.
pt_summary() {
  local present=0 mode key line s
  [ "$1" = absent ] || present=1
  mode=$(fm_afk_mode "$FM_STATE_OVERRIDE")
  key=$TMP/summary/$present-$mode-$2-$3
  if [ ! -f "$key" ]; then
    FM_TEST_HARNESS=$2 "$ROOT/bin/fm-supervision-instructions.sh" \
      --harness "$2" --read-only 0 --afk "$present" --afk-mode "$mode" --x-mode 0 \
      | grep -E '^- (Away mode|Quiet mode|Away/quiet mode):' > "$key"
  fi
  line=$(cat "$key")
  case $line in
    '- Away/quiet mode: inactive.'*) s=attended ;;
    '- Quiet mode: active'*) s=quiet ;;
    '- Away mode: active'*) s=away ;;
    *)
      # An unrecognised or empty summary line must fail the table, never read as a posture.
      echo "posture table: unrecognised summary line for flag=$1 kind=$2 host=$3: '$line'" >&2
      s=UNRECOGNISED
      ;;
  esac
  case $line in *'daemon owns the watcher'*) s=$s/daemon ;; esac
  printf '%s' "$s"
}

# pt_ask <flag> <kind> <host>: print "<S> <R> <D> <Q> <F>" for the built home.
pt_ask() {
  local st=$FM_STATE_OVERRIDE r d q f
  export FM_TEST_HARNESS=$2
  r=$(fm_afk_contract_mode "$st") || r=-
  fm_afk_daemon_owns_supervision "$st" && d=y || d=n
  fm_afk_launch_quiet_check >/dev/null 2>&1
  q=$?
  fm_afk_launch_daemon_allowed 2>/dev/null && f=y || f=n
  printf '%s %s %s %s %s\n' "$(pt_summary "$1" "$2" "$3")" "$r" "$d" "$q" "$f"
}

# pt_codes <S> <R> <D> <Q> <F>: the disagreements among one row's readers.
pt_codes() {
  local s=${1%/*} owner=n q=- codes=
  case $1 in */daemon) owner=y ;; esac
  case $4 in 2) q=away ;; 0) q=attended ;; esac
  [ "$2" = - ] || [ "$s" = "$2" ] || codes="$codes S~R"
  [ "$q" = - ] || [ "$s" = "$q" ] || codes="$codes S~Q"
  [ "$owner" = n ] || [ "$3" = y ] || codes="$codes S~D"
  [ "$3" = n ] || [ "$5" = y ] || codes="$codes D~F"
  printf '%s' "${codes# }"
}

pt_table() {
  local flag record daemon host kind row
  for kind in claude pi kimi; do
    for host in on off; do
      for flag in absent away quiet other; do
        for record in absent away quiet malformed; do
          for daemon in alive dead; do
            [ "$host/$kind" != on/pi ] && [ "$host/$kind" != on/kimi ] || continue
            pt_home "$flag" "$record" "$daemon" "$host"
            row=$(pt_ask "$flag" "$kind" "$host")
            # shellcheck disable=SC2086  # the row is five single-token fields
            printf '%s %s %s %s %s | %s | %s\n' "$flag" "$record" "$daemon" "$host" "$kind" "$row" "$(pt_codes $row)"
          done
        done
      done
    done
  done
}

if [ "${FM_POSTURE_TABLE_DUMP:-}" = 1 ]; then
  pt_table
  exit 0
fi

PINNED_TABLE='
absent absent alive on claude | attended - n 0 n | 
absent absent dead on claude | attended - n 0 n | 
absent away alive on claude | attended away n 2 n | S~R S~Q
absent away dead on claude | attended away n 2 n | S~R S~Q
absent quiet alive on claude | attended quiet n 1 y | S~R
absent quiet dead on claude | attended quiet n 1 y | S~R
absent malformed alive on claude | attended away n 2 n | S~R S~Q
absent malformed dead on claude | attended away n 2 n | S~R S~Q
away absent alive on claude | away/daemon - y 1 n | D~F
away absent dead on claude | away/daemon - n 1 n | S~D
away away alive on claude | away/daemon away y 2 n | D~F
away away dead on claude | away/daemon away n 2 n | S~D
away quiet alive on claude | away/daemon quiet y 1 y | S~R
away quiet dead on claude | away/daemon quiet n 1 y | S~R S~D
away malformed alive on claude | away/daemon away y 2 n | D~F
away malformed dead on claude | away/daemon away n 2 n | S~D
quiet absent alive on claude | quiet/daemon - y 1 y | 
quiet absent dead on claude | quiet/daemon - n 1 y | S~D
quiet away alive on claude | quiet/daemon away y 2 n | S~R S~Q D~F
quiet away dead on claude | quiet/daemon away n 2 n | S~R S~Q S~D
quiet quiet alive on claude | quiet/daemon quiet y 1 y | 
quiet quiet dead on claude | quiet/daemon quiet n 1 y | S~D
quiet malformed alive on claude | quiet/daemon away y 2 n | S~R S~Q D~F
quiet malformed dead on claude | quiet/daemon away n 2 n | S~R S~Q S~D
other absent alive on claude | away/daemon - y 1 n | D~F
other absent dead on claude | away/daemon - n 1 n | S~D
other away alive on claude | away/daemon away y 2 n | D~F
other away dead on claude | away/daemon away n 2 n | S~D
other quiet alive on claude | away/daemon quiet y 1 y | S~R
other quiet dead on claude | away/daemon quiet n 1 y | S~R S~D
other malformed alive on claude | away/daemon away y 2 n | D~F
other malformed dead on claude | away/daemon away n 2 n | S~D
absent absent alive off claude | attended - n 1 y | 
absent absent dead off claude | attended - n 1 y | 
absent away alive off claude | attended away n 1 y | S~R
absent away dead off claude | attended away n 1 y | S~R
absent quiet alive off claude | attended quiet n 1 y | S~R
absent quiet dead off claude | attended quiet n 1 y | S~R
absent malformed alive off claude | attended away n 1 y | S~R
absent malformed dead off claude | attended away n 1 y | S~R
away absent alive off claude | away/daemon - y 1 y | 
away absent dead off claude | away/daemon - n 1 y | S~D
away away alive off claude | away/daemon away y 1 y | 
away away dead off claude | away/daemon away n 1 y | S~D
away quiet alive off claude | away/daemon quiet y 1 y | S~R
away quiet dead off claude | away/daemon quiet n 1 y | S~R S~D
away malformed alive off claude | away/daemon away y 1 y | 
away malformed dead off claude | away/daemon away n 1 y | S~D
quiet absent alive off claude | quiet/daemon - y 1 y | 
quiet absent dead off claude | quiet/daemon - n 1 y | S~D
quiet away alive off claude | quiet/daemon away y 1 y | S~R
quiet away dead off claude | quiet/daemon away n 1 y | S~R S~D
quiet quiet alive off claude | quiet/daemon quiet y 1 y | 
quiet quiet dead off claude | quiet/daemon quiet n 1 y | S~D
quiet malformed alive off claude | quiet/daemon away y 1 y | S~R
quiet malformed dead off claude | quiet/daemon away n 1 y | S~R S~D
other absent alive off claude | away/daemon - y 1 y | 
other absent dead off claude | away/daemon - n 1 y | S~D
other away alive off claude | away/daemon away y 1 y | 
other away dead off claude | away/daemon away n 1 y | S~D
other quiet alive off claude | away/daemon quiet y 1 y | S~R
other quiet dead off claude | away/daemon quiet n 1 y | S~R S~D
other malformed alive off claude | away/daemon away y 1 y | 
other malformed dead off claude | away/daemon away n 1 y | S~D
absent absent alive off pi | attended - n 1 n | 
absent absent dead off pi | attended - n 1 n | 
absent away alive off pi | attended away n 1 n | S~R
absent away dead off pi | attended away n 1 n | S~R
absent quiet alive off pi | attended quiet n 1 n | S~R
absent quiet dead off pi | attended quiet n 1 n | S~R
absent malformed alive off pi | attended away n 1 n | S~R
absent malformed dead off pi | attended away n 1 n | S~R
away absent alive off pi | away/daemon - y 1 n | D~F
away absent dead off pi | away/daemon - n 1 n | S~D
away away alive off pi | away/daemon away y 1 n | D~F
away away dead off pi | away/daemon away n 1 n | S~D
away quiet alive off pi | away/daemon quiet y 1 n | S~R D~F
away quiet dead off pi | away/daemon quiet n 1 n | S~R S~D
away malformed alive off pi | away/daemon away y 1 n | D~F
away malformed dead off pi | away/daemon away n 1 n | S~D
quiet absent alive off pi | quiet/daemon - y 1 n | D~F
quiet absent dead off pi | quiet/daemon - n 1 n | S~D
quiet away alive off pi | quiet/daemon away y 1 n | S~R D~F
quiet away dead off pi | quiet/daemon away n 1 n | S~R S~D
quiet quiet alive off pi | quiet/daemon quiet y 1 n | D~F
quiet quiet dead off pi | quiet/daemon quiet n 1 n | S~D
quiet malformed alive off pi | quiet/daemon away y 1 n | S~R D~F
quiet malformed dead off pi | quiet/daemon away n 1 n | S~R S~D
other absent alive off pi | away/daemon - y 1 n | D~F
other absent dead off pi | away/daemon - n 1 n | S~D
other away alive off pi | away/daemon away y 1 n | D~F
other away dead off pi | away/daemon away n 1 n | S~D
other quiet alive off pi | away/daemon quiet y 1 n | S~R D~F
other quiet dead off pi | away/daemon quiet n 1 n | S~R S~D
other malformed alive off pi | away/daemon away y 1 n | D~F
other malformed dead off pi | away/daemon away n 1 n | S~D
absent absent alive off kimi | attended - n 1 y | 
absent absent dead off kimi | attended - n 1 y | 
absent away alive off kimi | attended away n 1 y | S~R
absent away dead off kimi | attended away n 1 y | S~R
absent quiet alive off kimi | attended quiet n 1 y | S~R
absent quiet dead off kimi | attended quiet n 1 y | S~R
absent malformed alive off kimi | attended away n 1 y | S~R
absent malformed dead off kimi | attended away n 1 y | S~R
away absent alive off kimi | away/daemon - y 1 y | 
away absent dead off kimi | away/daemon - n 1 y | S~D
away away alive off kimi | away/daemon away y 1 y | 
away away dead off kimi | away/daemon away n 1 y | S~D
away quiet alive off kimi | away/daemon quiet y 1 y | S~R
away quiet dead off kimi | away/daemon quiet n 1 y | S~R S~D
away malformed alive off kimi | away/daemon away y 1 y | 
away malformed dead off kimi | away/daemon away n 1 y | S~D
quiet absent alive off kimi | quiet/daemon - y 1 y | 
quiet absent dead off kimi | quiet/daemon - n 1 y | S~D
quiet away alive off kimi | quiet/daemon away y 1 y | S~R
quiet away dead off kimi | quiet/daemon away n 1 y | S~R S~D
quiet quiet alive off kimi | quiet/daemon quiet y 1 y | 
quiet quiet dead off kimi | quiet/daemon quiet n 1 y | S~D
quiet malformed alive off kimi | quiet/daemon away y 1 y | S~R
quiet malformed dead off kimi | quiet/daemon away n 1 y | S~R S~D
other absent alive off kimi | away/daemon - y 1 y | 
other absent dead off kimi | away/daemon - n 1 y | S~D
other away alive off kimi | away/daemon away y 1 y | 
other away dead off kimi | away/daemon away n 1 y | S~D
other quiet alive off kimi | away/daemon quiet y 1 y | S~R
other quiet dead off kimi | away/daemon quiet n 1 y | S~R S~D
other malformed alive off kimi | away/daemon away y 1 y | 
other malformed dead off kimi | away/daemon away n 1 y | S~D
'

ACTUAL=$TMP/actual
pt_table > "$ACTUAL"

test_the_table_covers_every_reachable_combination() {
  local rows
  rows=$(wc -l < "$ACTUAL" | tr -d ' ')
  [ "$rows" -eq 128 ] || fail "expected 128 reachable combinations (192 minus 64 unreachable), ran $rows"
  [ "$(sort -u "$ACTUAL" | wc -l | tr -d ' ')" -eq 128 ] || fail "a combination ran twice"
  pass "the truth table runs all 128 reachable combinations of the 192"
}

test_every_readers_answer_is_pinned() {
  local want=$TMP/want
  printf '%s' "$PINNED_TABLE" | sed '/^$/d' > "$want"
  diff "$want" "$ACTUAL" > "$TMP/diff" || fail "a reader's posture answer changed:
$(head -40 "$TMP/diff")"
  pass "every reader's answer on every reachable combination matches the pinned table"
}

test_the_disagreement_count_is_pinned() {
  local n codes
  n=$(awk -F' [|] ' '$3 != ""' "$ACTUAL" | wc -l | tr -d ' ')
  [ "$n" -eq 102 ] || fail "readers disagree on $n of 128 reachable combinations (pinned: 102)"
  codes=$(awk -F' [|] ' '{ n = split($3, c, " "); for (i = 1; i <= n; i++) t[c[i]]++ }
    END { for (k in t) print k "=" t[k] }' "$ACTUAL" | sort | tr '\n' ' ')
  [ "$codes" = 'D~F=20 S~D=48 S~Q=8 S~R=56 ' ] || fail "per-pair disagreement totals changed: $codes"
  pass "readers disagree on the pinned 102 of 128 reachable combinations (S~R 56, S~D 48, D~F 20, S~Q 8)"
}

fm_test_run \
  test_the_table_covers_every_reachable_combination \
  test_every_readers_answer_is_pinned \
  test_the_disagreement_count_is_pinned
