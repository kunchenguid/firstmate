#!/usr/bin/env bash
# Behavior tests for bin/fm-brief.sh.
#
# Regression coverage for the heredoc-in-command-substitution parse bug (issues
# #166, #958, #1069). Building a variable with `VAR=$(cat <<EOF ... EOF)` is
# unsafe on Bash 3.2 (macOS /bin/bash): the lexer scans for the matching `)` of
# the command substitution textually and tracks quote state through the heredoc
# body, so a single apostrophe, unbalanced quote, or unbalanced paren anywhere
# in that body breaks parsing of the *entire rest of the script* - `bash -n`
# fails, not just the generated brief. The DOD and Herdr-section builders now
# use `IFS= read -r -d '' VAR <<EOF || true` instead, which removes the `$(...)`
# wrapper and eliminates the whole defect class regardless of future prose.
# test_no_heredoc_in_command_substitution guards that structure directly.
# Ambient `bash -n` here is Bash 5 and cannot see the bug, so the real
# cross-version enforcement lives in the macos-stock-bash CI job when restored.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-brief)
BRIEF_HOME="$TMP_ROOT/home"
mkdir -p "$BRIEF_HOME/data"

# The script itself must always parse under the ambient bash. That is Bash 5 in
# CI and locally, where the issue #958/#1069 parser bug does not fire, so this
# is a weak guard on its own; test_no_heredoc_in_command_substitution and the
# macos-stock-bash CI job, commented out until restored, carry the real
# cross-version enforcement.
test_script_parses() {
  local out rc
  out=$(bash -n "$ROOT/bin/fm-brief.sh" 2>&1); rc=$?
  expect_code 0 "$rc" "bash -n bin/fm-brief.sh must parse cleanly (got: $out)"
  [ -z "$out" ] || fail "bash -n bin/fm-brief.sh emitted unexpected output: $out"
  pass "fm-brief.sh: bash -n succeeds"
}

# Structural class guard (issues #166, #958, #1069): never build a variable by
# wrapping a heredoc in a command substitution (`VAR=$(cat <<EOF ... EOF)`).
# That construct is what breaks Bash 3.2 parsing, and pinning one historical
# apostrophe phrase (as the old test did) missed the #945 reintroduction. This
# guards the *shape* directly against the whole file, so any future DOD or
# section builder that reintroduces the class fails here regardless of prose.
test_no_heredoc_in_command_substitution() {
  local unsafe safe
  unsafe="$TMP_ROOT/heredoc-in-substitution.sh"
  safe="$TMP_ROOT/plain-heredoc.sh"
  # shellcheck disable=SC2016 # Literal shell fixtures must remain unexpanded.
  printf '%s\n' 'value=$(' '  cat <<EOF' 'body' 'EOF' ')' > "$unsafe"
  # shellcheck disable=SC2016 # Literal shell fixtures must remain unexpanded.
  printf '%s\n' 'cat <<EOF' '$(' '  cat <<INNER' 'INNER' ')' 'EOF' > "$safe"
  if no_heredoc_in_command_substitution "$unsafe"; then
    fail "structural guard accepted a multiline heredoc nested in a command substitution"
  fi
  no_heredoc_in_command_substitution "$safe" \
    || fail "structural guard treated heredoc body prose as shell structure"
  no_heredoc_in_command_substitution "$ROOT/bin/fm-brief.sh" \
    || fail "fm-brief.sh wraps a heredoc in a command substitution (breaks Bash 3.2 parsing)"
  pass "fm-brief.sh: no heredoc is nested inside a command substitution (Bash 3.2 parse-safe)"
}

no_heredoc_in_command_substitution() {
  perl - "$1" <<'PERL'
use strict;
use warnings;

my $path = shift;
open my $source, '<', $path or die "$path: $!\n";
my @frames;
my @heredocs;
my $quote = '';
my $line_number = 0;

while (my $line = <$source>) {
  $line_number++;
  if (@heredocs) {
    my $candidate = $line;
    $candidate =~ s/\r?\n\z//;
    $candidate =~ s/^\t+// if $heredocs[0]{strip_tabs};
    shift @heredocs if $candidate eq $heredocs[0]{delimiter};
    next;
  }

  my $length = length $line;
  for (my $i = 0; $i < $length; $i++) {
    my $char = substr($line, $i, 1);
    if ($quote eq "'") {
      $quote = '' if $char eq "'";
      next;
    }
    if ($char eq '\\') {
      $i++;
      next;
    }
    if ($quote eq '"' && $char eq '"') {
      $quote = '';
      next;
    }
    if ($char eq "'" && $quote eq '') {
      $quote = "'";
      next;
    }
    if ($char eq '"' && $quote eq '') {
      $quote = '"';
      next;
    }
    if ($char eq '#' && $quote eq '' && ($i == 0 || substr($line, $i - 1, 1) =~ /[\s;|&()]/)) {
      last;
    }
    if ($char eq '$' && substr($line, $i + 1, 1) eq '(') {
      push @frames, { depth => 1, quote => $quote };
      $quote = '';
      $i++;
      next;
    }
    if (@frames && $quote eq '' && $char eq '(') {
      $frames[-1]{depth}++;
      next;
    }
    if (@frames && $quote eq '' && $char eq ')') {
      $frames[-1]{depth}--;
      if ($frames[-1]{depth} == 0) {
        my $frame = pop @frames;
        $quote = $frame->{quote};
      }
      next;
    }
    next unless $quote eq '' && $char eq '<' && substr($line, $i + 1, 1) eq '<';
    if (@frames) {
      print STDERR "$path:$line_number\n";
      exit 1;
    }

    my $j = $i + 2;
    my $strip_tabs = substr($line, $j, 1) eq '-';
    $j++ if $strip_tabs;
    $j++ while substr($line, $j, 1) =~ /[ \t]/;
    my $delimiter = '';
    my $delimiter_quote = '';
    for (; $j < $length; $j++) {
      my $token = substr($line, $j, 1);
      if ($delimiter_quote) {
        if ($token eq $delimiter_quote) {
          $delimiter_quote = '';
        } elsif ($token eq '\\' && $delimiter_quote eq '"') {
          $j++;
          $delimiter .= substr($line, $j, 1);
        } else {
          $delimiter .= $token;
        }
        next;
      }
      if ($token eq "'" || $token eq '"') {
        $delimiter_quote = $token;
        next;
      }
      if ($token eq '\\') {
        $j++;
        $delimiter .= substr($line, $j, 1);
        next;
      }
      last if $token =~ /[\s;|&()<>]/;
      $delimiter .= $token;
    }
    push @heredocs, { delimiter => $delimiter, strip_tabs => $strip_tabs };
    $i = $j - 1;
  }
}

exit 0;
PERL
}

test_help_includes_entire_header() {
  local help
  help=$("$ROOT/bin/fm-brief.sh" --help)
  assert_contains "$help" "Refuses to overwrite an existing brief." "fm-brief.sh --help omitted its header terminator"
  pass "fm-brief.sh: --help renders the complete header"
}

# Registry with one project per delivery mode. fm-brief.sh no longer reads it -
# the ship mode arrives as an explicit flag - so this fixture exists to prove the
# scaffold ignores the registered posture (test_ship_mode_is_explicit_not_registry).
write_registry() {
  local home=$1
  mkdir -p "$home/data"
  cat > "$home/data/projects.md" <<'EOF'
- direct-proj [direct-PR] - fixture for direct-PR mode (added 2026-07-01)
- local-proj [local-only] - fixture for local-only mode (added 2026-07-01)
EOF
}

# fm-brief.sh must exit 0 and produce a brief with no unreplaced shell
# metacharacter corruption for every ship delivery mode. This also guards
# against any *new* unescaped apostrophe or unbalanced quote later added to
# one of these DOD blocks, since a broken heredoc corrupts or empties the
# generated brief content, not just the script's own syntax.
test_ship_modes_generate_clean_briefs() {
  local home id mode brief status
  home="$TMP_ROOT/ship-home"
  write_registry "$home"

  for id_mode in "brief-nomistakes-a1:no-mistakes" "brief-directpr-a2:direct-PR" "brief-localonly-a3:local-only"; do
    id=${id_mode%%:*}
    mode=${id_mode##*:}
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode "$mode" >/dev/null 2>&1; status=$?
    expect_code 0 "$status" "fm-brief.sh $id --mode $mode should exit 0"
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$id: brief was not scaffolded"
    assert_grep "# Definition of done" "$brief" "$id: brief missing Definition of done section"
    grep -qx "Delivery contract: mode=$mode" "$brief" \
      || fail "$id: brief did not record its machine-readable delivery contract line"
    assert_grep "{TASK}" "$brief" "$id: brief missing the {TASK} placeholder"
    assert_grep "{FIRSTMATE_SPEC}" "$brief" "$id: brief missing the {FIRSTMATE_SPEC} placeholder"
    assert_grep "## Captain's intent" "$brief" "$id: brief missing Captain's intent subsection"
    assert_grep "## Firstmate spec" "$brief" "$id: brief missing Firstmate spec subsection"
    assert_grep 'never a bare number such as "PR 108"' "$brief" "$id: brief missing the full-PR-URL rule"
    assert_grep "mid-task \`working:\` line (including setup complete) is nonterminal" "$brief" \
      "$id: brief missing nonterminal working:/setup-complete gate protection"
    assert_no_grep "EOF" "$brief" "$id: brief leaked a heredoc EOF marker (unterminated heredoc)"
  done
  pass "fm-brief.sh: no-mistakes/direct-PR/local-only briefs generate cleanly"
}

# --forge forgejo is the Forgejo value of the project's registered forge binding
# (bin/fm-project-mode.sh --forge), passed at intake exactly like --mode. It
# names tea instead of gh-axi in the ship brief's forge-CLI rule and in the
# direct-PR Definition of done's own open-a-PR line, and it marks the delivery
# contract line so bin/fm-spawn.sh can check it against the registry. A brief
# with no --forge renders the unchanged gh-axi wording. The forge is a ship
# input only, and the closed set refuses anything else.
test_forge_selection_renders_correct_cli() {
  local home brief out rc
  home="$TMP_ROOT/forge-home"
  mkdir -p "$home/data"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-forge-default some-proj --mode direct-PR >/dev/null 2>&1 \
    || fail "a ship brief with no --forge should still scaffold"
  brief="$home/data/brief-forge-default/brief.md"
  assert_grep "3. Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations." "$brief" \
    "a brief with no --forge must render the exact pre-existing gh-axi Rule 3 line"
  assert_grep "browser operations. Use agent-desktop for desktop-app E2E tests" "$brief" \
    "a ship brief's Rule 3 must name agent-desktop for desktop-app E2E"
  assert_grep "escalate a denied grant to firstmate, never grant it yourself." "$brief" \
    "a ship brief's Rule 3 must escalate a denied macOS permission"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-forge-scout some-proj --scout >/dev/null 2>&1 \
    || fail "a scout brief should scaffold"
  assert_grep "3. Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations. Use agent-desktop for desktop-app E2E tests" "$home/data/brief-forge-scout/brief.md" \
    "a scout brief's Rule 3 must name agent-desktop for desktop-app E2E"
  # shellcheck disable=SC2016 # Backticks are literal generated brief text.
  assert_grep 'open a PR with `gh-axi`' "$brief" \
    "a direct-PR brief with no --forge must still tell the worker to open the PR with gh-axi"
  grep -qx "Delivery contract: mode=direct-PR" "$brief" \
    || fail "a brief with no --forge must keep the bare delivery contract line"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-forge-forgejo some-proj --mode direct-PR --forge forgejo >/dev/null 2>&1 \
    || fail "--forge forgejo should scaffold a direct-PR ship brief"
  brief="$home/data/brief-forge-forgejo/brief.md"
  assert_grep "3. Use tea for Forgejo operations and chrome-devtools-axi for browser operations." "$brief" \
    "--forge forgejo must render the tea Rule 3 line"
  assert_grep "browser operations. Use agent-desktop for desktop-app E2E tests" "$brief" \
    "--forge forgejo's Rule 3 must name agent-desktop for desktop-app E2E"
  # shellcheck disable=SC2016 # Backticks are literal generated brief text.
  assert_grep 'open a PR with `tea`' "$brief" \
    "--forge forgejo's direct-PR DOD must tell the worker to open the PR with tea"
  grep -qx "Delivery contract: mode=direct-PR forge=forgejo" "$brief" \
    || fail "--forge forgejo must mark the delivery contract line for the spawn's registry check"
  # shellcheck disable=SC2016 # Backticks and braces are literal generated brief text.
  assert_grep 'confirm it is not a draft (`tea api --repo <owner>/<repo> /repos/{owner}/{repo}/pulls/<number>` must show `draft` as false' "$brief" \
    "--forge forgejo's direct-PR DOD must read the draft state back with tea"
  # shellcheck disable=SC2016 # Backticks are literal generated brief text.
  assert_grep 'remove that prefix with `tea pulls edit <number>' "$brief" \
    "--forge forgejo's direct-PR DOD must clear a draft with tea"
  assert_no_grep 'gh-axi pr view' "$brief" \
    "--forge forgejo's direct-PR DOD must not send the worker to gh-axi for the draft read-back"
  assert_no_grep 'gh-axi pr ready' "$brief" \
    "--forge forgejo's direct-PR DOD must not send the worker to gh-axi to clear a draft"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-forge-nm some-proj --mode no-mistakes --forge forgejo >/dev/null 2>&1 \
    || fail "--forge forgejo should scaffold a no-mistakes ship brief"
  brief="$home/data/brief-forge-nm/brief.md"
  assert_grep "3. Use tea for Forgejo operations and chrome-devtools-axi for browser operations." "$brief" \
    "a no-mistakes --forge forgejo brief must render the tea Rule 3 line"
  grep -qx "Delivery contract: mode=no-mistakes forge=forgejo" "$brief" \
    || fail "a no-mistakes --forge forgejo brief must mark the delivery contract line"
  # shellcheck disable=SC2016 # Backticks and braces are literal generated brief text.
  assert_grep 'confirm it is not a draft (`tea api --repo <owner>/<repo> /repos/{owner}/{repo}/pulls/<number>` must show `draft` as false' "$brief" \
    "a no-mistakes --forge forgejo DOD must read the draft state back with tea"
  assert_no_grep 'gh-axi pr view' "$brief" \
    "a no-mistakes --forge forgejo DOD must not send the worker to gh-axi for the draft read-back"
  assert_no_grep 'gh-axi pr ready' "$brief" \
    "a no-mistakes --forge forgejo DOD must not send the worker to gh-axi to clear a draft"

  while IFS='|' read -r label args expect; do
    [ -n "$label" ] || continue
    # shellcheck disable=SC2086 # The row's arguments must split into words.
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-forge-bad some-proj $args 2>&1); rc=$?
    expect_code 1 "$rc" "$label must be refused"
    assert_contains "$out" "$expect" "$label was refused without its reason"
    [ ! -e "$home/data/brief-forge-bad/brief.md" ] || fail "$label left a brief behind"
  done <<'ROWS'
a value outside the closed set|--mode direct-PR --forge gitlab|expected none, gerrit, forgejo, or external
the removed github value|--mode direct-PR --forge github|expected none, gerrit, forgejo, or external
forgejo on local-only|--mode local-only --forge forgejo|cannot ship mode=local-only
a shape on forgejo|--mode direct-PR --forge forgejo --shape squash|--shape applies only with --forge gerrit
forgejo on a scout|--scout --forge forgejo|apply only to ship briefs
ROWS

  pass "fm-brief.sh: --forge forgejo names tea in Rule 3, the direct-PR DOD, and the draft read-back, marks the delivery contract, and the closed set refuses everything else"
}

# --forge external renders the external review rail from bin/fm-dod-lib.sh: a
# first rule that forbids every task push, the review-tool contract, and the
# home's adapter body. It is direct-PR only, carries no base branch, and needs
# config/external-review.md; an adapter that tries to carry its own delivery
# contract line is refused.
test_forge_external_renders_the_review_rail() {
  local home brief out rc
  home="$TMP_ROOT/forge-external-home"
  mkdir -p "$home/data" "$home/config"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-ext-noadapter some-proj --mode direct-PR --forge external 2>&1); rc=$?
  expect_code 1 "$rc" "--forge external without an adapter must be refused"
  assert_contains "$out" "external-review.md" "the missing-adapter refusal did not name the file"
  [ ! -e "$home/data/brief-ext-noadapter/brief.md" ] || fail "a refused external scaffold left a brief behind"

  printf '%s\n' 'Delivery contract: mode=direct-PR' > "$home/config/external-review.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-ext-contract some-proj --mode direct-PR --forge external 2>&1); rc=$?
  expect_code 1 "$rc" "an adapter carrying a delivery contract line must be refused"
  assert_contains "$out" "must not carry a 'Delivery contract: mode=' line" "the adapter contract refusal did not say why"

  # shellcheck disable=SC2016 # Backticks are literal adapter text.
  printf '%s\n' 'Run `review-tool upload --draft`.' > "$home/config/external-review.md"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-ext some-proj --mode direct-PR --forge external >/dev/null 2>&1 \
    || fail "--forge external should scaffold a direct-PR ship brief"
  brief="$home/data/brief-ext/brief.md"
  grep -qx "Delivery contract: mode=direct-PR forge=external" "$brief" \
    || fail "--forge external must mark the delivery contract line for the spawn's registry check"
  # shellcheck disable=SC2016 # Backticks are literal generated brief text.
  assert_grep '1. Never push to `origin`' "$brief" "--forge external must forbid the origin push in rule 1"
  assert_grep "Publish only through the review tool your Definition of done names" "$brief" \
    "--forge external must not send the worker to a forge CLI in rule 3"
  assert_grep "## Review tool instructions (home configuration)" "$brief" "--forge external must render the adapter section"
  assert_grep "review-tool upload --draft" "$brief" "--forge external must render the adapter body"
  assert_no_grep "personal backup remote" "$brief" "--forge external offered a backup nobody configured"

  printf 'backup\n' > "$home/config/external-review-backup"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-ext-backup some-proj --mode direct-PR --forge external >/dev/null 2>&1 \
    || fail "--forge external with a backup should scaffold"
  # shellcheck disable=SC2016 # Backticks are literal generated brief text.
  assert_grep '`git push backup HEAD:refs/heads/backup/brief-ext-backup`' "$home/data/brief-ext-backup/brief.md" \
    "--forge external with a backup must name the durable copy"

  while IFS='|' read -r label args expect; do
    [ -n "$label" ] || continue
    # shellcheck disable=SC2086 # The row's arguments must split into words.
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-ext-bad some-proj $args 2>&1); rc=$?
    expect_code 1 "$rc" "$label must be refused"
    assert_contains "$out" "$expect" "$label was refused without its reason"
    [ ! -e "$home/data/brief-ext-bad/brief.md" ] || fail "$label left a brief behind"
  done <<'ROWS'
external on no-mistakes|--mode no-mistakes --forge external|ships direct-PR only for now
external on local-only|--mode local-only --forge external|cannot ship mode=local-only
external with a base branch|--mode direct-PR --forge external --base-branch release|not supported on forge=external
ROWS
  pass "fm-brief.sh: --forge external renders the no-push rule, the review contract, and the adapter, and refuses every impossible shape"
}

# A ship task's delivery mode is firstmate's per-task decision, so a missing or
# unusable value must stop the scaffold instead of silently defaulting. The
# no-mistakes-prod-only row is the conditional registry policy: it is never a task
# mode, and its refusal must say to classify the task's surface first.
test_ship_mode_is_required_and_closed_set() {
  local home id out status label flag expect
  home="$TMP_ROOT/mode-required-home"
  mkdir -p "$home/data"
  id=0
  while IFS='|' read -r label flag expect; do
    [ -n "$label" ] || continue
    id=$((id + 1))
    # shellcheck disable=SC2086  # flag is an intentional word-split arg list (may be empty)
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-required-$id" some-proj $flag 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected a non-zero exit"
    assert_contains "$out" "$expect" "$label: refusal did not explain the contract"
    assert_absent "$home/data/brief-required-$id/brief.md" "$label: refused scaffold still wrote a brief"
  done <<'ROWS'
missing --mode||ship briefs require --mode
empty --mode value|--mode|requires a value
unknown mode value|--mode nope|must be one of no-mistakes, direct-PR, local-only
conditional policy is not a task mode|--mode no-mistakes-prod-only|classify this task's surface
ROWS
  pass "fm-brief.sh: ship --mode is required and closed-set validated"
}

# The registry is the captain's standing posture, not this task's answer: the
# scaffold must follow the explicit flag even when the project is registered
# with a different mode, and must not consult the registry at all.
test_ship_mode_is_explicit_not_registry() {
  local home brief
  home="$TMP_ROOT/explicit-over-registry-home"
  write_registry "$home"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-explicit-a5 direct-proj --mode no-mistakes >/dev/null 2>&1 \
    || fail "explicit no-mistakes brief on a direct-PR project should scaffold"
  brief="$home/data/brief-explicit-a5/brief.md"
  grep -qx "Delivery contract: mode=no-mistakes" "$brief" \
    || fail "registered direct-PR posture overrode the explicit --mode"
  assert_grep "start validation yourself in the same turn" "$brief" \
    "explicit no-mistakes brief did not render the pipeline definition of done"
  # The worker starts its own run: no rendered no-mistakes variant leaves it
  # waiting for a firstmate go after the implementation commit.
  local variant
  for variant in "" "--pr manual" "--forge gerrit"; do
    # shellcheck disable=SC2086 # the variant is a deliberate word list
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-selfstart-${variant//[^a-z]/}" direct-proj --mode no-mistakes $variant >/dev/null 2>&1 \
      || fail "no-mistakes brief (${variant:-default}) should scaffold"
    brief="$home/data/brief-selfstart-${variant//[^a-z]/}/brief.md"
    assert_grep "without stopping or waiting for firstmate, start validation yourself" "$brief" \
      "no-mistakes brief (${variant:-default}) did not hand validation to the worker"
    assert_no_grep "Firstmate will then instruct you to run /no-mistakes" "$brief" \
      "no-mistakes brief (${variant:-default}) still tells the worker to wait for a go"
    # shellcheck disable=SC2016 # the backticks are literal brief text
    assert_no_grep 'append `done [at=<epoch>]: {summary}` to the status file and stop' "$brief" \
      "no-mistakes brief (${variant:-default}) still stops on a pre-validation done"
  done
  brief="$home/data/brief-explicit-a5/brief.md"

  # An unregistered project is not a blocker either, because nothing is looked up.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-explicit-a6 never-registered --mode local-only >/dev/null 2>&1 \
    || fail "unregistered project should still scaffold from the explicit mode"
  grep -qx "Delivery contract: mode=local-only" "$home/data/brief-explicit-a6/brief.md" \
    || fail "unregistered project did not honour the explicit --mode"
  pass "fm-brief.sh: the explicit ship mode wins over the registered posture"
}

# yolo is firstmate's merge authority and never reaches the worker, and a scout
# or charter carries no delivery contract. Each must refuse rather than accept and
# discard the flag, which would look recorded but change nothing.
test_delivery_flags_are_refused_where_they_do_not_apply() {
  local home out status label args expect
  home="$TMP_ROOT/refused-flags-home"
  mkdir -p "$home/data"
  while IFS='|' read -r label args expect; do
    [ -n "$label" ] || continue
    # shellcheck disable=SC2086  # args is an intentional word-split arg list
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" $args 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected a non-zero exit"
    assert_contains "$out" "$expect" "$label: refusal did not explain why"
  done <<'ROWS'
yolo on a ship brief|brief-refused-b1 some-proj --mode direct-PR --yolo on|--yolo is not a brief input
yolo=value form on a ship brief|brief-refused-b2 some-proj --mode direct-PR --yolo=off|--yolo is not a brief input
mode on a scout brief|brief-refused-b3 some-proj --scout --mode direct-PR|--mode applies only to ship briefs
mode on a secondmate charter|brief-refused-b4 --secondmate --no-projects --mode no-mistakes|--mode applies only to ship briefs
ROWS
  pass "fm-brief.sh: --yolo and scout/secondmate --mode are refused, never silently dropped"
}

test_faster_paths_use_configured_authority_without_stacked_review() {
  local home id brief
  home="$TMP_ROOT/configured-authority-home"
  write_registry "$home"
  id="brief-direct-authority-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj --mode direct-PR >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "The configured merge authority decides whether to merge the PR; firstmate relays the outcome." "$brief" \
    "direct-PR brief lost configured merge authority"
  assert_no_grep "The captain reviews and merges the PR" "$brief" \
    "direct-PR brief hard-coded captain-only authority"
  id="brief-local-authority-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" local-proj --mode local-only >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "The configured merge authority approves the ready branch, then firstmate merges it into local \`main\` through the guarded fast-forward path." "$brief" \
    "local-only brief lost configured merge authority and guarded landing"
  assert_no_grep "The captain approves the ready branch" "$brief" \
    "local-only brief hard-coded captain-only authority"
  assert_no_grep "Firstmate then reviews your branch diff" "$brief" \
    "local-only brief retained a personal review stacked on the selected delivery path"
  assert_no_grep "pass \`--intent\` as only this brief's \`## Captain's intent\`" "$home/data/$id/brief.md" \
    "local-only brief must not include the no-mistakes --intent contract"
  id="brief-direct-intent-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj --mode direct-PR >/dev/null 2>&1
  assert_no_grep "pass \`--intent\` as only this brief's \`## Captain's intent\`" "$home/data/$id/brief.md" \
    "direct-PR brief must not include the no-mistakes --intent contract"
  pass "fm-brief.sh: faster paths use configured authority without stacked review"
}

# A PR-based ship must not report done on a draft, which cannot be merged; a
# lane that deliberately holds a draft declares a wait instead. local-only opens
# no PR, so it must not carry the requirement.
test_pr_based_dod_requires_non_draft() {
  local home mode id brief
  home="$TMP_ROOT/draft-dod-home"
  mkdir -p "$home/data"
  for mode in no-mistakes direct-PR local-only; do
    id="brief-draft-$mode"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode "$mode" >/dev/null 2>&1
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$mode: brief was not scaffolded"
    if [ "$mode" = local-only ]; then
      assert_no_grep "isDraft" "$brief" "$mode: a branch-only delivery must not require a non-draft PR"
      continue
    fi
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'confirm it is not a draft (`gh-axi pr view <number>` must print `draft: no`' "$brief" \
      "$mode: done must require reading the PR back from the forge as non-draft"
    # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
    assert_grep 'mark it ready with `gh-axi pr ready <number>`' "$brief" \
      "$mode: a draft must be marked ready before done"
    assert_grep "If you deliberately keep the PR a draft, append \`paused" "$brief" \
      "$mode: a deliberate draft must declare a wait instead of done"
  done
  pass "fm-brief.sh: PR-based done requires a non-draft PR; a deliberate draft declares a wait"
}

# Pin the specific line the bug lived on: the no-mistakes DOD's no-mistakes
# reference must render as plain prose with no dangling apostrophe artifact.
test_no_mistakes_dod_wording() {
  local home id brief spelling
  home="$TMP_ROOT/wording-home"
  mkdir -p "$home/data"
  id="brief-wording-b1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  for spelling in 'Captain:' "Captain's words:" "Captain's ask:" "Captain's intent:" 'Captain,'; do
    assert_no_grep "$spelling" "$brief" "rendered intent contract still teaches operator-address labels"
  done
  assert_grep '[captain]' "$brief" "rendered intent contract must explain the neutral legacy provenance marker"
  assert_grep "no-mistakes itself provides for the mechanics" "$brief" \
    "no-mistakes DOD lost its guidance-reference sentence"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep '`no-mistakes axi run --help`' "$brief" \
    "no-mistakes DOD must render literal backticks around the help command"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep '`help`' "$brief" \
    "no-mistakes DOD must render literal backticks around help"
  assert_grep "pass \`--intent\` as only this brief's \`## Captain's intent\`" "$brief" \
    "no-mistakes DOD must require --intent to be the Captain's intent subsection"
  assert_grep "plus any later words the captain actually said" "$brief" \
    "no-mistakes DOD must allow later captain words in --intent"
  assert_grep "Do not include \`## Firstmate spec\`" "$brief" \
    "no-mistakes DOD must keep Firstmate spec out of --intent"
  assert_grep "or your own decisions and tradeoffs" "$brief" \
    "no-mistakes DOD must keep worker tradeoffs out of --intent"
  assert_grep "This replaces the no-mistakes skill's advice to enrich \`--intent\`" "$brief" \
    "no-mistakes DOD must override the external skill's enrich-with-decisions guidance"
  # A bare reference cannot preserve the captain's ask, so the rendered DOD states
  # the self-sufficiency rule and requires referenced material to be resolved into
  # its substance.
  assert_grep "The \`--intent\` string you pass must be self-sufficient" "$brief" \
    "no-mistakes DOD must require a self-sufficient --intent string"
  assert_grep "write the substance of the referenced items into \`--intent\`" "$brief" \
    "no-mistakes DOD must tell the worker to resolve report, decision, and PR references into substance"

  # The --yes ban is a fleet-wide prohibition, not a preference, and it must not
  # claim an enforcement the tool does not provide: this is instruction only.
  assert_grep "NEVER pass \`--yes\` (or \`-y\`) to \`no-mistakes axi run\` or \`no-mistakes axi respond\`. It is banned fleet-wide." "$brief" \
    "no-mistakes DOD must state the --yes ban as a prohibition"
  assert_grep "answering your own ask-user finding is a hard rule violation" "$brief" \
    "no-mistakes DOD must say why --yes is banned"
  assert_no_grep "Avoid \`--yes\`" "$brief" \
    "no-mistakes DOD still states the --yes ban as a preference"
  assert_no_grep "no-mistakes refuses" "$brief" \
    "no-mistakes DOD must not claim the tool itself refuses --yes"
  pass "fm-brief.sh: no-mistakes DOD keeps its apostrophe prose and bans --yes outright"
}

# The green-PR report must not depend on a status poll: `axi status` never
# reports `checks-passed` while the ci step monitors the PR for merge, so a
# worker told to wait on it for the next gate or outcome never learned its PR
# went green (2026-09-22, PR #5317). The rendered DOD must make the drive
# call's own return the green signal and reattach after a bounded return.
test_no_mistakes_dod_green_detection() {
  local home id brief
  home="$TMP_ROOT/green-detection-home"
  mkdir -p "$home/data"
  id="brief-green-b1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  assert_grep "Only a drive call's return reports the green PR" "$brief" \
    "no-mistakes DOD must make the drive call's return the green signal"
  assert_grep "never reports \`checks-passed\` while the ci step is still monitoring the PR for merge" "$brief" \
    "no-mistakes DOD must say axi status cannot show a green PR in merge monitoring"
  assert_grep "never wait on a status poll for the next gate or outcome" "$brief" \
    "no-mistakes DOD must forbid waiting on a status poll"
  assert_grep 'listener reattaches routine elapsed holds' "$brief" \
    'no-mistakes DOD must assign reattachment to the completion listener'
  assert_grep 'handle any gate or outcome it already returned' "$brief" \
    'no-mistakes DOD must handle an already-ready return immediately'
  assert_no_grep "poll \`no-mistakes axi status\` from a separate call" "$brief" \
    "no-mistakes DOD still makes a status poll the wait for the next gate or outcome"
  pass "fm-brief.sh: no-mistakes DOD detects a green PR from the drive call, not a status poll"
}

# A one-second drive budget can expire before `respond` is even sent, and both
# pre- and post-submission expiry print the same elapsed error, so every
# no-mistakes variant must ask for a longer wait, call the elapsed return
# normal, and tell the two reattach cases apart by the help line.
test_no_mistakes_dod_drive_wait_budget() {
  local home id brief variant
  home="$TMP_ROOT/drive-wait-home"
  mkdir -p "$home/data"
  for variant in default:--mode:no-mistakes manual:--pr:manual gerrit:--forge:gerrit; do
    id="brief-drive-wait-${variant%%:*}"
    case "$variant" in
      default*) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1 ;;
      manual*) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes --pr manual >/dev/null 2>&1 ;;
      gerrit*) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes --forge gerrit >/dev/null 2>&1 ;;
    esac
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$variant brief was not scaffolded"
    assert_grep "answer a gate with \`--wait 60s\`, never shorter" "$brief" \
      "$variant no-mistakes DOD must ask for a 60s drive wait"
    assert_no_grep '--wait 1s' "$brief" \
      "$variant no-mistakes DOD still asks for a one-second drive wait"
    assert_grep 'elapsed` with exit 1 is the normal return while the run works, not a failure or an obstacle' "$brief" \
      "$variant no-mistakes DOD must call the elapsed return expected"
    assert_grep "If its help says to re-run \`no-mistakes axi run\`, the response was recorded" "$brief" \
      "$variant no-mistakes DOD must name the after-submission reattach case"
    assert_grep "If its help says to re-run \`no-mistakes axi respond\`, nothing was sent" "$brief" \
      "$variant no-mistakes DOD must name the before-submission reattach case"
    assert_grep 'that the same gate is still parked, then send the same response again' "$brief" \
      "$variant no-mistakes DOD must resend only after confirming the gate is still parked"
  done
  pass "fm-brief.sh: no-mistakes DOD asks for a 60s drive wait and tells the elapsed-return cases apart"
}

# The shared-infrastructure rule reaches ship and scout briefs alike; it must
# not claim a timed-out `respond` was already accepted, because a call can
# expire before it sends, and must send the reader to `axi status` instead.
test_shared_infra_rule_does_not_assume_respond_accepted() {
  local home id brief kind
  home="$TMP_ROOT/shared-infra-respond-home"
  mkdir -p "$home/data"
  for kind in ship scout; do
    id="brief-infra-respond-$kind"
    if [ "$kind" = ship ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --scout >/dev/null 2>&1
    fi
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$kind brief was not scaffolded"
    assert_no_grep "accepts \`respond\` immediately" "$brief" \
      "$kind brief still claims the daemon accepts respond immediately"
    assert_grep 'if it is still parked at the same gate, your response was never taken, so answer it' "$brief" \
      "$kind brief must tell a worker to answer a still-parked gate"
    assert_grep "\`no-mistakes axi status\` shows whether a response is still owed (gate still parked) or" "$brief" \
      "$kind brief must send the reader to axi status to learn what is owed"
  done
  pass "fm-brief.sh: shared-infrastructure rule sends a timed-out respond to axi status, not an acceptance assumption"
}

# Repeat runs, not single runs, are the validation overhead: a worker that fixes
# one finding per round, pushes each follow-up fix as its own run, or rewrites a
# validated head pays a full review again each time. Every no-mistakes variant
# renders the convergence lines; a mode without the pipeline renders none.
test_no_mistakes_dod_convergence_lines() {
  local home id brief variant
  home="$TMP_ROOT/convergence-home"
  mkdir -p "$home/data"
  for variant in default:--mode:no-mistakes manual:--pr:manual gerrit:--forge:gerrit; do
    id="brief-converge-${variant%%:*}"
    case "$variant" in
      default*) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1 ;;
      manual*) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes --pr manual >/dev/null 2>&1 ;;
      gerrit*) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes --forge gerrit >/dev/null 2>&1 ;;
    esac
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$variant brief was not scaffolded"
    assert_grep "run the repository's own lint command" "$brief" \
      "$variant no-mistakes DOD must require a lint preflight before each run"
    assert_grep "the targeted tests that cover your change, sending any heavy suite through the machine-wide test line" "$brief" \
      "$variant no-mistakes DOD must require targeted tests, heavy ones through the test line"
    assert_grep "never replaces, skips, or narrows a pipeline step, and the gate still runs in full" "$brief" \
      "$variant no-mistakes DOD must keep the full gate after the preflight"
    assert_grep "no-mistakes axi respond --action fix --findings <ids to fix> --ignore <ids to decline>\` call, so one fix round covers them all" "$brief" \
      "$variant no-mistakes DOD must answer every fix-gate finding in one round"
    assert_grep "firstmate's decision then returns one exact response command that covers every finding" "$brief" \
      "$variant no-mistakes DOD must fold ask-user and other findings into one round"
    assert_grep "end that file with one line \`other: fix=<ids> decline=<ids>\`" "$brief" \
      "$variant no-mistakes DOD must record the worker's choice for non-ask-user findings"
    assert_grep "The one exception is a captain-ordered supersession that firstmate steers you through" "$brief" \
      "$variant no-mistakes DOD must carve the supersession sequence out of commit-on-top"
    assert_grep "commit on top of it, never rebase, amend, squash, reset, or force-push it" "$brief" \
      "$variant no-mistakes DOD must keep follow-up work on top of a validated head"
    assert_grep "before you start one run for all of them, not one run per fix" "$brief" \
      "$variant no-mistakes DOD must batch follow-up fixes into one run"
    assert_grep "every decision the captain already made on this task, in the captain's words" "$brief" \
      "$variant no-mistakes DOD must carry settled captain decisions into --intent"
    assert_grep "a decision made by firstmate or by you is still not captain intent" "$brief" \
      "$variant no-mistakes DOD must keep non-captain decisions out of --intent"
  done
  id="brief-converge-direct"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode direct-PR >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "direct-PR brief was not scaffolded"
  assert_no_grep "one fix round covers them all" "$brief" \
    "direct-PR brief must not render no-mistakes gate convergence lines"
  pass "fm-brief.sh: every no-mistakes DOD renders the run-convergence lines"
}

test_ask_user_escalation_format() {
  local home id brief mode other_id other_brief
  home="$TMP_ROOT/ask-user-home"
  mkdir -p "$home/data"
  id="brief-ask-user-d1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"

  # A no-mistakes ask-user gate must escalate its ask-user findings as one status
  # event plus one verbatim findings snapshot file, using that same shape even
  # for a single finding, never paraphrased into the status line.
  assert_grep "escalate all ask-user findings as one event plus one snapshot file" "$brief" \
    "ship rule 6 lost the one-event-plus-snapshot-file ask-user contract"
  assert_grep "using that same shape even when the gate holds only a single ask-user finding" "$brief" \
    "ship rule 6 must require the same shape for a single finding"
  assert_grep "write only the ask-user findings, verbatim and unparaphrased (id, severity, file, line, description, authority)" "$brief" \
    "ship rule 6 must limit the verbatim axi slice to ask-user findings"
  # shellcheck disable=SC2016  # single quotes are deliberate: backticks and the key/findings/file tokens must stay literal
  assert_grep 'needs-decision [at=<epoch>] [key=nm-<run>-<step>]: ask-user findings=<id1>,<id2>,... file='"$home/data/$id/nm-<run>-findings.txt" "$brief" \
    "ship rule 6 must render the exact needs-decision ask-user status line"
  assert_grep "$home/data/$id/nm-<run>-findings.txt" "$brief" \
    "ship rule 6 must point the snapshot file under this task's own data directory"
  assert_grep "The status line only points at the file; it never restates or summarizes a finding's content." "$brief" \
    "ship rule 6 must forbid paraphrasing ask-user findings into the status line"

  # The DOD's own ask-user paragraph must point back at rule 6's format
  # (one-owner rule) rather than restating or bare-citing it.
  assert_grep "escalate to firstmate using rule 6's ask-user format" "$brief" \
    "no-mistakes DOD ask-user paragraph must point at rule 6's format instead of a bare citation"
  assert_no_grep "escalate to firstmate (rule 6) and stop." "$brief" \
    "no-mistakes DOD ask-user paragraph still uses the old bare rule-6 pointer"

  other_id="brief-no-ask-user-scout"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$other_id" some-proj --scout >/dev/null 2>&1
  other_brief="$home/data/$other_id/brief.md"
  assert_no_grep "destructive actions, ask-user findings" "$other_brief" \
    "scout brief received a no-mistakes-only decision case"

  for mode in direct-PR local-only; do
    other_id="brief-no-ask-user-$(printf '%s' "$mode" | tr '[:upper:]' '[:lower:]')"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$other_id" some-proj --mode "$mode" >/dev/null 2>&1
    other_brief="$home/data/$other_id/brief.md"
    assert_no_grep "nm-<run>-findings.txt" "$other_brief" \
      "$mode brief received a no-mistakes-only escalation format"
    assert_no_grep "destructive actions, ask-user findings" "$other_brief" \
      "$mode brief received a no-mistakes-only decision case"
  done

  pass "fm-brief.sh: no-mistakes ask-user findings use one event plus a verbatim snapshot"
}

# The project-memory section bounds crewmate edits of a project's AGENTS.md or
# CLAUDE.md to corrections of factually wrong information - including wrong
# information the task itself introduced - and never invites additions of
# missing knowledge, because those files tax every agent session of the project.
test_ship_project_memory_wording() {
  local home id brief
  home="$TMP_ROOT/project-memory-home"
  mkdir -p "$home/data"
  id="brief-memory-c1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  assert_grep "loaded into every agent session" "$brief" \
    "project-memory contract lost the per-session cost rationale"
  assert_grep "only to correct information that is factually wrong" "$brief" \
    "project-memory contract lost the corrections-only bound"
  assert_grep "including information your own change made wrong" "$brief" \
    "project-memory contract lost the self-inflicted correction case"
  assert_grep "never to add knowledge because it is missing" "$brief" \
    "project-memory contract still permits additions of missing knowledge"
  assert_no_grep "if this task produced durable project-intrinsic knowledge" "$brief" \
    "project-memory contract still invites additions for durable knowledge"
  assert_grep "A correction edits only the wrong text: do not run \`$ROOT/bin/fm-ensure-agents-md.sh\`" "$brief" \
    "project-memory contract no longer forbids the ensure helper on a correction"
  pass "fm-brief.sh: ship project-memory wording bounds edits to corrections of wrong information"
}

test_herdr_lab_contract_is_explicit_and_complete() {
  local home id brief
  home="$TMP_ROOT/herdr-lab-home"
  mkdir -p "$home/data"
  id="brief-herdr-lab-d1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes --herdr-lab >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "Herdr lab brief was not scaffolded"
  assert_grep "# Herdr isolation - HARD SAFETY CONTRACT" "$brief" \
    "Herdr lab brief missing its hard safety contract"
  assert_grep "HERDR_LAB_HELPER='$ROOT/bin/fm-herdr-lab.sh'" "$brief" \
    "Herdr lab brief must bind the absolute Firstmate helper path"
  assert_grep "HERDR_LAB_SESSION=\$(\"\$HERDR_LAB_HELPER\" name $id)" "$brief" \
    "Herdr lab brief missing helper-owned session naming"
  assert_grep "\"\$HERDR_LAB_HELPER\" provision \"\$HERDR_LAB_SESSION\"" "$brief" \
    "Herdr lab brief missing helper-owned provisioning"
  assert_grep "\"\$HERDR_LAB_HELPER\" teardown \"\$HERDR_LAB_SESSION\"" "$brief" \
    "Herdr lab brief missing helper-owned teardown"
  assert_grep "required \`--session \"\$HERDR_LAB_SESSION\"\` as a Herdr option, before any \`--\` delimiter" "$brief" \
    "Herdr lab brief missing the per-call session option contract"
  assert_grep "direct \`herdr server stop\`" "$brief" \
    "Herdr lab brief missing the forbidden server-global command list"
  # shellcheck disable=SC2016 # literal backticks are matched verbatim
  assert_grep 'See the `bin/fm-herdr-lab.sh` header for the fleet-state tripwire and `FM_HERDR_LAB_FLEET_SESSION` rule.' "$brief" \
    "Herdr lab brief missing the tripwire owner pointer"
  assert_grep "A missing, stopped, or changed fleet session is a hard tripwire failure" "$brief" \
    "Herdr lab brief missing the hard tripwire failure guidance"
  assert_no_grep "Herdr lifecycle declaration - NOT ENABLED" "$brief" \
    "Herdr lab brief retained the unguarded declaration"
  pass "fm-brief.sh: --herdr-lab emits the complete hard safety contract"
}

test_herdr_lab_contract_quotes_foreign_firstmate_path() {
  local home id brief foreign_root helper
  home="$TMP_ROOT/herdr-lab-foreign-home"
  foreign_root="$TMP_ROOT/firstmate helper's root"
  mkdir -p "$home/data"
  id="brief-herdr-lab-foreign-d2"
  helper=$(printf '%s' "$foreign_root/bin/fm-herdr-lab.sh" | sed "s/'/'\\\\''/g")
  helper="'$helper'"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$foreign_root" "$ROOT/bin/fm-brief.sh" "$id" foreign --scout --herdr-lab >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "HERDR_LAB_HELPER=$helper" "$brief" \
    "Herdr lab brief must shell-quote an absolute Firstmate helper path"
  assert_no_grep "bin/fm-herdr-lab.sh name $id" "$brief" \
    "Herdr lab brief must not invoke a worktree-relative helper"
  pass "fm-brief.sh: --herdr-lab uses its quoted Firstmate-owned helper path"
}

test_herdr_lab_omission_is_loud_for_ship_and_scout() {
  local home id brief
  home="$TMP_ROOT/herdr-gate-home"
  mkdir -p "$home/data"
  for kind in ship scout; do
    id="brief-herdr-gate-$kind"
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
    fi
    brief="$home/data/$id/brief.md"
    assert_grep "# Herdr lifecycle declaration - NOT ENABLED" "$brief" \
      "$kind brief silently omitted the Herdr declaration"
    assert_grep "regenerate the brief with \`--herdr-lab\` before dispatch" "$brief" \
      "$kind brief missing the fail-visible regeneration instruction"
  done
  pass "fm-brief.sh: ship and scout scaffolds make omitted Herdr intent fail-visible"
}

# Regression (issue #2575): AGENTS.md section 11 and this script's own help tell
# firstmate to fill `{TASK}` and `{FIRSTMATE_SPEC}`. The unguarded Herdr gate used
# to quote `{TASK}` in its own prose, so that documented global replace spliced
# the whole task body into the middle of the gate's sentence - silently
# destroying the one contract that exists precisely because the scaffold cannot
# see the task text. Each placeholder must exist only at its genuine fill site,
# so the documented fill leaves the gate intact and each body appears once.
test_documented_global_replace_leaves_the_herdr_gate_intact() {
  local home id brief kind count content filled body spec
  home="$TMP_ROOT/task-fill-site-home"
  mkdir -p "$home/data"
  body='Restart the herdr session, then profile it'
  spec='Use the isolated lab helper for every lifecycle call'
  for kind in ship scout; do
    id="brief-fill-site-$kind"
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
    fi
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$kind brief was not scaffolded"
    count=$(grep -c -F '{TASK}' "$brief")
    [ "$count" = 1 ] \
      || fail "$kind brief must carry exactly one {TASK} fill site, found $count"
    count=$(grep -c -F '{FIRSTMATE_SPEC}' "$brief")
    [ "$count" = 1 ] \
      || fail "$kind brief must carry exactly one {FIRSTMATE_SPEC} fill site, found $count"
    content=$(cat "$brief")
    filled=${content//'{TASK}'/$body}
    filled=${filled//'{FIRSTMATE_SPEC}'/$spec}
    count=$(printf '%s\n' "$filled" | grep -c -F "$body")
    [ "$count" = 1 ] \
      || fail "$kind brief: the documented {TASK} replace duplicated the intent body $count times"
    count=$(printf '%s\n' "$filled" | grep -c -F "$spec")
    [ "$count" = 1 ] \
      || fail "$kind brief: the {FIRSTMATE_SPEC} replace duplicated the spec body $count times"
    printf '%s\n' "$filled" | grep -qF 'this scaffold cannot inspect the task text' \
      || fail "$kind brief: the Herdr safety gate did not survive the documented fill"
  done
  pass "fm-brief.sh: the documented {TASK} and {FIRSTMATE_SPEC} fills cannot corrupt the Herdr safety gate"
}

test_secondmate_no_projects_charter() {
  local home brief status
  home="$TMP_ROOT/no-projects-home"
  mkdir -p "$home/data"

  # The deliberate --no-projects signal scaffolds a valid project-less charter for
  # a domain whose subject is the firstmate repo itself (no clones needed).
  FM_HOME="$home" FM_SECONDMATE_CHARTER='firstmate self-development' \
    FM_SECONDMATE_SCOPE='firstmate repo work' \
    "$ROOT/bin/fm-brief.sh" fdev --secondmate --no-projects >/dev/null 2>&1; status=$?
  expect_code 0 "$status" "--no-projects secondmate brief should exit 0"
  brief="$home/data/fdev/brief.md"
  assert_present "$brief" "project-less charter was not scaffolded"
  assert_grep "# Project clones" "$brief" "project-less charter dropped the Project clones heading"
  assert_grep "None. This is a project-less domain" "$brief" \
    "project-less charter did not render a sensible no-clones note"
  assert_grep "its crews take pooled worktrees of that repo" "$brief" \
    "project-less charter operating model lost the pooled-worktree note"
  assert_no_grep "The projects above are local clones" "$brief" \
    "project-less charter kept the with-projects operating-model line"
  assert_grep '# The captain and the parent channel' "$brief" \
    "secondmate charter lost the parent-channel section"
  assert_grep 'Nobody reads this chat' "$brief" \
    "secondmate charter no longer says the chat is unread"
  assert_grep 'in this home it IS the captain' "$brief" \
    "secondmate charter no longer names the parent channel as the captain"
  assert_grep 'working [key=<work-slug>]' "$brief" \
    "secondmate charter did not key material routed-work phases"
  assert_grep 'resolved [key=<work-slug>]' "$brief" \
    "secondmate charter did not close a quietly ended routed-work phase"
  assert_grep 'use the same key on its later' "$brief" \
    "secondmate charter did not supersede working phases with later states"
  assert_grep 'as soon as its dispatch or established answer and its correlated parent line exist' "$brief" \
    "secondmate charter lost the acknowledge-on-dispatch rule"
  assert_grep 'never leave a waiting record unacknowledged for more than 5 minutes' "$brief" \
    "secondmate charter lost the acknowledgement bound"
  assert_grep 'Keep each of your own foreground waits and polls to 60 seconds or less' "$brief" \
    "secondmate charter lost the own-wait bound"
  if grep -nE '^-[[:space:]]*$' "$brief" >/dev/null; then
    fail "project-less charter left a stray empty project bullet"
  fi

  # Accidental omission (no projects, no signal) still fails loudly, writing nothing.
  FM_HOME="$home" FM_SECONDMATE_CHARTER='x' "$ROOT/bin/fm-brief.sh" oops --secondmate >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "secondmate brief with no projects and no --no-projects must fail"
  assert_absent "$home/data/oops/brief.md" "loud-failure secondmate brief still wrote a file"

  # --no-projects is mutually exclusive with a project list.
  FM_HOME="$home" FM_SECONDMATE_CHARTER='x' "$ROOT/bin/fm-brief.sh" oops2 --secondmate --no-projects alpha >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "--no-projects combined with a project list must fail"

  # --no-projects applies only to secondmate charters, never a ship/scout brief.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" oops3 somerepo --no-projects >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "--no-projects on a ship brief must fail"

  pass "fm-brief.sh: --no-projects scaffolds a project-less charter and guards misuse"
}

test_secondmate_marked_request_reporting_contract() {
  local home brief
  home="$TMP_ROOT/marked-request-reporting-home"
  mkdir -p "$home/data"
  FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=paused \
    FM_SECONDMATE_CHARTER='Handle routed domain work.' \
    "$ROOT/bin/fm-brief.sh" marked-request-reporting --secondmate --no-projects >/dev/null 2>&1
  brief="$home/data/marked-request-reporting/brief.md"

  assert_grep 'A marked request for new work requires one correlated dispatch answer in the same handling turn' "$brief" \
    "secondmate charter did not require prompt correlated dispatch"
  assert_grep 'include that exact token in your same-turn parent status answer' "$brief" \
    "secondmate answer did not identify the marked request"
  # shellcheck disable=SC2016 # Backticks are literal generated brief text.
  assert_grep 'For new work, make that answer a dispatch report naming the crew task: `working [corr=<id>] [key=<work-slug>] [at=<epoch>]: dispatched <crew task>`.' "$brief" \
    "secondmate dispatch did not identify its crew task"
  assert_grep "The pending-reply guard closes on that dispatch answer; report the crew's finished deliverable separately when it lands." "$brief" \
    "secondmate charter confused intake correlation with outcome delivery"
  assert_grep 'The dispatch report is the acknowledgement; do not add a separate generic receipt' "$brief" \
    "secondmate charter did not make dispatch the acknowledgement"
  assert_grep 'Never do investigation, coding, review, or long waits in your own turn' "$brief" \
    "secondmate charter still permits substantive work to block its own turn"
  assert_grep 'Report every finished report, review, ready PR, and merge to the parent channel immediately' "$brief" \
    "secondmate charter did not require every finished deliverable to reach the parent"
  assert_grep "Never append a generic \`working:\` line merely to acknowledge receipt or announce that a marked request has started; the correlated dispatch answer naming its crew task is the only intake \`working\` line." "$brief" \
    "secondmate charter did not forbid a generic working acknowledgement"
  assert_no_grep "Give every routed-work phase a stable key: open it with \`working" "$brief" \
    "secondmate charter retained the unconditional working opener"
  assert_grep 'When a routed-work phase has a supervisor-actionable material change worth reporting under the rule above' "$brief" \
    "secondmate charter did not limit keyed phases to reportable material changes"
  assert_grep "If its first reportable event is \`working [key=<work-slug>]: {material phase}\`" "$brief" \
    "secondmate charter lost keyed working syntax for a reportable material phase"
  assert_grep "use the same key on its later \`paused\`, \`done\`, \`failed\`, \`needs-decision\`, or \`blocked\` event" "$brief" \
    "secondmate charter lost same-key closure for a reportable material phase"
  assert_grep 'resolved [key=<work-slug>]' "$brief" \
    "secondmate charter lost resolved closure for a keyed material phase"

  assert_grep 'bin/fm-secondmate-report.sh <verb> <corr_id> <note>' "$brief" \
    "secondmate charter lost the mechanical helper invocation"
  assert_grep 'do not pass a status path' "$brief" \
    "secondmate charter still tells the mate to pass a hand path to the helper"
  assert_grep 'For a terse result, a status line is the whole answer.' "$brief" \
    "secondmate charter lost terse result reporting"
  assert_grep 'append a status line that points to that doc' "$brief" \
    "secondmate charter lost detailed document pointers"
  assert_grep 'Report only true captain-relevant outcomes or a declared external wait' "$brief" \
    "secondmate charter lost declared external waits"
  assert_grep 'a captain decision, a real blocker, a failure, work ready for review, or work you landed' "$brief" \
    "secondmate charter lost decisions, blockers, failures, ready outcomes, or landed work"
  # Under standing merge authority nothing is ever "ready for review", so the
  # landed merge is the trigger a charter without this line silently omits.
  assert_grep 'a merge you performed yourself under standing merge authority and one the captain merged on the forge' "$brief" \
    "secondmate charter did not name a landed merge as a reporting trigger"
  assert_grep 'States: working, needs-decision, blocked, paused, done, failed.' "$brief" \
    "secondmate charter changed the preserved status vocabulary"
  pass "fm-brief.sh: marked requests report dispatch and finishes without generic acknowledgements"
}

test_secondmate_directory_paths_are_absolute_and_output_is_stable() {
  local root home data_override state_override brief baseline err status
  root="$TMP_ROOT/relative-directory-inputs"
  mkdir -p "$root"
  root=$(cd "$root" && pwd -P)
  home="$root/home"
  data_override="$root/data-override"
  state_override="$root/state-override"
  mkdir -p "$home/data" "$home/state" "$data_override" "$state_override" \
    "$root/cdpath/home/data" "$root/cdpath/home/state" \
    "$root/cdpath/data-override" "$root/cdpath/state-override"

  brief="$home/data/relative-home/brief.md"
  FM_HOME="$home" FM_SECONDMATE_CHARTER=x \
    "$ROOT/bin/fm-brief.sh" relative-home --secondmate --no-projects >/dev/null 2>&1
  baseline="$root/absolute-home-charter"
  cp "$brief" "$baseline"
  rm -f "$brief"
  (
    cd "$root" || exit 1
    CDPATH="$root/cdpath" FM_HOME=home FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" relative-home --secondmate --no-projects >/dev/null 2>&1
  )
  cmp -s "$baseline" "$brief" \
    || fail "relative FM_HOME changed charter bytes compared with the same absolute home"
  assert_grep ">> '$home/state/relative-home.status'" "$brief" \
    "relative FM_HOME did not render an absolute secondmate status path"

  brief="$home/data/relative-state/brief.md"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state_override" FM_SECONDMATE_CHARTER=x \
    "$ROOT/bin/fm-brief.sh" relative-state --secondmate --no-projects >/dev/null 2>&1
  baseline="$root/absolute-state-charter"
  cp "$brief" "$baseline"
  rm -f "$brief"
  (
    cd "$root" || exit 1
    CDPATH="$root/cdpath" FM_HOME="$home" FM_STATE_OVERRIDE=state-override FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" relative-state --secondmate --no-projects >/dev/null 2>&1
  )
  cmp -s "$baseline" "$brief" \
    || fail "relative FM_STATE_OVERRIDE changed charter bytes compared with the same absolute state directory"
  assert_grep ">> '$state_override/relative-state.status'" "$brief" \
    "relative FM_STATE_OVERRIDE did not render an absolute secondmate status path"

  brief="$data_override/relative-data/brief.md"
  FM_HOME="$home" FM_DATA_OVERRIDE="$data_override" FM_SECONDMATE_CHARTER=x \
    "$ROOT/bin/fm-brief.sh" relative-data --secondmate --no-projects >/dev/null 2>&1
  baseline="$root/absolute-data-charter"
  cp "$brief" "$baseline"
  rm -f "$brief"
  (
    cd "$root" || exit 1
    CDPATH="$root/cdpath" FM_HOME="$home" FM_DATA_OVERRIDE=data-override FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" relative-data --secondmate --no-projects >/dev/null 2>&1
  )
  cmp -s "$baseline" "$brief" \
    || fail "relative FM_DATA_OVERRIDE changed charter bytes compared with the same absolute data directory"
  assert_grep ">> '$home/state/relative-data.status'" "$brief" \
    "relative FM_DATA_OVERRIDE changed the absolute default status path"

  err="$root/unresolved.err"
  (
    cd "$root" || exit 1
    FM_HOME=missing-home FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" unresolved-home --secondmate --no-projects >/dev/null 2>"$err"
  ); status=$?
  expect_code 1 "$status" "an unresolved relative FM_HOME must fail"
  assert_grep "FM_HOME directory cannot be resolved: missing-home" "$err" \
    "unresolved relative FM_HOME did not fail loudly"

  (
    cd "$root" || exit 1
    FM_HOME="$home" FM_STATE_OVERRIDE=missing-state FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" unresolved-state --secondmate --no-projects >/dev/null 2>"$err"
  ); status=$?
  expect_code 1 "$status" "an unresolved relative FM_STATE_OVERRIDE must fail"
  assert_grep "FM_STATE_OVERRIDE directory cannot be resolved: missing-state" "$err" \
    "unresolved relative FM_STATE_OVERRIDE did not fail loudly"

  (
    cd "$root" || exit 1
    FM_HOME="$home" FM_DATA_OVERRIDE=missing-data FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" unresolved-data --secondmate --no-projects >/dev/null 2>"$err"
  ); status=$?
  expect_code 1 "$status" "an unresolved relative FM_DATA_OVERRIDE must fail"
  assert_grep "FM_DATA_OVERRIDE directory cannot be resolved: missing-data" "$err" \
    "unresolved relative FM_DATA_OVERRIDE did not fail loudly"

  pass "fm-brief.sh: relative directory inputs ignore CDPATH, render stable absolute charter paths, or fail loudly"
}

test_herdr_lab_contract_applies_to_scouts_but_not_secondmates() {
  local home brief status=0
  home="$TMP_ROOT/herdr-kind-home"
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" herdr-scout firstmate --scout --herdr-lab >/dev/null 2>&1
  brief="$home/data/herdr-scout/brief.md"
  assert_grep "# Herdr isolation - HARD SAFETY CONTRACT" "$brief" \
    "scout --herdr-lab brief missing the contract"

  FM_HOME="$home" FM_SECONDMATE_CHARTER=ops "$ROOT/bin/fm-brief.sh" herdr-secondmate --secondmate firstmate --herdr-lab >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "secondmate --herdr-lab must be rejected"
  assert_absent "$home/data/herdr-secondmate/brief.md" \
    "rejected secondmate --herdr-lab still wrote a brief"
  pass "fm-brief.sh: Herdr lab contract covers scouts and rejects secondmate misuse"
}

test_pause_verb_override_renders_all_brief_scaffolds() {
  local home kind id brief append now epoch templates template line signals
  home="$TMP_ROOT/pause-verb-home"
  mkdir -p "$home/data"

  for kind in ship:no-mistakes ship:direct-PR ship:local-only scout secondmate; do
    id="brief-pause-verb-${kind//:/-}"
    case "$kind" in
      ship:*)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode "${kind#ship:}" >/dev/null 2>&1
        ;;
      scout)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
        ;;
      secondmate)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" --secondmate --no-projects >/dev/null 2>&1
        ;;
    esac
    brief="$home/data/$id/brief.md"
    # Fill the scaffold's generated status-append command the way a worker does
    # and run it. The stamp must be a value the worker supplies, so the command
    # may not carry an unevaluated substitution that a file-write tool would
    # copy through verbatim.
    # shellcheck disable=SC2016 # Match literal backticks in the generated interface.
    append=$(sed -n '/`echo "{state}/s/.*`\(echo .*\)`.*/\1/p' "$brief")
    now=$(date +%s)
    append=${append//\{state\}/done}
    append=${append//\{one short line\}/test event}
    append=${append//<epoch>/$now}
    case "$append" in
      *"\$("*) fail "$kind scaffold left an unevaluated command in its status-append line" ;;
    esac
    mkdir -p "$home/state"
    bash -c "$append" || fail "generated status command failed"
    epoch=$(bash -c '. "$1"; status_line_at_epoch "$(cat "$2")"' _ \
      "$ROOT/bin/fm-classify-lib.sh" "$home/state/$id.status")
    [ "$epoch" = "$now" ] || fail "$kind scaffold did not record the worker's event time"
    # Every status signal the brief instructs a worker to append is a template
    # the worker fills in and writes verbatim, with or without a shell, not only
    # rule 4's echo: substitute each one's named placeholders and read the stamp
    # back. Extracting by "append" as well as by the stamp means dropping a stamp
    # from any instruction fails here rather than shrinking the set.
    templates=$(grep -o -e "append \`[^\`]*: [^\`]*\`" \
      -e "\`[^\`]*\[at=<epoch>\][^\`]*\`" "$brief" \
      | sed 's/^append //' | tr -d '`' | sort -u)
    signals=0
    while IFS= read -r template; do
      [ -n "$template" ] || continue
      case "$template" in
        'echo "'*) template=${template#echo \"}; template=${template%%\" >>*} ;;
      esac
      case "$template" in
        *"\$("*) fail "$kind signal embeds an unevaluated command: $template" ;;
      esac
      now=$(date +%s)
      line=${template//\{state\}/done}
      line=${line//<epoch>/$now}
      line=$(printf '%s' "$line" \
        | sed -e 's/{[^}]*}/one short line/g' -e 's/<[^>]*>/slug/g')
      epoch=$(bash -c '. "$1"; status_line_at_epoch "$2"' _ \
        "$ROOT/bin/fm-classify-lib.sh" "$line")
      [ "$epoch" = "$now" ] || fail "$kind signal carries no worker-written stamp: $template"
      signals=$((signals + 1))
    done <<SIGNALS
$templates
SIGNALS
    [ "$signals" -ge 4 ] \
      || fail "$kind brief instructed only $signals stamped status signals"
    assert_grep "States: working, needs-decision, blocked, awaiting, done, failed." "$brief" \
      "$kind brief did not render the configured pause verb in its states list"
    # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
    assert_grep 'Use `awaiting: {why}`' "$brief" \
      "$kind brief did not instruct the configured pause status"
    # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
    assert_no_grep '`paused: {why}`' "$brief" \
      "$kind brief still instructs the default paused status"
    assert_grep 'a blocker or wait clears' "$brief" \
      "$kind brief did not require durable resolution when a blocker clears"
    assert_grep 'even when the answer is what started that work' "$brief" \
      "$kind brief did not warn that an answer-started done/working never closes a decision"
  done
  pass "fm-brief.sh: custom pause verb renders in every scaffold"
}

test_ship_and_scout_teach_validation_round_pause() {
  local home kind id brief
  home="$TMP_ROOT/validation-round-pause-home"
  mkdir -p "$home/data" "$home/config"
  : > "$home/config/wait-no-turns"

  for kind in ship scout; do
    id="brief-validation-round-pause-$kind"
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
    fi
    brief="$home/data/$id/brief.md"
    assert_grep "your own validation round, which you declare once just before its blocking hold" "$brief" \
      "$kind brief did not teach workers to declare their validation-round wait before holding it"
    assert_grep "append \`paused:\` once just before its first blocking command, then stay in the command" "$brief" \
      "$kind brief's Waiting section does not declare the validation round once and then hold it"
    assert_no_grep "is not a \`paused:\` wait" "$brief" \
      "$kind brief still tells workers never to declare a wait they hold in a command"
    assert_no_grep "heavy-test slot" "$brief" \
      "$kind brief names a heavy-test slot that nothing defines"
    assert_grep "your own validation round" "$brief" \
      "$kind brief did not teach workers to declare their validation-round wait"
    assert_grep 'Before ending your turn with your own background shell or monitor still running' "$brief" \
      "$kind brief did not require declaring a background-work wait"
    assert_grep 'before waiting on your own pipeline run or a long foreground command' "$brief" \
      "$kind brief did not require declaring a pipeline or foreground wait"
    assert_grep 'Firstmate may still raise one first-sight alert' "$brief" \
      "$kind brief incorrectly promised to suppress the first alert"
    assert_grep 'Do not declare active implementation or reasoning as a wait' "$brief" \
      "$kind brief did not limit the declaration to actual waits"
  done
  pass "fm-brief.sh: ship and scout scaffolds declare a validation-round pause once, then hold it"
}

test_scout_and_secondmate_load_decision_hold_policy() {
  local home scout charter
  home="$TMP_ROOT/decision-policy-home"
  mkdir -p "$home/data"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-brief.sh" sample-investigation sample --scout >/dev/null 2>&1
  scout="$home/data/sample-investigation/brief.md"
  assert_grep "$ROOT/.agents/skills/captain-hold-lifecycle/SKILL.md" "$scout" \
    "scout brief did not load the captain-call policy before done"
  assert_grep "pass its shared completion gate for the report and any visual review" "$scout" \
    "scout brief did not cross-reference visual-review completion"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_SECONDMATE_CHARTER='sample reviews' \
    "$ROOT/bin/fm-brief.sh" sample-mate --secondmate --no-projects >/dev/null 2>&1
  charter="$home/data/sample-mate/brief.md"
  assert_grep "load \`captain-hold-lifecycle\`" "$charter" \
    "secondmate charter did not load the shared captain-call policy for detailed investigations"
  pass "fm-brief.sh: investigation and visual-review completions load the shared decision policy"
}

test_scout_completion_write_exception_is_task_scoped() {
  local home id brief command
  home="$TMP_ROOT/scout completion home"
  mkdir -p "$home/data"
  for id in inventory-alpha inventory-beta; do
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" sample --scout >/dev/null \
      || fail "scout completion scaffold failed"
    brief="$home/data/$id/brief.md"
    command="FM_HOME='$home' bash '$ROOT/bin/fm-captain-hold.sh' complete '$id' --none"
    assert_grep "except for the task's empty-inventory attestation through \`fm-captain-hold.sh complete --none\`, exactly as specified under Definition of done." "$brief" \
      "scout outside-write rule did not name its exact completion gate"
    assert_grep "Only when the reviewed inventory is empty, run \`$command\`." "$brief" \
      "scout did not receive the empty-inventory command for its own task and home"
    assert_grep 'This exception permits only that command, not direct metadata edits, another task, or any backlog write.' "$brief" \
      "scout completion exception granted broader write authority"
    assert_grep 'If any captain call remains, ask firstmate to register the inventory and attest completion before you report done.' "$brief" \
      "scout was instructed to write a non-empty inventory itself"
    assert_grep 'If the command refuses, report the refusal to firstmate and stop rather than bypassing the completion gate.' "$brief" \
      "scout was allowed to bypass a refused completion"
  done
  pass "fm-brief.sh: scouts may attest only their own empty inventory through the guarded command"
}

# A scout brief offers the Lavish review loop for every compatible board version,
# including older builds that use the legacy reply path.
test_scout_lavish_line_follows_presentation_floor() {
  local base label version expect case_dir fakebin brief n=0
  local hosting='use the lavish-axi rule'
  local text_only='deliver your findings as a text report without Lavish'
  base=$(fm_test_base_path_sans "${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}" lavish-axi)
  while IFS='^' read -r label version expect; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/scout-lavish-$n"
    mkdir -p "$case_dir/home/data"
    fakebin=$(fm_fakebin "$case_dir")
    [ "$version" = absent ] || fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION "$version"
    PATH="$fakebin:$base" FM_HOME="$case_dir/home" \
      "$ROOT/bin/fm-brief.sh" scout-lavish alpha --scout >/dev/null \
      || fail "$label: scout scaffold failed"
    brief="$case_dir/home/data/scout-lavish/brief.md"
    if [ "$expect" = hosting ]; then
      assert_grep "$hosting" "$brief" "$label: scout brief did not offer the Lavish review loop"
      assert_no_grep "$text_only" "$brief" "$label: scout brief withheld Lavish from a compatible build"
    else
      assert_grep "$text_only" "$brief" "$label: scout brief did not ask for a text report"
      assert_no_grep "$hosting" "$brief" "$label: scout brief offered a below-floor Lavish"
    fi
  done <<'ROWS'
lavish-axi at the board compatibility floor^0.1.77^hosting
lavish-axi below the reply feature floor^0.1.79^hosting
lavish-axi at the reply feature floor^0.1.80^hosting
lavish-axi above the reply feature floor^0.2.0^hosting
lavish-axi below the board compatibility floor^0.1.76^text
absent lavish-axi^absent^text
ROWS
  pass "fm-brief.sh: scout Lavish hosting follows the bootstrap lavish-axi floor"
}

# Scout and secondmate paths still scaffold well-formed briefs.
test_scout_and_secondmate_scaffold() {
  local brief
  FM_HOME="$BRIEF_HOME" "$ROOT/bin/fm-brief.sh" brief-scout-q6 alpha --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh scout scaffold exited non-zero"
  brief="$BRIEF_HOME/data/brief-scout-q6/brief.md"
  assert_present "$brief" "scout brief was not scaffolded"
  assert_grep "SCOUT task" "$brief" "scout brief must declare itself a scout task"
  assert_grep "report.md" "$brief" "scout brief must point at the report deliverable"
  assert_grep "## Captain's intent" "$brief" "scout brief missing Captain's intent subsection"
  assert_grep "## Firstmate spec" "$brief" "scout brief missing Firstmate spec subsection"
  assert_grep "{FIRSTMATE_SPEC}" "$brief" "scout brief missing the spec placeholder"

  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$BRIEF_HOME" "$ROOT/bin/fm-brief.sh" brief-sm-q6 --secondmate alpha >/dev/null 2>&1 \
    || fail "fm-brief.sh secondmate scaffold exited non-zero"
  brief="$BRIEF_HOME/data/brief-sm-q6/brief.md"
  assert_present "$brief" "secondmate charter was not scaffolded"
  assert_grep "persistent second mate" "$brief" \
    "secondmate charter must declare its role"
  assert_no_grep "## Captain's intent" "$brief" \
    "secondmate charter must not grow ship/scout Task subsections"
  assert_no_grep "{FIRSTMATE_SPEC}" "$brief" \
    "secondmate charter must not carry the Firstmate spec placeholder"
  pass "fm-brief: scout and secondmate code paths still scaffold well-formed briefs"
}

# Contract: the inbox listing the brief tells a worker to run succeeds silently
# on an empty or absent inbox and lists messages in numeric order, in bash and zsh.
test_inbox_listing_command_is_safe_on_empty_inbox() {
  local home brief cmd inbox shell_name out status
  home="$TMP_ROOT/inbox-listing-home"
  mkdir -p "$home/data" "$home/config"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-inbox-list some-proj --mode no-mistakes >/dev/null 2>&1 \
    || fail "fm-brief.sh ship scaffold exited non-zero"
  brief="$home/data/brief-inbox-list/brief.md"
  # shellcheck disable=SC2016
  cmd=$(sed -n 's/.*list them with `\(find [^`]*\)`.*/\1/p' "$brief" | head -1)
  [ -n "$cmd" ] || fail "the brief does not give a find-based inbox listing command"
  inbox="$home/state/brief-inbox-list.inbox"
  for shell_name in bash zsh; do
    command -v "$shell_name" >/dev/null 2>&1 || continue
    rm -rf "$inbox"
    status=0
    out=$("$shell_name" -c "$cmd" 2>&1) || status=$?
    [ "$status" -eq 0 ] && [ -z "$out" ] || fail "$shell_name: absent inbox listing was not silent success (exit $status): $out"
    mkdir -p "$inbox"
    status=0
    out=$("$shell_name" -c "$cmd" 2>&1) || status=$?
    [ "$status" -eq 0 ] && [ -z "$out" ] || fail "$shell_name: empty inbox listing was not silent success (exit $status): $out"
    : > "$inbox/1000.msg"
    : > "$inbox/999.msg"
    out=$("$shell_name" -c "$cmd" 2>&1 | sed 's#.*/##' | tr '\n' ' ')
    [ "$out" = "999.msg 1000.msg " ] || fail "$shell_name: messages not listed in numeric order: $out"
  done
  pass "fm-brief: inbox listing is silent on empty/absent inbox and numerically ordered"
}

# Contract: a waiting worker spends no turns. A decision wait ends the turn, an
# external wait sleeps in one bounded blocking shell command sized per harness,
# and a waiting worker neither polls its inbox nor polls a pipeline between holds.
test_workers_wait_without_spending_turns() {
  local home id brief
  home="$TMP_ROOT/wait-home"
  mkdir -p "$home/data" "$home/config"
  : > "$home/config/wait-no-turns"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-wait-ship some-proj --mode no-mistakes >/dev/null 2>&1 \
    || fail "fm-brief.sh ship scaffold exited non-zero"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-wait-scout some-proj --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh scout scaffold exited non-zero"
  for id in brief-wait-ship brief-wait-scout; do
    brief="$home/data/$id/brief.md"
    assert_grep "end your turn at once" "$brief" "$id: a decision wait must end the turn"
    assert_grep "with ONE blocking shell command that returns when the state changes" "$brief" \
      "$id: a non-PR external wait must use one blocking shell command"
    assert_no_grep "gh pr checks <pr> --watch" "$brief" "$id: a paused worker must not poll an external PR check"
    assert_grep 'firstmate arms the named PR check watch' "$brief" "$id: external PR-check ownership is missing"
    assert_grep 'check-watch=<watch-ref> head=<bound-sha> producer=app:<id>' "$brief" \
      "$id: the pause must carry the exact watch identity"
    assert_grep "a \`timeout\` of at most 2700 seconds" "$brief" "$id: the Pi ceiling is missing"
    assert_grep "its maximum \`timeout\` of 600000 ms" "$brief" "$id: the Claude Code ceiling is missing"
    assert_grep "empty \`write_stdin\` polls of up to 300000 ms" "$brief" "$id: the Codex ceiling is missing"
    assert_grep "is the sanctioned foreground wait" "$brief" \
      "$id: the wait a Claude Code worker may use is not named"
    assert_grep "Do not poll or list the inbox while waiting; a waiting instruction rings." "$brief" \
      "$id: polling the inbox while waiting is not forbidden"
    assert_grep "natural checkpoint" "$brief" "$id: the flag dropped the natural-checkpoint inbox check"
  done
  brief="$home/data/brief-wait-ship/brief.md"
  assert_grep 'fm-procevent-no-mistakes.sh arm brief-wait-ship' "$brief" \
    'the no-mistakes DOD must name its task-owned completion listener'
  assert_grep 'then end your turn' "$brief" 'the no-mistakes worker must end its turn after arming'
  assert_grep 'Before any gate response or ready report, reread current run evidence' "$brief" \
    'an advisory wake must not authorize stale side effects'
  assert_grep 'until handling or ask-user escalation is durable' "$brief" \
    'the source must remain unacknowledged until handling is durable'
  assert_grep 'Never replay an old' "$brief" 'redelivery must not replay a gate response'
  assert_no_grep "background the drive call" "$brief" "the no-mistakes DOD still backgrounds the drive call"

  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-wait-sm --secondmate --no-projects >/dev/null 2>&1 \
    || fail "fm-brief.sh secondmate scaffold exited non-zero"
  brief="$home/data/brief-wait-sm/brief.md"
  assert_grep "Do not poll or list the inbox while waiting; a waiting instruction rings." "$brief" \
    "secondmate: polling the inbox while waiting is not forbidden"
  assert_grep "natural checkpoint" "$brief" "secondmate: the flag dropped the natural-checkpoint inbox check"
  pass "fm-brief: workers end the turn on a decision, wait in one bounded shell command, and never poll"
}

# Without config/wait-no-turns the external-check safety rule still applies.
test_wait_no_turns_absent_keeps_the_previous_brief() {
  local home brief
  home="$TMP_ROOT/wait-off"
  mkdir -p "$home/data"
  [ ! -e "$home/config/wait-no-turns" ]
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-wait-off some-proj --mode no-mistakes >/dev/null 2>&1 \
    || fail "fm-brief.sh ship scaffold exited non-zero"
  brief="$home/data/brief-wait-off/brief.md"
  assert_no_grep "end your turn at once" "$brief" "an absent flag still added the waiting section"
  assert_grep "natural checkpoint" "$brief" "an absent flag dropped the unprompted inbox check"
  assert_no_grep "Do not poll or list the inbox while waiting" "$brief" "an absent flag still added the no-poll inbox line"
  assert_grep 'do not poll for external PR checks' "$brief" 'an absent wait flag must still prevent worker-owned check polling'
  assert_grep 'check-watch=<watch-ref>' "$brief" 'an absent wait flag must still name the pause identity'
  assert_grep 'fm-procevent-no-mistakes.sh arm brief-wait-off' "$brief" \
    'the pipeline completion listener must also work without wait-no-turns'
  assert_no_grep 'background the drive call' "$brief" 'an absent flag still required pipeline babysitting'
  assert_no_grep "issue the same foreground call again" "$brief" \
    "an absent flag still asked for the foreground reattach"
  pass "fm-brief: without wait-no-turns only the pipeline wait adopts the completion listener"
}

# A wait on a no-mistakes run is true only while that run is still working. The
# brief must send the worker to `no-mistakes axi status` before it declares one,
# and to the gate rather than to a pause when the run is parked - in both drive
# variants, and not in a mode that drives no run.
test_no_mistakes_brief_reads_run_status_before_a_wait() {
  local home variant id brief
  for variant in backgrounded foreground; do
    home="$TMP_ROOT/parked-run-$variant"
    mkdir -p "$home/data" "$home/config"
    [ "$variant" != foreground ] || : > "$home/config/wait-no-turns"
    id="brief-parked-run-$variant"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1 \
      || fail "fm-brief.sh no-mistakes scaffold ($variant drive) exited non-zero"
    brief="$home/data/$id/brief.md"
    assert_grep 'a run parked at a gate is waiting on you, not you on it' "$brief" \
      "$variant drive: the brief does not say a parked run waits on the worker"
    assert_grep "read \`no-mistakes axi status\` before you declare a wait on it or end a turn with one standing" "$brief" \
      "$variant drive: the brief does not send the worker to the run's status before a declared wait"
    assert_grep "When it shows the run parked at a gate, do not declare a wait: answer the gate with \`no-mistakes axi respond\`, or escalate its ask-user findings" "$brief" \
      "$variant drive: the brief does not tell the worker to answer a parked gate instead of pausing"
    assert_grep 'never a promise to check the run later' "$brief" \
      "$variant drive: the brief still lets a wait stand in for a later status check"
    assert_grep 'never wait on a status poll for the next gate or outcome' "$brief" \
      "$variant drive: the one status read displaced the rule against waiting on a status poll"
  done
  home="$TMP_ROOT/parked-run-direct"
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-parked-run-direct some-proj --mode direct-PR >/dev/null 2>&1 \
    || fail "fm-brief.sh direct-PR scaffold exited non-zero"
  assert_no_grep 'a run parked at a gate is waiting on you' "$home/data/brief-parked-run-direct/brief.md" \
    "a direct-PR brief, which drives no run, carried the parked-run rule"
  pass "fm-brief: a no-mistakes worker reads its run's status before declaring a wait and answers a parked gate instead of pausing"
}

test_inbox_guidance_explains_marked_body_terminator() {
  local home brief kind id
  home="$TMP_ROOT/inbox-guidance"
  for kind in no-mistakes scout secondmate; do
    id="inbox-$kind"
    case "$kind" in
      no-mistakes)
        FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null \
          || fail "ship scaffold failed"
        ;;
      scout)
        FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --scout >/dev/null \
          || fail "scout scaffold failed"
        ;;
      secondmate)
        FM_HOME="$home" FM_SECONDMATE_CHARTER='Supervise assigned work.' \
          "$ROOT/bin/fm-brief.sh" "$id" --secondmate --no-projects >/dev/null \
          || fail "secondmate scaffold failed"
        ;;
    esac
    brief="$home/data/$id/brief.md"
    assert_grep 'fm_task_inbox_body' "$brief" "$kind scaffold omitted the format-aware inbox reader"
    assert_grep 'body-terminator=1' "$brief" "$kind scaffold omitted the body terminator marker"
    assert_grep 'not part of the logical message body' "$brief" "$kind scaffold omitted the synthetic terminator meaning"
    assert_grep 'preserve any intentional trailing newlines' "$brief" "$kind scaffold omitted trailing-newline preservation"
  done
  pass "fm-brief: inbox guidance explains marked synthetic terminators in every scaffold"
}

test_inbox_guidance_explains_marked_body_terminator() {
  local home brief kind id
  home="$TMP_ROOT/inbox-guidance"
  for kind in no-mistakes scout secondmate; do
    id="inbox-$kind"
    case "$kind" in
      no-mistakes)
        FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null \
          || fail "ship scaffold failed"
        ;;
      scout)
        FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --scout >/dev/null \
          || fail "scout scaffold failed"
        ;;
      secondmate)
        FM_HOME="$home" FM_SECONDMATE_CHARTER='Supervise assigned work.' \
          "$ROOT/bin/fm-brief.sh" "$id" --secondmate --no-projects >/dev/null \
          || fail "secondmate scaffold failed"
        ;;
    esac
    brief="$home/data/$id/brief.md"
    assert_grep 'fm_task_inbox_body' "$brief" "$kind scaffold omitted the format-aware inbox reader"
    assert_grep 'body-terminator=1' "$brief" "$kind scaffold omitted the body terminator marker"
    assert_grep 'not part of the logical message body' "$brief" "$kind scaffold omitted the synthetic terminator meaning"
    assert_grep 'preserve any intentional trailing newlines' "$brief" "$kind scaffold omitted trailing-newline preservation"
  done
  pass "fm-brief: inbox guidance explains marked synthetic terminators in every scaffold"
}

test_worker_role_scope() {
  local kind home brief
  home="$TMP_ROOT/worker-role"
  for kind in no-mistakes direct-PR local-only scout; do
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$kind" arbitrary-project-name --scout >/dev/null || fail "scout scaffold failed"
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$kind" arbitrary-project-name --mode "$kind" >/dev/null || fail "$kind scaffold failed"
    fi
    brief="$home/data/$kind/brief.md"
    assert_no_grep '# Current worker role contract' "$brief" "$kind scaffolded a second owner of the role scope fm-spawn.sh delivers"
  done
  FM_HOME="$home" FM_SECONDMATE_CHARTER='Supervise assigned work.' \
    "$ROOT/bin/fm-brief.sh" supervisor --secondmate --no-projects >/dev/null || fail "secondmate scaffold failed"
  brief="$home/data/supervisor/brief.md"
  assert_no_grep '# Current worker role contract' "$brief" "secondmate received the worker exception"
  assert_no_grep 'do not adopt the supervisor identity' "$brief" "secondmate received the worker exception"
  assert_grep "The local \`AGENTS.md\` is your job description" "$brief" "secondmate lost its supervisor contract"
  assert_grep 'That file is your parent channel' "$brief" "secondmate lost its parent channel"
  pass "fm-brief: scaffolds leave the worker role scope to the launch boundary and keep the secondmate contract"
}

# A home can carry standing worker instructions in its gitignored
# config/brief-include.md. The include must land last on ship and scout
# scaffolds, stay out of charters, change nothing when absent or blank, and stop
# the scaffold before anything is written when the path is unusable.
test_home_brief_include_is_appended_last() {
  local home config brief kind out rc last_heading task_count
  home="$TMP_ROOT/include-home"
  config="$home/config"
  mkdir -p "$config"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" include-absent some-proj --scout >/dev/null || fail "scout scaffold failed without an include"
  assert_no_grep '# Home brief additions' "$home/data/include-absent/brief.md" "an absent include still added a section"
  printf ' \n\n' > "$config/brief-include.md"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" include-blank some-proj --scout >/dev/null || fail "scout scaffold failed with a blank include"
  assert_no_grep '# Home brief additions' "$home/data/include-blank/brief.md" "a blank include still added a section"

  # shellcheck disable=SC2016 # The include is literal text and must never expand at scaffold time.
  printf '%s\n' '# Task' 'Run `house-tool $(id)` first.' > "$config/brief-include.md"
  for kind in ship scout; do
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "include-$kind" some-proj --scout >/dev/null || fail "scout scaffold failed with an include"
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "include-$kind" some-proj --mode no-mistakes >/dev/null || fail "ship scaffold failed with an include"
    fi
    brief="$home/data/include-$kind/brief.md"
    # shellcheck disable=SC2016 # Literal include text.
    assert_grep 'Run `house-tool $(id)` first.' "$brief" "$kind brief did not carry the include verbatim"
    assert_grep 'every other section of this brief takes precedence' "$brief" "$kind include section lost its precedence line"
    last_heading=$(grep -n '^# ' "$brief" | grep -v -x '[0-9]*:# Task' | tail -n 1)
    [ "${last_heading#*:}" = '# Home brief additions' ] \
      || fail "$kind include was not the last generated section (got: $last_heading)"
    task_count=$(sed -n '/^# Home brief additions$/q;p' "$brief" | grep -c -x '# Task')
    [ "$task_count" = 1 ] || fail "$kind scaffold lost its own # Task section ahead of the include"
  done

  printf '%s\n' 'Delivery contract: mode=local-only' > "$config/brief-include.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" include-contract some-proj --scout 2>&1); rc=$?
  expect_code 1 "$rc" "an include carrying a delivery contract line must stop the scaffold"
  assert_contains "$out" "must not carry a 'Delivery contract: mode=' line" "delivery-contract refusal did not explain itself"
  assert_absent "$home/data/include-contract" "a refused include left a partial scaffold behind"
  printf '%s\n' 'Prefer small commits.' > "$config/brief-include.md"

  FM_HOME="$home" FM_SECONDMATE_CHARTER='Supervise assigned work.' \
    "$ROOT/bin/fm-brief.sh" include-mate --secondmate --no-projects >/dev/null || fail "secondmate scaffold failed with an include"
  assert_no_grep '# Home brief additions' "$home/data/include-mate/brief.md" "a secondmate charter took the brief include"

  FM_HOME="$home" FM_CONFIG_OVERRIDE="$TMP_ROOT/include-empty-config" \
    "$ROOT/bin/fm-brief.sh" include-override some-proj --scout >/dev/null || fail "scout scaffold failed under FM_CONFIG_OVERRIDE"
  assert_no_grep '# Home brief additions' "$home/data/include-override/brief.md" "FM_CONFIG_OVERRIDE did not select the config directory"

  rm -f "$config/brief-include.md"
  mkdir "$config/brief-include.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" include-unusable some-proj --scout 2>&1); rc=$?
  expect_code 1 "$rc" "an unusable include path must stop the scaffold"
  assert_contains "$out" "brief-include.md must be a readable regular file" "unusable include refusal did not name the file"
  assert_absent "$home/data/include-unusable" "an unusable include left a partial scaffold behind"
  pass "fm-brief.sh: the home brief include lands last on ship and scout, verbatim, and fails closed"
}

# --base-branch names the branch a task starts from and a ship's PR targets. It is
# recorded as a Base branch line under # Setup, which fm-spawn reads back, and is
# refused where no pull request carries the work.
test_base_branch_is_rendered_and_bounded() {
  local home out rc brief base meta_base
  home="$TMP_ROOT/base-branch-home"
  mkdir -p "$home/data"
  # shellcheck source=bin/fm-dod-lib.sh
  . "$ROOT/bin/fm-dod-lib.sh"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-dp-b1 some-proj --mode direct-PR --base-branch feature/hub >/dev/null 2>&1 \
    || fail "direct-PR --base-branch should scaffold"
  brief="$home/data/brief-base-dp-b1/brief.md"
  base=$(fm_brief_base_branches "$brief")
  [ "$base" = feature/hub ] || fail "the direct-PR brief recorded base '$base', not feature/hub"
  # shellcheck disable=SC2016  # literal backticks in rendered prose must stay unexpanded
  assert_grep 'open a PR with `gh-axi` that is ready for review, not a draft, against the base branch `feature/hub` (`--base feature/hub`)' "$brief" \
    "the direct-PR definition of done does not target the base branch"
  # shellcheck disable=SC2016
  assert_grep 'Never push to the base branch `feature/hub` or the default branch' "$brief" \
    "the direct-PR safety rule does not protect the base branch"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-nm-b2 some-proj --mode no-mistakes --base-branch release/1.2 >/dev/null 2>&1 \
    || fail "no-mistakes --base-branch should scaffold"
  brief="$home/data/brief-base-nm-b2/brief.md"
  # shellcheck disable=SC2016
  assert_grep 'pass `--base-branch release/1.2` on every `no-mistakes axi run`' "$brief" \
    "the no-mistakes definition of done does not pass the base branch to the pipeline"

  # A base git accepts but the shell would expand is quoted in worker commands.
  # shellcheck disable=SC2016  # the literal $HOTFIX is the point
  meta_base='release/$HOTFIX'
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-meta-b8 some-proj --mode no-mistakes --base-branch "$meta_base" >/dev/null 2>&1 \
    || fail "no-mistakes --base-branch with a shell metacharacter should scaffold"
  brief="$home/data/brief-base-meta-b8/brief.md"
  base=$(fm_brief_base_branches "$brief")
  [ "$base" = "$meta_base" ] || fail "the brief recorded base '$base', not $meta_base"
  # shellcheck disable=SC2016
  assert_grep 'pass `--base-branch release/\$HOTFIX` on every' "$brief" \
    "the no-mistakes command did not shell-quote the base branch"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-meta-b9 some-proj --mode direct-PR --base-branch "$meta_base" >/dev/null 2>&1 \
    || fail "direct-PR --base-branch with a shell metacharacter should scaffold"
  # shellcheck disable=SC2016
  assert_grep '(`--base release/\$HOTFIX`)' "$home/data/brief-base-meta-b9/brief.md" \
    "the direct-PR command did not shell-quote the base branch"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-scout-b3 some-proj --scout --base-branch feature/hub >/dev/null 2>&1 \
    || fail "scout --base-branch should scaffold"
  base=$(fm_brief_base_branches "$home/data/brief-base-scout-b3/brief.md")
  [ "$base" = feature/hub ] || fail "the scout brief recorded base '$base', not feature/hub"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-none-b4 some-proj --mode direct-PR >/dev/null 2>&1
  brief="$home/data/brief-base-none-b4/brief.md"
  ! fm_brief_base_branches "$brief" >/dev/null || fail "a brief without --base-branch recorded a base"
  assert_grep 'at a detached HEAD on a clean default branch.' "$brief" \
    "a brief without --base-branch changed its default-branch setup line"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-lo-b5 some-proj --mode local-only --base-branch feature/hub 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "local-only --base-branch should be refused"
  assert_contains "$out" "mode=local-only" "the local-only refusal did not explain itself"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-base-bad-b6 some-proj --mode direct-PR --base-branch 'bad..name' 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "an invalid base branch name should be refused"
  out=$(FM_HOME="$home" FM_SECONDMATE_CHARTER=charter "$ROOT/bin/fm-brief.sh" brief-base-sm-b7 --secondmate --no-projects --base-branch feature/hub 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a secondmate charter should refuse --base-branch"
  for id in brief-base-lo-b5 brief-base-bad-b6 brief-base-sm-b7; do
    [ ! -e "$home/data/$id/brief.md" ] || fail "a refused --base-branch scaffold wrote $id"
  done
  pass "fm-brief.sh: --base-branch records the base, targets the PR at it, and is refused where no PR carries it"
}

# --pr-branch continues an existing published branch: its exact name is the Ship
# branch and Setup says the copy is already on it. --from-branch only moves the
# starting point: the Source branch line names it while the definition of done
# keeps targeting the default branch, or --base-branch when both are given.
test_pr_and_from_branch_are_rendered_and_bounded() {
  local home out rc brief id
  home="$TMP_ROOT/pr-from-branch-home"
  mkdir -p "$home/data"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-pr-p1 some-proj --mode no-mistakes --pr-branch feature/pr-7 >/dev/null 2>&1 \
    || fail "no-mistakes --pr-branch should scaffold"
  brief="$home/data/brief-pr-p1/brief.md"
  grep -qxF -- 'Ship branch: feature/pr-7' "$brief" || fail "the --pr-branch brief does not ship the exact branch"
  assert_grep 'already on branch feature/pr-7, which contains its verified published pull-request head' "$brief" \
    "the --pr-branch Setup does not say the copy is already on the published branch"
  assert_grep 'do not create a branch' "$brief" "the --pr-branch Setup still tells the worker to create a branch"
  assert_no_grep 'git checkout -b' "$brief" "the --pr-branch brief still teaches branch creation"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-pr-base-p6 some-proj --mode no-mistakes --pr-branch feature/pr-7 --base-branch release/2 >/dev/null 2>&1 \
    || fail "continuation with a non-default base should scaffold"
  brief="$home/data/brief-pr-base-p6/brief.md"
  # Parse the generated Setup through the same public library spawn uses.
  . "$ROOT/bin/fm-dod-lib.sh"
  assert_equals release/2 "$(fm_brief_base_branches "$brief")" "continuation dropped its base agreement marker"
  grep -qxF 'Ship branch: feature/pr-7' "$brief" || fail "continuation with a base lost its ship branch"
  assert_grep 'already on branch feature/pr-7' "$brief" "continuation with a base lost its setup"
  assert_no_grep 'git checkout -b' "$brief" "continuation with a base teaches branch creation"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-from-f1 some-proj --mode direct-PR --from-branch feature/src >/dev/null 2>&1 \
    || fail "direct-PR --from-branch should scaffold"
  brief="$home/data/brief-from-f1/brief.md"
  grep -qxF -- 'Source branch: feature/src' "$brief" || fail "the --from-branch brief does not record its source"
  ! grep -q '^Base branch:' "$brief" || fail "--from-branch alone recorded a base branch"
  grep -qxF -- 'Ship branch: fm/brief-from-f1' "$brief" || fail "--from-branch changed the ship branch"
  # shellcheck disable=SC2016  # literal backticks in rendered prose must stay unexpanded
  assert_grep 'open a PR with `gh-axi` that is ready for review, not a draft.' "$brief" \
    "--from-branch moved the pull-request target off the default branch"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-from-f2 some-proj --mode direct-PR --from-branch feature/src --base-branch release/2 >/dev/null 2>&1 \
    || fail "--from-branch with --base-branch should scaffold"
  brief="$home/data/brief-from-f2/brief.md"
  grep -qxF -- 'Source branch: feature/src' "$brief" || fail "the combined brief lost its source"
  grep -qxF -- 'Base branch: release/2' "$brief" || fail "the combined brief lost its base"
  # shellcheck disable=SC2016  # literal backticks in rendered prose must stay unexpanded
  assert_grep 'against the base branch `release/2` (`--base release/2`)' "$brief" "the combined brief does not target its base"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-from-scout-f3 some-proj --scout --from-branch feature/src >/dev/null 2>&1 \
    || fail "scout --from-branch should scaffold"
  grep -qxF -- 'Source branch: feature/src' "$home/data/brief-from-scout-f3/brief.md" || fail "the scout brief lost its source"

  for args in "brief-pr-scout-p2|--scout --pr-branch feature/pr-7" \
    "brief-pr-prefix-p3|--mode direct-PR --pr-branch feature/pr-7 --branch-prefix fix/" \
    "brief-pr-from-p4|--mode direct-PR --pr-branch feature/pr-7 --from-branch feature/src" \
    "brief-pr-bad-p5|--mode direct-PR --pr-branch bad..name" \
    "brief-from-bad-f4|--mode direct-PR --from-branch bad..name"; do
    id=${args%%|*}
    # shellcheck disable=SC2086  # the case's flags are deliberately word-split
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj ${args#*|} 2>&1); rc=$?
    [ "$rc" -ne 0 ] || fail "$id should be refused"
    [ ! -e "$home/data/$id/brief.md" ] || fail "a refused scaffold wrote $id"
  done
  out=$(FM_HOME="$home" FM_SECONDMATE_CHARTER=charter "$ROOT/bin/fm-brief.sh" brief-from-sm-f5 --secondmate --no-projects --from-branch feature/src 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a secondmate charter should refuse --from-branch"
  pass "fm-brief.sh: --pr-branch ships the exact branch it continues, --from-branch moves only the start, and both are bounded"
}

# (a) An unregistered/default project - no --branch-prefix passed at all - must
# keep every generated ship mode's branch on the legacy "fm/<task-id>" name, byte
# for byte, so every existing firstmate installation is unaffected.
test_ship_branch_prefix_defaults_to_legacy_fm() {
  local home id mode brief
  home="$TMP_ROOT/branch-prefix-default-home"
  mkdir -p "$home/data"
  for id_mode in "brief-branch-nm-e1:no-mistakes" "brief-branch-dp-e2:direct-PR" "brief-branch-lo-e3:local-only"; do
    id=${id_mode%%:*}
    mode=${id_mode##*:}
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode "$mode" >/dev/null 2>&1
    brief="$home/data/$id/brief.md"
    # shellcheck disable=SC2016  # literal backticks around the branch name must stay unexpanded
    assert_grep "\`git checkout -b fm/$id --\`" "$brief" \
      "$mode: omitting --branch-prefix must still create the legacy fm/<task-id> branch"
  done
  pass "fm-brief.sh: --branch-prefix omitted defaults every ship mode to fm/<task-id>"
}

# (b) + (c) A configured override must replace "fm/" everywhere the branch name is
# rendered - the branch-creation command, the never-push rule text, the
# definition-of-done text, and the status-message text - never partially.
test_ship_branch_prefix_override_is_consistent_across_modes() {
  local home id brief
  home="$TMP_ROOT/branch-prefix-override-home"
  mkdir -p "$home/data"

  id="brief-branch-override-nm-e4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes --branch-prefix 'contrib/' >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  # shellcheck disable=SC2016
  assert_grep "\`git checkout -b contrib/$id --\`" "$brief" \
    "no-mistakes: branch-creation command did not use the configured override"
  assert_no_grep "fm/$id" "$brief" \
    "no-mistakes: brief mixed the legacy fm/ prefix in with the configured override"

  id="brief-branch-override-dp-e5"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode direct-PR --branch-prefix 'contrib/' >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  # shellcheck disable=SC2016
  assert_grep "\`git checkout -b contrib/$id --\`" "$brief" \
    "direct-PR: branch-creation command did not use the configured override"
  # shellcheck disable=SC2016
  assert_grep "push only your \`contrib/$id\` branch" "$brief" \
    "direct-PR: never-push rule text did not use the configured override"
  assert_no_grep "fm/$id" "$brief" \
    "direct-PR: brief mixed the legacy fm/ prefix in with the configured override"

  id="brief-branch-override-lo-e6"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode local-only --branch-prefix 'contrib/' >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  # shellcheck disable=SC2016
  assert_grep "\`git checkout -b contrib/$id --\`" "$brief" \
    "local-only: branch-creation command did not use the configured override"
  # shellcheck disable=SC2016
  assert_grep "Work only on your \`contrib/$id\` branch" "$brief" \
    "local-only: never-push rule text did not use the configured override"
  # shellcheck disable=SC2016
  assert_grep "committed on your branch \`contrib/$id\`" "$brief" \
    "local-only: definition-of-done text did not use the configured override"
  # shellcheck disable=SC2016
  assert_grep "\`done [at=<epoch>]: ready in branch contrib/$id\`" "$brief" \
    "local-only: status-message text did not use the configured override"
  assert_no_grep "fm/$id" "$brief" \
    "local-only: brief mixed the legacy fm/ prefix in with the configured override"
  pass "fm-brief.sh: a --branch-prefix override renders identically across every generated section"
}

# An empty override must still resolve to a valid, sensible branch name: the bare
# task id, never a leading slash and never an empty branch name.
test_ship_branch_prefix_empty_override_yields_bare_task_id() {
  local home id brief
  home="$TMP_ROOT/branch-prefix-bare-home"
  mkdir -p "$home/data"
  id="brief-branch-bare-e7"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode local-only --branch-prefix '' >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  # shellcheck disable=SC2016
  assert_grep "\`git checkout -b $id --\`" "$brief" \
    "an empty --branch-prefix must yield a bare <task-id> branch"
  assert_no_grep "checkout -b /$id" "$brief" \
    "an empty --branch-prefix produced a leading-slash branch name"
  assert_no_grep "fm/$id" "$brief" \
    "an empty --branch-prefix left the legacy fm/ prefix in place"
  pass "fm-brief.sh: an empty --branch-prefix override resolves to a bare <task-id> branch"
}

test_branch_prefix_is_refused_where_it_does_not_apply() {
  local home out status label args expect
  home="$TMP_ROOT/branch-prefix-refused-home"
  mkdir -p "$home/data"
  while IFS='|' read -r label args expect; do
    [ -n "$label" ] || continue
    # shellcheck disable=SC2086  # args is an intentional word-split arg list
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" $args 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected a non-zero exit"
    assert_contains "$out" "$expect" "$label: refusal did not explain why"
    assert_absent "$home/data/${args%% *}/brief.md" "$label: refused scaffold still wrote a brief"
  done <<'ROWS'
branch-prefix on a scout brief|brief-branchref-f1 some-proj --scout --branch-prefix fix/|--branch-prefix applies only to ship briefs
branch-prefix on a secondmate charter|brief-branchref-f2 --secondmate --no-projects --branch-prefix fix/|--branch-prefix applies only to ship briefs
ROWS
  pass "fm-brief.sh: --branch-prefix is refused on scout and secondmate scaffolds"
}

# A branch prefix is embedded verbatim into a `git checkout -b` command in the
# generated brief, so a space or a leading dash could corrupt or hijack that
# command; both must be rejected loudly rather than silently accepted.
test_branch_prefix_value_is_validated() {
  local home out status
  home="$TMP_ROOT/branch-prefix-validated-home"
  mkdir -p "$home/data"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-branchval-g1 some-proj --mode no-mistakes --branch-prefix 'bad prefix/' 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "a space-containing --branch-prefix should be refused"
  assert_contains "$out" "must not contain a space" "space-containing --branch-prefix did not explain why"
  assert_absent "$home/data/brief-branchval-g1/brief.md" "refused space-containing --branch-prefix still wrote a brief"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-branchval-g2 some-proj --mode no-mistakes --branch-prefix=-oops 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "a dash-leading --branch-prefix should be refused"
  assert_contains "$out" "must not start with '-'" "dash-leading --branch-prefix did not explain why"
  assert_absent "$home/data/brief-branchval-g2/brief.md" "refused dash-leading --branch-prefix still wrote a brief"

  pass "fm-brief.sh: --branch-prefix value is validated against embedded spaces and a leading dash"
}

test_branch_prefix_command_is_shell_safe() {
  local home id prefix marker brief command repo branch
  home="$TMP_ROOT/branch-prefix-shell-safe-home"
  repo="$TMP_ROOT/branch-prefix-shell-safe-repo"
  marker="$repo/branch-prefix-shell-safe-marker"
  id='brief-branch-safe-g3'
  # Keep temporary-directory components out of the literal Git ref: a hidden
  # parent directory is not a valid ref component, regardless of shell safety.
  # shellcheck disable=SC2016
  prefix='$(touch${IFS}branch-prefix-shell-safe-marker)'
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode local-only --branch-prefix "$prefix" >/dev/null 2>&1 \
    || fail "a ref-format-valid metacharacter prefix should scaffold safely"
  brief="$home/data/$id/brief.md"
  # shellcheck disable=SC2016 # The sed expression intentionally contains literal backticks.
  command=$(sed -n 's/^1\. First action: create your branch: `\(.*\)`$/\1/p' "$brief")
  [ -n "$command" ] || fail "generated brief exposed no branch-creation command"
  git init -q "$repo" || fail "could not initialize shell-safety fixture repository"
  ( cd "$repo" && eval "$command" ) || fail "generated branch-creation command did not run"
  assert_absent "$marker" "generated branch command executed the prefix's command substitution"
  branch=$(git -C "$repo" branch --show-current)
  [ "$branch" = "$prefix$id" ] \
    || fail "generated branch command did not create the literal configured branch (got '$branch')"
  pass "fm-brief.sh: ref-format-valid shell metacharacters stay literal in generated branch commands"
}

test_worker_role_scope

# Rule 2 governs file edits rather than pool administration, so every crewmate
# scaffold must prohibit the administrative act itself. The rule is emitted from
# one shared string so the ship and scout copies cannot drift apart.
test_crewmate_scaffolds_forbid_pool_administration() {
  local home id brief mode ship_rule scout_rule
  home="$TMP_ROOT/pool-admin-home"
  mkdir -p "$home/data"

  for mode in no-mistakes direct-PR local-only; do
    id="brief-pool-$mode"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" alpha --mode "$mode" >/dev/null 2>&1 \
      || fail "fm-brief.sh --mode $mode exited non-zero"
    brief="$home/data/$id/brief.md"
    assert_grep "worktree pool" "$brief" \
      "$mode ship brief did not name the shared worktree pool"
    assert_grep "create, remove, return, prune, move, or reassign" "$brief" \
      "$mode ship brief did not state the prohibition around the act"
    # shellcheck disable=SC2016 # Literal command text must remain unexpanded.
    assert_grep 'git worktree add|remove|move|prune' "$brief" \
      "$mode ship brief did not name the concrete git worktree commands"
    assert_grep "treehouse" "$brief" \
      "$mode ship brief did not name the treehouse mutation commands"
    assert_grep "any other worktree provider" "$brief" \
      "$mode ship brief pinned one provider instead of covering every provider"
    assert_grep "sibling slot" "$brief" \
      "$mode ship brief did not forbid writing into a sibling slot"
    # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
    assert_grep 'blocked [at=<epoch>]: {what you need}' "$brief" \
      "$mode ship brief gave the prohibition no exit for a genuine second-checkout need"
  done

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-pool-scout alpha --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh --scout exited non-zero"
  brief="$home/data/brief-pool-scout/brief.md"
  assert_grep "worktree pool" "$brief" "scout brief did not name the shared worktree pool"
  # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
  assert_grep 'blocked [at=<epoch>]: {what you need}' "$brief" "scout brief gave the prohibition no exit"

  # One shared string, not two copies: the emitted rule must be byte-identical
  # across the ship and scout scaffolds so a later edit cannot fix one and miss
  # the other.
  ship_rule=$(awk '/^7\. Never administer/,/^$/' "$home/data/brief-pool-no-mistakes/brief.md")
  scout_rule=$(awk '/^7\. Never administer/,/^$/' "$brief")
  [ -n "$ship_rule" ] || fail "ship brief emitted no shared-infrastructure rule to compare"
  [ "$ship_rule" = "$scout_rule" ] \
    || fail "ship and scout shared-infrastructure rules have drifted apart"

  ship_cd_rule=$(awk '/^8\. Never start a shell command with/,/^$/' "$home/data/brief-pool-no-mistakes/brief.md")
  scout_cd_rule=$(awk '/^8\. Never start a shell command with/,/^$/' "$brief")
  [ -n "$ship_cd_rule" ] || fail "ship brief emitted no leading-cd rule"
  [ "$ship_cd_rule" = "$scout_cd_rule" ] \
    || fail "scout brief leading-cd rule is missing or differs from the ship brief"
  assert_grep "every sub-agent you launch" "$brief" "scout brief did not pass the leading-cd rule to sub-agents"

  # The daemon half of the rule survived the fold.
  assert_grep "no-mistakes" "$brief" "scout brief lost the shared no-mistakes daemon rule"
  # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
  assert_grep 'blocked [at=<epoch>]: {the daemon error}' "$brief" \
    "scout brief lost the daemon-error reporting instruction"

  # A secondmate runs its own home and legitimately allocates and returns slots
  # for its own crewmates, so the crewmate prohibition must NOT reach its charter.
  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-pool-mate --secondmate alpha >/dev/null 2>&1 \
    || fail "fm-brief.sh --secondmate exited non-zero"
  assert_no_grep "create, remove, return, prune, move, or reassign" \
    "$home/data/brief-pool-mate/brief.md" \
    "secondmate charter must not inherit the crewmate pool-administration prohibition"

  pass "fm-brief.sh: every crewmate scaffold forbids administering the shared worktree pool"
}

# Heavy test suites share one machine, so every crewmate scaffold sends them
# through the machine-wide line, from one shared string in both scaffolds.
test_crewmate_scaffolds_route_heavy_tests_through_the_queue() {
  local home brief mode ship_rule scout_rule
  home="$TMP_ROOT/test-queue-home"
  mkdir -p "$home/data"
  for mode in no-mistakes direct-PR local-only; do
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-queue-$mode" alpha --mode "$mode" >/dev/null 2>&1 \
      || fail "fm-brief.sh --mode $mode exited non-zero"
    assert_grep "'$ROOT/bin/fm-test-queue.sh' run -- <command>" "$home/data/brief-queue-$mode/brief.md" \
      "$mode ship brief did not route heavy test suites through the test queue"
  done
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-queue-scout alpha --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh --scout exited non-zero"
  brief="$home/data/brief-queue-scout/brief.md"
  assert_grep "'$ROOT/bin/fm-test-queue.sh' run -- <command>" "$brief" \
    "scout brief did not route heavy test suites through the test queue"
  ship_rule=$(grep -F 'Run heavy test suites only through' "$home/data/brief-queue-no-mistakes/brief.md")
  scout_rule=$(grep -F 'Run heavy test suites only through' "$brief")
  [ "$ship_rule" = "$scout_rule" ] || fail "ship and scout test-queue rules have drifted apart"
  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-queue-mate --secondmate alpha >/dev/null 2>&1 \
    || fail "fm-brief.sh --secondmate exited non-zero"
  assert_no_grep "fm-test-queue.sh" "$home/data/brief-queue-mate/brief.md" \
    "secondmate charter must not carry the crewmate test-queue rule"
  pass "fm-brief.sh: every crewmate scaffold routes heavy test suites through the test queue"
}

# A human-only step never stalls a worker: every crewmate scaffold tells it to
# close the prompt, report the step, and keep unrelated work moving.
test_crewmate_scaffolds_escalate_human_only_steps() {
  local home mode brief rule ship_rule=''
  home="$TMP_ROOT/human-step-home"
  mkdir -p "$home/data"
  for mode in no-mistakes direct-PR local-only scout; do
    if [ "$mode" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "human-step-$mode" alpha --scout >/dev/null 2>&1 \
        || fail "fm-brief.sh --scout exited non-zero"
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "human-step-$mode" alpha --mode "$mode" >/dev/null 2>&1 \
        || fail "fm-brief.sh --mode $mode exited non-zero"
    fi
    brief="$home/data/human-step-$mode/brief.md"
    rule=$(awk '/^11\. A human-only step/,/^$/' "$brief")
    [ -n "$rule" ] || fail "$mode brief has no human-only-step rule"
    assert_contains "$rule" "Within 10 minutes" "$mode brief does not bound the escalation to 10 minutes"
    assert_contains "$rule" "close or cancel the interactive prompt" "$mode brief lets the worker hold the prompt open"
    assert_contains "$rule" '[key=human-step-<slug>]' "$mode brief does not key the step's blocker"
    assert_contains "$rule" "never hold a PR, a deploy, or other work on it" "$mode brief lets the step hold a PR or deploy"
    assert_contains "$rule" "Never enter a credential or code yourself" "$mode brief lets the worker answer the step"
    assert_contains "$rule" "only once a person has completed the step or it is no longer needed, never just to clear it" "$mode brief lets the worker resolve an unfinished step"
    if [ -z "$ship_rule" ]; then ship_rule=$rule
    else [ "$rule" = "$ship_rule" ] || fail "the $mode human-only-step rule drifted from the ship rule"
    fi
  done
  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" human-step-mate --secondmate alpha >/dev/null 2>&1 \
    || fail "fm-brief.sh --secondmate exited non-zero"
  assert_no_grep "A human-only step" "$home/data/human-step-mate/brief.md" \
    "secondmate charter must not carry the crewmate human-only-step rule"
  # On a home whose workers end the turn after a blocker, the step's key is
  # the one blocker that does not end it.
  local wait
  home="$TMP_ROOT/human-step-wait-home"
  mkdir -p "$home/data" "$home/config"
  : > "$home/config/wait-no-turns"
  for mode in no-mistakes scout; do
    if [ "$mode" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "human-step-wait-$mode" alpha --scout >/dev/null 2>&1 \
        || fail "fm-brief.sh --scout exited non-zero on a wait-no-turns home"
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "human-step-wait-$mode" alpha --mode "$mode" >/dev/null 2>&1 \
        || fail "fm-brief.sh --mode $mode exited non-zero on a wait-no-turns home"
    fi
    wait=$(awk '/^# Waiting$/{on=1} on && /^# / && !/^# Waiting$/{exit} on' "$home/data/human-step-wait-$mode/brief.md")
    [ -n "$wait" ] || fail "$mode brief on a wait-no-turns home has no Waiting section"
    assert_contains "$wait" 'end your turn at once' "$mode brief's Waiting section no longer ends the turn after a blocker"
    assert_contains "$wait" "A \`blocked [key=human-step-<slug>]\` line is the exception: keep working on everything that does not depend on that step." \
      "$mode brief's Waiting section ends the turn on a human-only step"
  done
  pass "fm-brief.sh: every crewmate scaffold escalates a human-only step within 10 minutes and keeps work moving"
}

test_crewmate_scaffolds_name_a_runnable_ledger_next() {
  local home brief mode rule command out rc
  if ! command -v tasks-axi >/dev/null 2>&1; then
    pass "fm-brief.sh: ledger next check skipped (tasks-axi is not installed)"
    return 0
  fi
  home="$TMP_ROOT/ledger next home's"
  mkdir -p "$home/data" "$home/state" "$home/config"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add other-first "beta outranks alpha" --repo beta --priority 0 >/dev/null \
    || fail "could not seed the other project's ready item"
  for mode in no-mistakes direct-PR local-only scout; do
    if [ "$mode" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "ledger-next-$mode" alpha --scout >/dev/null 2>&1 \
        || fail "fm-brief.sh --scout exited non-zero"
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "ledger-next-$mode" alpha --mode "$mode" >/dev/null 2>&1 \
        || fail "fm-brief.sh --mode $mode exited non-zero"
    fi
    brief="$home/data/ledger-next-$mode/brief.md"
    rule=$(grep -F 'next ready backlog item' "$brief")
    [ -n "$rule" ] || fail "$mode brief does not name the ledger next command"
    command=$(printf '%s\n' "$rule" | cut -d '`' -f 2)
    out=$(cd "$TMP_ROOT" && env -u FM_HOME /bin/bash -c "$command" 2>&1); rc=$?
    expect_code 3 "$rc" "$mode ledger next command with no ready item in the briefed project (got: $out)"
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add "next-$mode" "ready for $mode" --repo alpha --priority 2 >/dev/null \
      || fail "could not seed a ready item"
    out=$(cd "$TMP_ROOT" && env -u FM_HOME /bin/bash -c "$command" 2>&1); rc=$?
    expect_code 0 "$rc" "$mode ledger next command with a ready item (got: $out)"
    assert_contains "$out" "NEXT next-$mode project=alpha" "$mode ledger next command did not return the briefed project's item"
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" start "next-$mode" >/dev/null \
      || fail "could not start the seeded item"
  done
  pass "fm-brief.sh: ship and scout briefs name a runnable read-only ledger next command for their own project"
}

test_queue_command_quotes_foreign_firstmate_path() {
  local home foreign_root mode brief rule ship_rule command out rc
  home="$TMP_ROOT/test-queue-foreign-home"
  foreign_root="$TMP_ROOT/firstmate helper's root"
  mkdir -p "$home/data" "$foreign_root/bin"
  cat > "$foreign_root/bin/fm-test-queue.sh" <<'SH'
#!/bin/sh
[ "$1" = run ] && [ "$2" = -- ] || exit 99
shift 2
exec "$@"
SH
  chmod +x "$foreign_root/bin/fm-test-queue.sh"
  ship_rule=""
  for mode in no-mistakes direct-PR local-only scout; do
    if [ "$mode" = scout ]; then
      FM_HOME="$home" FM_ROOT_OVERRIDE="$foreign_root" "$ROOT/bin/fm-brief.sh" "queue-foreign-$mode" alpha --scout >/dev/null 2>&1 \
        || fail "foreign-root scout brief failed"
    else
      FM_HOME="$home" FM_ROOT_OVERRIDE="$foreign_root" "$ROOT/bin/fm-brief.sh" "queue-foreign-$mode" alpha --mode "$mode" >/dev/null 2>&1 \
        || fail "foreign-root $mode ship brief failed"
    fi
    brief="$home/data/queue-foreign-$mode/brief.md"
    rule=$(grep -F 'Run heavy test suites only through' "$brief")
    [ -n "$rule" ] || fail "$mode omitted the generated queue rule"
    [ -n "$ship_rule" ] || ship_rule=$rule
    assert_equals "$ship_rule" "$rule" "foreign-root ship and scout queue rules differ"
    command=$(printf '%s\n' "$rule" | cut -d '`' -f 2)
    assert_contains "$command" '<command>' "$mode omitted the queue command placeholder"
    out=$(/bin/bash -c "${command%'<command>'} printf '%s' 'queued command'"); rc=$?
    expect_code 0 "$rc" "$mode generated queue command with space and quote in root"
    assert_equals 'queued command' "$out" "$mode generated queue command did not execute the workload"
  done
  pass "fm-brief.sh: emitted ship and scout queue commands execute from roots with spaces and quotes"
}

test_crewmate_scaffolds_forbid_shared_git_config_and_database_changes() {
  local home id brief mode ship_rule scout_rule
  home="$TMP_ROOT/shared-config-db-home"
  mkdir -p "$home/data"

  for mode in no-mistakes direct-PR local-only; do
    id="brief-shared-$mode"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" alpha --mode "$mode" >/dev/null 2>&1 \
      || fail "fm-brief.sh --mode $mode exited non-zero"
    brief="$home/data/$id/brief.md"
    assert_grep "Shared git configuration" "$brief" \
      "$mode ship brief did not forbid mutating shared git configuration"
    assert_grep "git config --global" "$brief" \
      "$mode ship brief did not forbid git config --global"
    assert_grep "git config --system" "$brief" \
      "$mode ship brief did not forbid git config --system"
    assert_grep "primary clone's" "$brief" \
      "$mode ship brief did not name the primary clone's shared git config"
    assert_grep '.git/config' "$brief" \
      "$mode ship brief did not name .git/config"
    assert_grep "Shared databases" "$brief" \
      "$mode ship brief did not forbid mutating shared databases"
    assert_grep "state.sqlite" "$brief" \
      "$mode ship brief did not name the shared no-mistakes state database"
    assert_grep "Never run \`pkill\` or" "$brief" \
      "$mode ship brief did not forbid pattern kills"
  done

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-shared-scout alpha --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh --scout exited non-zero"
  brief="$home/data/brief-shared-scout/brief.md"
  assert_grep "Shared git configuration" "$brief" \
    "scout brief did not forbid mutating shared git configuration"
  assert_grep "git config --global" "$brief" \
    "scout brief did not forbid git config --global"
  assert_grep "git config --system" "$brief" \
    "scout brief did not forbid git config --system"
  assert_grep '.git/config' "$brief" \
    "scout brief did not name .git/config"
  assert_grep "Shared databases" "$brief" \
    "scout brief did not forbid mutating shared databases"
  assert_grep "Never run \`pkill\` or" "$brief" \
    "scout brief did not forbid pattern kills"

  ship_rule=$(awk '/^7\. Never administer/,/^$/' "$home/data/brief-shared-no-mistakes/brief.md")
  scout_rule=$(awk '/^7\. Never administer/,/^$/' "$brief")
  [ -n "$ship_rule" ] || fail "ship brief emitted no shared-infrastructure rule"
  [ "$ship_rule" = "$scout_rule" ] \
    || fail "ship and scout shared-infrastructure rules drifted apart after adding git config and database rules"

  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-shared-mate --secondmate alpha >/dev/null 2>&1 \
    || fail "fm-brief.sh --secondmate exited non-zero"
  assert_no_grep "Shared git configuration" "$home/data/brief-shared-mate/brief.md" \
    "secondmate charter must not carry the crewmate shared-infrastructure block"
  assert_no_grep "Shared databases" "$home/data/brief-shared-mate/brief.md" \
    "secondmate charter must not carry the crewmate shared-databases block"

  pass "fm-brief.sh: every crewmate scaffold forbids changing shared git config and shared databases"
}

test_ship_and_scout_briefs_carry_review_loop_rules() {
  local home id brief variant
  home="$TMP_ROOT/review-loop-home"
  mkdir -p "$home/data"
  for variant in default manual gerrit direct local; do
    id="brief-rloop-$variant"
    case "$variant" in
      default) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1 ;;
      manual) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes --pr manual >/dev/null 2>&1 ;;
      gerrit) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes --forge gerrit >/dev/null 2>&1 ;;
      direct) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode direct-PR >/dev/null 2>&1 ;;
      local) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode local-only >/dev/null 2>&1 ;;
    esac
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$variant brief was not scaffolded"
    assert_grep 'When addressing review findings in a fix round, before fixing any finding: name its root cause, search the whole change for every instance of that root cause, fix all of them in the same round rather than only the flagged line, and list every fixed instance in your round report.' "$brief" \
      "$variant ship brief must carry the root-cause fix-round rule"
    case "$variant" in
      default|manual|gerrit)
        # shellcheck disable=SC2016 # literal backticks in rendered Markdown
        assert_grep 'Pass `--instructions` (or `--instructions-file`) with that fix call telling the fixer to name each finding'\''s root cause before fixing' "$brief" \
          "$variant no-mistakes brief must carry --instructions root-cause guidance"
        ;;
      *)
        # shellcheck disable=SC2016 # literal backticks in rendered Markdown
        assert_no_grep 'Pass `--instructions` (or `--instructions-file`) with that fix call' "$brief" \
          "$variant non-no-mistakes brief must not carry no-mistakes --instructions guidance"
        ;;
    esac
  done

  id="brief-rloop-scout"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --scout >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "scout brief was not scaffolded"
  assert_grep 'When reviewing code and a finding has a theme, search the whole change for every instance of that theme and report all of them in the same round rather than flagging one instance at a time.' "$brief" \
    "scout brief must carry the same-theme reviewer reporting rule"
  assert_no_grep 'When addressing review findings in a fix round' "$brief" \
    "scout brief must not carry the ship-only fix-round rule"

  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-rloop-mate --secondmate alpha >/dev/null 2>&1 \
    || fail "fm-brief.sh --secondmate exited non-zero"
  assert_no_grep 'When addressing review findings in a fix round' "$home/data/brief-rloop-mate/brief.md" \
    "secondmate charter must not carry the ship fix-round rule"
  assert_no_grep 'When reviewing code and a finding has a theme' "$home/data/brief-rloop-mate/brief.md" \
    "secondmate charter must not carry the scout reviewer rule"

  pass "fm-brief.sh: ship briefs carry the root-cause fix-round rule and scout briefs carry the same-theme reviewer rule"
}

test_script_parses
test_no_heredoc_in_command_substitution
test_help_includes_entire_header
test_ship_modes_generate_clean_briefs
test_forge_selection_renders_correct_cli
test_forge_external_renders_the_review_rail
test_ship_mode_is_required_and_closed_set
test_ship_mode_is_explicit_not_registry
test_delivery_flags_are_refused_where_they_do_not_apply
test_faster_paths_use_configured_authority_without_stacked_review
test_no_mistakes_dod_wording
test_no_mistakes_dod_green_detection
test_no_mistakes_dod_drive_wait_budget
test_shared_infra_rule_does_not_assume_respond_accepted
test_no_mistakes_dod_convergence_lines
test_pr_based_dod_requires_non_draft
test_ask_user_escalation_format
test_ship_project_memory_wording
test_herdr_lab_contract_is_explicit_and_complete
test_herdr_lab_contract_quotes_foreign_firstmate_path
test_herdr_lab_omission_is_loud_for_ship_and_scout
test_documented_global_replace_leaves_the_herdr_gate_intact
test_herdr_lab_contract_applies_to_scouts_but_not_secondmates
test_secondmate_no_projects_charter
test_secondmate_marked_request_reporting_contract
test_secondmate_directory_paths_are_absolute_and_output_is_stable
test_pause_verb_override_renders_all_brief_scaffolds
test_ship_and_scout_teach_validation_round_pause
test_scout_and_secondmate_load_decision_hold_policy
test_scout_completion_write_exception_is_task_scoped
test_scout_and_secondmate_scaffold
test_scout_lavish_line_follows_presentation_floor
test_inbox_listing_command_is_safe_on_empty_inbox
test_workers_wait_without_spending_turns
test_wait_no_turns_absent_keeps_the_previous_brief
test_no_mistakes_brief_reads_run_status_before_a_wait
test_inbox_guidance_explains_marked_body_terminator
test_home_brief_include_is_appended_last
test_base_branch_is_rendered_and_bounded
test_pr_and_from_branch_are_rendered_and_bounded
test_ship_branch_prefix_defaults_to_legacy_fm
test_ship_branch_prefix_override_is_consistent_across_modes
test_ship_branch_prefix_empty_override_yields_bare_task_id
test_branch_prefix_is_refused_where_it_does_not_apply
test_branch_prefix_value_is_validated
test_branch_prefix_command_is_shell_safe
test_crewmate_scaffolds_forbid_pool_administration
test_crewmate_scaffolds_route_heavy_tests_through_the_queue
test_queue_command_quotes_foreign_firstmate_path
test_crewmate_scaffolds_name_a_runnable_ledger_next
test_crewmate_scaffolds_forbid_shared_git_config_and_database_changes
test_crewmate_scaffolds_escalate_human_only_steps
test_ship_and_scout_briefs_carry_review_loop_rules
