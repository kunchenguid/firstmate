#!/usr/bin/env bash
# tests/wake-drain-fixture.sh - a synthetic large home for bin/fm-wake-drain.sh,
# shared by tests/fm-wake-drain-parity.test.sh and tests/wake-drain-bench.sh.
# Sourced, never run. Every name in it is generated and generic.

# make_large_wake_home: <tasks> status logs of <lines-per-log> lines holding
# about two open keyed decisions per task, a backlog that holds some of those
# calls for the captain (one of them already resolved in its log), and a
# branch-outcome store that covers every other finished task. Logs start already
# presented, as a home that drains every wake leaves them, except that every
# fifth log then gains routine lines no wake has presented. It holds no inbox
# notes because the drain reads none.
make_large_wake_home() {  # <home> <tasks> <lines-per-log>
  local home=$1 bin log task covered=false
  bin="$(dirname "${BASH_SOURCE[0]}")/../bin"
  mkdir -p "$home/state" "$home/data" "$home/config" || return 1
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\ndone_keep = 10\n' > "$home/.tasks.toml"
  : > "$home/config/supervision-host"
  perl -e '
    use strict; use warnings;
    my ($home, $tasks, $lines) = @ARGV;
    my @kinds = qw(secondmate ship scout ship);
    my (@held, @rows);
    my $write = sub { my ($path, @text) = @_; open my $f, ">", $path or die "$path: $!"; print $f @text; close $f or die };
    for my $t (1 .. $tasks) {
      my $id = sprintf "sample-task-%03d", $t;
      my $kind = $kinds[$t % 4];
      my @log;
      for my $n (1 .. $lines) {
        my $at = 1700000000 + $t * 100000 + $n * 60;
        if ($n % 20 == 7) { push @log, "needs-decision [at=$at] [key=step-$n]: choose option A or B for stage $n\n" }
        elsif ($n % 20 == 9) { push @log, "resolved [at=$at] [key=step-" . ($n - 2) . "]: answered: option A\n" }
        elsif ($n % 20 == 13) { push @log, "paused [at=$at]: waiting for the nightly build $n\n" }
        else { push @log, "working [at=$at]: routine progress line $n for $id with ordinary worker prose\n" }
      }
      if ($t % 16) {
        push @log, "needs-decision [key=order-$id]: pick the rollout order for $id\n",
          "blocked [key=access-$id]: needs a sample credential for $id\n";
      }
      if ($t % 4 == 1) {
        push @held, "call-$id";
        push @log, "needs-decision [key=call-$id]: keep or drop the sample export\n",
          $t == 5 ? "resolved [key=call-$id]: keep it\n" : "captain-held [key=call-$id]: tracked by call-$id\n";
      }
      push @log, $kind eq "secondmate" ? "done: sample report for $id is ready\n" : "working: last routine line for $id\n";
      $write->("$home/state/$id.status", @log);
      $write->("$home/state/$id.meta", "kind=$kind\nproject=sample\n");
    }
    $write->("$home/data/backlog.md",
      "# Backlog\n\n## In flight\n\n## Queued\n\n",
      (map { "- [ ] $_ - Choose the sample order for $_ (repo: sample) (kind: captain) (hold: captain choice pending) (hold-kind: captain)\n" } @held),
      (map { sprintf "- [ ] queued-item-%03d - Ordinary queued sample work (repo: sample) (kind: ship)\n", $_ } 1 .. $tasks),
      "\n## Done\n");
    for my $s (1 .. $tasks * 4) {
      my $id = sprintf "sample-task-%03d", $s % $tasks + 1;
      my $verdict = $s % 6 ? "routine" : "captain";
      push @rows, "{\"seq\":$s,\"epoch\":" . (1700000000 + $s) . ",\"task\":\"$id\",\"wake\":\"signal: $id.status\",\"verdict\":\"$verdict\",\"summary\":\"sample outcome $s for $id\",\"silent\":false}\n";
    }
    $write->("$home/state/branch-outcomes.jsonl", @rows);
    $write->("$home/state/.branch-outcomes-cursor", scalar(@rows) . "\n");
    $write->("$home/state/.branch-outcomes-processed", (@rows - 12) . "\n");
  ' "$home" "$2" "$3" || return 1
  # The real writers seed the derived records: the covering outcomes, the
  # folded decisions, and the presentation cursor.
  for log in "$home"/state/*.status; do
    [ "$(tail -n 1 "$log" | cut -c1-4)" = "done" ] || continue
    if [ "$covered" = true ]; then covered=false; continue; fi
    covered=true
    task=$(basename "$log" .status)
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$bin/fm-branch-outcome.sh" append \
      --task "$task" --verdict routine --summary "report for $task relayed" --wake "signal: $task.status" >/dev/null || return 1
  done
  bash -c '
    . "$1/fm-classify-lib.sh"
    scan_open_decisions_incremental "$2" >/dev/null
    status_commit_presentation_snapshot "$2" "$(status_presentation_snapshot "$2")"
  ' _ "$bin" "$home/state" || return 1
  for log in "$home"/state/*[05].status; do
    printf 'working: unpresented routine line %s\n' 1 2 3 4 5 6 7 8 9 10 >> "$log"
  done
}
