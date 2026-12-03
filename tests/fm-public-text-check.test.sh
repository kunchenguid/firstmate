#!/usr/bin/env bash
# Exercise exact outgoing publication text and the generated worker command.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$ROOT/bin/fm-dod-lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-public-text-check)
CHECK="$ROOT/bin/fm-public-text-check.sh"

# shellcheck disable=SC2016 # Markdown backticks are literal publication input.
unsafe=(
  'Private proof: /Users/example/private/report.md'
  '`/home/example/proof.txt`'
  'Reproduced from /Users/alice'
  'Reproduced from /home/alice'
  'Reproduced from C:\Users\alice'
  'Reproduced from C:/Users/alice'
  'Reproduced from `/Users/alice`.'
  'Reproduced from (/home/alice).'
  'Reproduced from "C:\Users\alice".'
  'Evidence at /private/var/folders/example/report.md'
  'Evidence: /private/tmp/claude-12345/proof.md'
  'Evidence: /tmp/claude-501/proof.md'
  'Working directory: /private/tmp/claude-501'
  'Working directory: /tmp/claude-501'
  'Working directory: `/private/tmp/claude-501`'
  'Working directory: `/tmp/claude-501`'
  'Working directory: (/private/tmp/claude-501).'
  'Working directory: "/tmp/claude-501".'
  'Working directory: /private/tmp/claude-501, then retry.'
  'Working directory: /tmp/claude-501 is private.'
  'Evidence: /var/folders/example/session/proof.md'
  'Evidence: /workspace/firstmate/data/task/report.md'
  'Evidence: file:///Users/example/proof.md'
  'Evidence: C:\Users\example\proof.md'
  'Evidence: \\example\private\proof.md'
  'Private proof: data/example-task/report.md'
  'Private evidence: state/example-task.status'
  'Evidence: .no-mistakes/runs/example/proof.md'
  '<a href="//192.168.1.20/report">Benchmark report</a>'
  "<a href='//localhost/report'>Benchmark report</a>"
  '<a href = "//local%68ost/report">Benchmark report</a>'
  '<img src="//[fd12::1]/report">'
  '{"report":"//localhost/report"}'
  '{"report": "//3232235796/report"}'
  '{"report":"//[::ffff:c0a8:114]/report"}'
  '["//169.254.1.20/report"]'
  '["https://example.org/report","//10.0.0.1/report"]'
  '{"report":"//0xc0a80114/report"}'
  '[report](//192.168.1.20/report)'
  '[report](//local%68ost/report)'
  'Evidence: http://3232235796/report'
  'Evidence: http://0xc0a80114/report'
  'Evidence: http://0300.0250.1.024/report'
  'Evidence: http://192.168.276/report'
  'Evidence: http://127.1/report'
  'Evidence: http://0x7f000001/report'
  'Evidence: http://012.0.0.1/report'
  'Evidence: http://2851995924/report'
  'Evidence: http://2886729748/report'
  'Evidence: http://local%48ost/report'
  'Evidence: http://local%68ost/report'
  'Evidence: http://%31%39%32.168.1.20/report'
  'Evidence: http://localhost:8080/proof'
  'Evidence: http://benchmark.localhost:8080/report'
  'Evidence: https://benchmark.localhost/report'
  'Evidence: http://nested.benchmark.localhost'
  'Evidence: HTTP://BENCHMARK.LOCALHOST/report'
  'Evidence: http://benchmark.localhost./report'
  'Evidence: http://benchmark.localhost.:8080/report'
  'Evidence: http://benchmark.localhost?report=1'
  'Evidence: http://benchmark.localhost#report'
  'Evidence: https://reader:secret@benchmark.localhost/report'
  'Evidence: **http://benchmark.localhost**'
  '[http://benchmark.localhost](https://example.org)'
  '|https://example.org/report|http://benchmark.localhost/report|'
  'Evidence: http://localhost?report=1'
  'Evidence: http://localhost#report'
  'Evidence: http://localhost'
  'Evidence: (http://localhost).'
  'Evidence: **http://192.168.1.20**'
  'Evidence: *http://localhost*'
  'Evidence: __http://localhost__'
  'Evidence: _http://localhost_'
  'Evidence: ~~http://localhost~~'
  '[http://localhost](https://example.org)'
  '[http://192.168.1.20](https://example.org)'
  '[http://proof.local](https://example.org)'
  'Evidence: **http://[::1]**'
  '[http://[fd12::1]](https://example.org)'
  'Evidence: **http://reader:secret@[::ffff:c0a8:114]:8080**'
  '[https://example.org]/Users/alice/report'
  '**https://example.org**/home/alice/report'
  '[https://example.org][http://localhost]'
  'Evidence: http://localhost./proof'
  'Evidence: http://reader:secret@localhost?report=1'
  'Evidence: http://reader:p*ss@192.168.1.20/report'
  'Evidence: http://reader:p(ss)@192.168.1.20/report'
  "Evidence: http://reader:p'ss@192.168.1.20/report"
  'Evidence: http://reader:p!$&()*+,;=:%40-._~ss@192.168.1.20/report'
  'Evidence: http://reader:p*ss@localhost/report'
  'Evidence: http://@localhost/report'
  'Evidence: https://reader:p(ss)@benchmark.localhost/report'
  "Evidence: http://reader:p'ss@[fd12::1]/report"
  'Evidence: http://reader:p*ss@[::ffff:c0a8:114]:8080/report'
  'Evidence: **http://reader:p*ss@192.168.1.20/report**'
  '[http://reader:p(ss)@192.168.1.20/report](https://example.org)'
  '|https://example.org/report|http://reader:p*ss@192.168.1.20/report|'
  '**https://example.org/report**/home/alice/report'
  '_https://example.org/report_/home/alice/report'
  '_https://example.org_/home/alice/report'
  '(https://example.org/docs/(v1))/home/alice/report'
  '[public](https://example.org/docs/(v1))/home/alice/report'
  "'https://example.org/report'/home/alice/report"
  'Evidence: http://169.254.1.20/report'
  'Evidence: http://0.0.0.0:8000/report'
  'Evidence: https://0.0.0.0./report'
  'Evidence: http://0?report=1'
  'Evidence: http://0.0/report'
  'Evidence: http://0.0.0/report'
  'Evidence: http://000.0.00.000/report'
  'Evidence: http://0x0/report'
  'Evidence: http://0x00.0.0x0.00/report'
  'Evidence: http://[::]:8000/report'
  'Evidence: https://[0:0:0:0:0:0:0:0]/report'
  'Evidence: http://[0000:0000:0000:0000:0000:0000:0000:0000]/report'
  'Evidence: http://[0::0]/report'
  'Evidence: http://[::0.0.0.0]/report'
  'Evidence: http://[0:0:0:0:0:0:0.0.0.0]/report'
  'Evidence: http://[::ffff:0.0.0.0]/report'
  'Evidence: http://[::ffff:0:0]/report'
  'Evidence: http://[0:0:0:0:0:ffff:0000:0000]/report'
  'Evidence: https://[::FFFF:0000:0000]:8000?report=1'
  'Evidence: http://reader:p*ss@[::]:8000/report'
  'Evidence: **http://0.0.0.0:8000/report**'
  '|https://example.org/report|http://[::ffff:0:0]/report|'
  'Evidence: http://[fd12::1]/report'
  'Evidence: https://[fc00::1]:8080?report=1'
  'Evidence: http://[fe80::1%25en0]/report'
  'Evidence: http://[::1]?report=1'
  'Evidence: http://[0:0:0:0:0:0:0:1]/report'
  'Evidence: http://[::ffff:192.168.1.20]/report'
  'Evidence: http://[::ffff:c0a8:114]/report'
  'Evidence: http://[::ffff:7f00:1]/report'
  'Evidence: http://[::ffff:a00:1]/report'
  'Evidence: http://[::ffff:a9fe:114]/report'
  'Evidence: http://[::ffff:ac10:1]/report'
  'Evidence: http://[::ffff:ac1f:ffff]/report'
  'Evidence: http://[0:0:0:0:0:ffff:0a00:0001]/report'
  'Evidence: https://[::FFFF:C0A8:0114]:8080?report=1'
  'Evidence: https://proof.local?report=1'
  'Public then private: https://example.org/report http://localhost?report=1'
  '|https://example.org/results|http://192.168.1.20/report|'
  '|http://192.168.1.20/report|https://example.org/results|'
  '|https://example.org/results|/Users/alice/report|'
  '|/home/alice/report|https://example.org/results|'
  '|https://example.org/results|C:\Users\alice\report|'
  '|https://example.org/results|http://[::ffff:c0a8:114]/report|'
  '[https://example.org/results](http://localhost?report=1)'
  '[https://example.org/results](/home/alice/report)'
  'Evidence: https://proof.local/report'
  'Evidence: http://192.168.1.20/private/report.md'
  'Evidence: http://10.0.0.5/proof'
  'Evidence: http://172.16.0.1/proof'
  'Evidence: https://172.31.255.254:8080/proof'
  'Private proof: report.md'
  '_/Users/alice/report.md_'
  '__/home/alice/report.md__'
  '_/root/report.md_'
  '_/private/var/folders/example/report.md_'
  '_/tmp/claude-501/report.md_'
  '_/workspace/firstmate/data/report.md_'
  '_C:\Users\alice\report.md_'
  '_C:/Users/alice/report.md_'
  '_.no-mistakes/runs/report.md_'
  '__.treehouse/report.md__'
  '_Private proof: report.md_'
  '_Private evidence: report.md_'
  '_Local proof: report.md_'
  '_Local evidence: report.md_'
  '/./Users/alice/report.md'
  '/srv/../home/alice/report.md'
  '/Users/alice/../../tmp/report.md'
  '/Users//alice/report.md'
  '/private//tmp/claude-501/report.md'
)
for text in "${unsafe[@]}"; do
  printf '%s\n' "$text" > "$TMP_ROOT/input"
  cp "$TMP_ROOT/input" "$TMP_ROOT/before"
  if "$CHECK" "$TMP_ROOT/input" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
    fail "accepted private reference"
  fi
  cmp -s "$TMP_ROOT/input" "$TMP_ROOT/before" || fail "mutated private evidence"
  assert_grep 'line 1' "$TMP_ROOT/err" 'missing location-only diagnostic'
  grep -Fq "$text" "$TMP_ROOT/err" && fail "echoed sensitive input"
done
pass "private references are rejected without disclosure or mutation"

# Evidence citations stay refused even when spelled with ~ or a <user> placeholder,
# and the refusal does not steer the writer toward that ineffective rewrite.
for text in 'Benchmark report: ~/firstmate/data/<task>/report.md' \
  'Benchmark report: /Users/<user>/firstmate/data/<task>/report.md' \
  'Task status: ~/firstmate/state/<task>.status' \
  'Task status: <home>/firstmate/state/<task>.status'; do
  printf '%s\n' "$text" > "$TMP_ROOT/input"
  if "$CHECK" "$TMP_ROOT/input" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
    fail 'accepted placeholder-spelled evidence citation'
  fi
  grep -Eq '~|placeholder|<user>|<session>' "$TMP_ROOT/err" && fail 'refusal suggested a placeholder rewrite'
done
"$CHECK" --help > "$TMP_ROOT/help"
assert_grep 'placeholder only to document a personal or generic path' "$TMP_ROOT/help" 'help does not limit placeholders to generic paths'
assert_grep 'Remove a local evidence citation (Firstmate data/state' "$TMP_ROOT/help" 'help does not require removing evidence citations'
pass "placeholder-spelled evidence citations stay refused without rewrite advice"

for text in 'Enable it with touch ~/firstmate/config/ready-after-green' \
  'Clone into ~/firstmate/projects/foo/' \
  'Clone into <home>/firstmate/projects/foo/' \
  'Settings live in /Users/<user>/firstmate/config/'; do
  printf '%s\n' "$text" > "$TMP_ROOT/input"
  "$CHECK" "$TMP_ROOT/input" > /dev/null 2> "$TMP_ROOT/err" || fail "refused generic Firstmate config/projects example"
done
pass "generic Firstmate config and projects examples remain valid"

cat > "$TMP_ROOT/public" <<'EOF'
Benchmarks passed 50 iterations with zero failed oracle comparisons.
Source: tests/benchmark.test.sh; state/parser.go; data/schema/report.md.
Relative directories: src/home/components/, src/Users/components/, src/root/components/.
Relative dot directories: src/./home/components/, src/other/../home/components/.
Public proof: https://github.com/example/repo/actions/runs/123
Public URL paths stay intact: https://example.org/home/example/report.md
Public host outside the private range: https://172.32.0.1/proof
Public IPv6 host: https://[2606:4700:4700::1111]/report
Public HTML attributes: <a href="//example.org/home/alice">Report</a>, <a href = '//example.org/Users/alice'>Report</a>.
Public JSON references: {"report":"//example.org/home/alice"}, ["//example.org/Users/alice","//example.net/home/alice"].
Public quoted URL punctuation: {"report":"//example.org/docs/(v1)/home/alice"}.
Public wrapped scheme-relative authorities: _//example.org/home/alice_, [report](//example.org/home/alice).
Public redundant URL separators: https://example.org/docs//home/alice.
Public URL dot components: https://example.org/./home/alice, https://example.org/docs/../Users/alice.
Generic wrapped examples: _~/.config/app_, __/tmp/example.txt__, _/usr/bin/env_.
Public alternative authorities: //example.org/home/alice, https://%65xample.org/home/alice.
Public numeric authorities: http://134744072/home/alice, http://0x08080808/home/alice, http://010.010.010.010/home/alice, http://8.526344/home/alice.
Public mapped hosts: http://[::ffff:808:808]/report, http://[::ffff:8.8.8.8]/report.
Public zero-containing addresses: https://8.8.0.1/report, https://[2001:4860:4860::8888]/report.
Public unspecified lookalikes: https://0.0.0.0.example.org/report, https://example.org/0.0.0.0/report.
Public mapped range boundaries: http://[::ffff:ac0f:ffff]/report, http://[::ffff:ac20:1]/report.
Public table: |https://example.org/home/alice|https://example.net/Users/alice|
Public link: [https://example.org/results](https://example.net/home/alice)
Public Markdown: **https://example.org/home/alice**, _https://example.org/report_, ~~https://example.org/report~~.
Public IPv6 Markdown: [https://[2606:4700:4700::1111]/home/alice](https://example.org/report).
Public IPv6 credentials: https://reader:password@[2606:4700:4700::1111]/Users/alice
Public URL underscores: https://example.org/some_report/home/alice
Public authorities: https://localhost.example.org?report=1, https://proof.local.example.org/report.
Public localhost lookalikes: https://benchmark.localhost.example.org/report, https://notlocalhost.example.org/report.
Public localhost path: https://example.org/benchmark.localhost/report.
Public URL components: https://example.org?next=http-localhost, https://example.org/#localhost.
Public URL credentials: https://localhost@example.org/report
Public credential punctuation: https://reader:p*ss@example.org/home/alice, https://reader:p(ss)@example.org/home/alice, https://reader:p'ss@example.org/home/alice.
Public credential subdelimiters: https://reader:p!$&'()*+,;=:%40-._~ss@example.org/home/alice.
Public credential IPv6: https://reader:p*ss@[2606:4700:4700::1111]/home/alice.
Public empty userinfo: https://@example.org/home/alice.
Public path punctuation: https://example.org/docs/(v1)/home/alice, https://example.org/docs/*/home/alice, https://example.org/docs/o'brien/home/alice.
Public nested parentheses: https://example.org/docs/(v1(test))/home/alice.
Public unwrapped parentheses: https://example.org/docs/)v1/home/alice, https://example.org/docs/(v1/home/alice.
Public query and fragment: https://example.org?next=(v1)/home/alice, https://example.org#section'(v1)/home/alice.
Public wrapped paths: (https://example.org/docs/(v1)/home/alice), 'https://example.org/docs/(v1)/home/alice'.
Public Markdown paths: **https://example.org/docs/(v1)/home/alice**, _https://example.org/some_report/home/alice_.
Public Markdown credentials: [http://reader:p(ss)@example.org/home/alice](https://example.org/report).
Intended system examples: /usr/bin/env, /etc/hosts and /dev/null.
Web route example: /api/v1/users.
Generic maintainer examples: ~/.factory/settings.json, ~/.factory/..., ~/.config/..., /opt/homebrew, /tmp/.
Other generic examples: /usr/local, /etc, /tmp/example.txt, ~/.config/app/settings.json.
Generic placeholders: /Users/<user>/project/notes.txt, /home/<name>/notes.txt, C:\Users\<name>\notes.txt, /private/tmp/claude-<uid>/notes.txt.
Terminal placeholders: /Users/<user>, /home/<name>, C:\Users\<name>.
Terminal session placeholders: /tmp/claude-<uid>, `/private/tmp/claude-<session>`.
EOF
"$CHECK" "$TMP_ROOT/public" || fail 'valid public explanation rejected'
"$CHECK" - < "$TMP_ROOT/public" || fail 'stdin public explanation rejected'
pass "repository paths, public URLs, system examples and useful facts survive"

for directory in data state config projects; do
  for root in "/srv/operator-home/$directory" "/srv/override-$directory"; do
    for separator in '' '/' '//'; do
      for suffix in '' '/bench/report.md' '.' '. Then retry.' '.)' '...'; do
        printf 'Benchmark report: %s%s\n' "$root" "$suffix" > "$TMP_ROOT/input"
        cp "$TMP_ROOT/input" "$TMP_ROOT/before"
        if FM_HOME="/srv/operator-home$separator" FM_DATA_OVERRIDE="/srv/override-data$separator" \
          FM_STATE_OVERRIDE="/srv/override-state$separator" FM_CONFIG_OVERRIDE="/srv/override-config$separator" \
          FM_PROJECTS_OVERRIDE="/srv/override-projects$separator" "$CHECK" "$TMP_ROOT/input" \
          > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
          fail 'accepted configured or overridden private root'
        fi
        cmp -s "$TMP_ROOT/input" "$TMP_ROOT/before" || fail 'mutated configured private reference'
        ! grep -Fq "$root" "$TMP_ROOT/err" || fail 'disclosed configured private root'
        if FM_HOME="/srv/operator-home$separator" "$CHECK" "$TMP_ROOT/input" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
          if [ "$root" = "/srv/operator-home/$directory" ]; then fail 'accepted configured private root'; fi
        fi
      done
      for suffix in '.backup/report.md' '-backup/report.md' '_backup/report.md' 'base/report.md'; do
        printf 'Generic example: %s%s\n' "$root" "$suffix" > "$TMP_ROOT/input"
        FM_HOME="/srv/operator-home$separator" FM_DATA_OVERRIDE="/srv/override-data$separator" \
          FM_STATE_OVERRIDE="/srv/override-state$separator" FM_CONFIG_OVERRIDE="/srv/override-config$separator" \
          FM_PROJECTS_OVERRIDE="/srv/override-projects$separator" "$CHECK" "$TMP_ROOT/input" \
          || fail 'private-directory name lookalike rejected'
      done
    done
  done
done
printf '%s\n' '/srv/operator-home/database/report.md' 'https://example.org/srv/operator-home/data/report.md' > "$TMP_ROOT/input"
FM_HOME=/srv/operator-home "$CHECK" "$TMP_ROOT/input" || fail 'private-root lookalikes rejected'
pass "configured and overridden private directories are refused at their boundaries"

for directory in data state config projects; do
  for root in "/srv/operator-home//$directory" "/srv//override-$directory"; do
    for wrapper in '' '_' '__'; do
      for suffix in '' '/report.md'; do
        printf 'Evidence: %s%s%s%s\n' "$wrapper" "$root" "$suffix" "$wrapper" > "$TMP_ROOT/input"
        if FM_HOME=/srv/operator-home/ FM_DATA_OVERRIDE=/srv/override-data/ \
          FM_STATE_OVERRIDE=/srv/override-state/ FM_CONFIG_OVERRIDE=/srv/override-config/ \
          FM_PROJECTS_OVERRIDE=/srv/override-projects/ "$CHECK" "$TMP_ROOT/input" \
          > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
          fail 'accepted wrapped or redundant-separator private root'
        fi
        ! grep -Fq "$root" "$TMP_ROOT/err" || fail 'disclosed wrapped private root'
      done
    done
  done
done
pass "Markdown and redundant separators cannot conceal private roots"

mkdir -p "$TMP_ROOT/operator-home"
for configured_home in . './' 'unused/..' '../operator-home/.' "$TMP_ROOT/operator-home/unused/.."; do
  for directory in data state config projects; do
    for root in "$TMP_ROOT/operator-home/$directory" "$TMP_ROOT/relative-$directory"; do
      printf 'Benchmark report: %s/report.md\n' "$root" > "$TMP_ROOT/input"
      cp "$TMP_ROOT/input" "$TMP_ROOT/before"
      if (cd "$TMP_ROOT/operator-home" && FM_HOME="$configured_home" \
        FM_DATA_OVERRIDE=../relative-data/. FM_STATE_OVERRIDE=../unused/../relative-state \
        FM_CONFIG_OVERRIDE="$TMP_ROOT/unused/../relative-config" FM_PROJECTS_OVERRIDE=../relative-projects/./ \
        "$CHECK" "$TMP_ROOT/input") > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
        fail 'accepted canonical private reference with dot-component configuration'
      fi
      cmp -s "$TMP_ROOT/input" "$TMP_ROOT/before" || fail 'mutated canonical private reference'
      ! grep -Fq "$root" "$TMP_ROOT/err" || fail 'disclosed canonical private root'
    done
  done
  (cd "$TMP_ROOT/operator-home" && FM_HOME="$configured_home" "$CHECK" "$TMP_ROOT/public") \
    || fail 'relative home rejected generic public examples'
done
pass "relative homes and directory overrides protect canonical private references"

for directory in data state config projects; do
  for root in "/srv/operator-home/./$directory" "/srv/unused/../operator-home/$directory" \
    "/srv/operator-home/$directory/../$directory" "/srv/./override-$directory" \
    "/srv/unused/../override-$directory"; do
    for configured_home in /srv/operator-home /srv/operator-home/. /srv/unused/../operator-home; do
      printf 'Benchmark report: _%s/report.md_\n' "$root" > "$TMP_ROOT/input"
      cp "$TMP_ROOT/input" "$TMP_ROOT/before"
      if FM_HOME="$configured_home" FM_DATA_OVERRIDE=/srv/./override-data \
        FM_STATE_OVERRIDE=/srv/unused/../override-state FM_CONFIG_OVERRIDE=/srv/override-config/. \
        FM_PROJECTS_OVERRIDE=/srv/override-projects "$CHECK" "$TMP_ROOT/input" \
        > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
        fail 'accepted dot-component private reference'
      fi
      cmp -s "$TMP_ROOT/input" "$TMP_ROOT/before" || fail 'mutated dot-component private reference'
      ! grep -Fq "$root" "$TMP_ROOT/err" || fail 'disclosed dot-component private reference'
    done
  done
done
pass "configured and canonical private spellings receive the same refusal"

for directory in data state config projects; do
  for root in "/srv/operator home/$directory" "/srv/operator home/./$directory" \
    "/srv/unused/../operator home//$directory" "/srv/override $directory" \
    "/srv/./override $directory" "/srv/unused/../override $directory"; do
    for quote in '' '"' "'" '`'; do
      printf 'Benchmark report: %s%s/report.md%s\n' "$quote" "$root" "$quote" > "$TMP_ROOT/input"
      cp "$TMP_ROOT/input" "$TMP_ROOT/before"
      if FM_HOME='/srv/operator home/.' FM_DATA_OVERRIDE='/srv/override data/.' \
        FM_STATE_OVERRIDE='/srv/./override state' FM_CONFIG_OVERRIDE='/srv/unused/../override config' \
        FM_PROJECTS_OVERRIDE='/srv/override projects/' "$CHECK" "$TMP_ROOT/input" \
        > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
        fail 'accepted private reference containing spaces'
      fi
      cmp -s "$TMP_ROOT/input" "$TMP_ROOT/before" || fail 'mutated space-containing private reference'
      ! grep -Fq "$root" "$TMP_ROOT/err" || fail 'disclosed space-containing private reference'
    done
  done
  printf 'Source: src/home/components/; report: /srv/operator home/./%s/report.md\n' "$directory" > "$TMP_ROOT/input"
  if FM_HOME='/srv/operator home' "$CHECK" "$TMP_ROOT/input" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
    fail 'relative directory concealed a later private reference'
  fi
done
pass "complete quoted and unquoted private roots retain spaces during normalization"

for name in 'operator (work)' "operator's work" 'operator [work]' 'operator {work}' 'operator *work*'; do
  for directory in data state config projects; do
    for root in "/srv/$name/$directory" "/srv/$name/./$directory" "/srv/$name//unused/../$directory" \
      "/srv/override $name/$directory/."; do
      for quote in '' '"' '`'; do
        printf 'Benchmark report: %s%s/report.md%s\n' "$quote" "$root" "$quote" > "$TMP_ROOT/input"
        cp "$TMP_ROOT/input" "$TMP_ROOT/before"
        if FM_HOME="/srv/$name/." FM_DATA_OVERRIDE="/srv/override $name/data/." \
          FM_STATE_OVERRIDE="/srv/override $name/state/." FM_CONFIG_OVERRIDE="/srv/override $name/config/." \
          FM_PROJECTS_OVERRIDE="/srv/override $name/projects/." "$CHECK" "$TMP_ROOT/input" \
          > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
          fail 'accepted punctuation-containing private reference'
        fi
        cmp -s "$TMP_ROOT/input" "$TMP_ROOT/before" || fail 'mutated punctuated private reference'
        ! grep -Fq "$root" "$TMP_ROOT/err" || fail 'disclosed punctuated private reference'
      done
    done
  done
  FM_HOME="/srv/$name/." "$CHECK" "$TMP_ROOT/public" || fail 'punctuated home rejected public references'
done
pass "complete configured roots match directory punctuation without tokenizing it"

for reference in '/srv/unused(work)/../h/data/report.md' "/srv/a,b/x'y'/../../h/state/log" \
  '/srv/unused(work)/./../h/config/x'; do
  printf 'Benchmark report: %s\n' "$reference" > "$TMP_ROOT/input"
  if FM_HOME=/srv/h "$CHECK" "$TMP_ROOT/input" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
    fail 'accepted punctuated dot-component spelling of a private root'
  fi
done
printf 'Benchmark report: /srv/unused(work)/../other/data/report.md\n' > "$TMP_ROOT/input"
FM_HOME=/srv/h "$CHECK" "$TMP_ROOT/input" || fail 'rejected punctuated path outside the configured roots'
pass "dot components recover private roots after punctuated directory names"

line=$(printf 'see /usr/lib/a (work) word %.0s' $(seq 1500))
printf '%s%s%s\n' "$line" "$(printf '/a,/a(/a_/a+%.0s' $(seq 1500))" \
  "$(printf '/x,/../x(/./%.0s' $(seq 1500))" > "$TMP_ROOT/long-public"
printf '%sBenchmark report: /srv/operator home/./data/report.md\n' "$line" > "$TMP_ROOT/long-private"
started=$SECONDS
FM_HOME='/srv/operator home' "$CHECK" "$TMP_ROOT/long-public" || fail 'long public line was rejected'
if FM_HOME='/srv/operator home' "$CHECK" "$TMP_ROOT/long-private" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
  fail 'long line hid a private root'
fi
[ $((SECONDS - started)) -le 10 ] || fail 'long single-line text was not checked promptly'
pass "multi-kilobyte single-line text is checked in linear passes"

# Consume the command from the rendered delivery instructions, not source bytes.
for mode in direct-PR no-mistakes; do
  fm_dod_block "$mode" example-task > "$TMP_ROOT/$mode.md"
  command=$(awk '/owns the public-evidence policy/ { sub(/^`/, ""); sub(/`.*/, ""); print; exit }' "$TMP_ROOT/$mode.md")
  [ -n "$command" ] || fail "$mode omitted the publication check"
  if printf '%s\n' 'Private proof: /Users/example/private/report.md' | bash -c "$command -" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
    fail "$mode generated command accepted private proof"
  fi
  bash -c "$command -" < "$TMP_ROOT/public" || fail "$mode generated command rejected public facts"
  awk '/placeholder/ && !/evidence citation/ { found = 1 } END { exit found ? 0 : 1 }' "$TMP_ROOT/$mode.md" \
    && fail "$mode recommends placeholders without excluding evidence citations"
done
pass "both generated delivery paths execute the same publication policy"

# The real public reply interface must refuse before recording or transport.
for method in answer followup; do
  home="$TMP_ROOT/$method"
  mkdir -p "$home"
  args=()
  [ "$method" = answer ] || args=(--followup)
  for text in 'Private proof: /Users/example/private/report.md' \
    '<a href="//192.168.1.20/report">Benchmark report</a>' \
    "<a href='//localhost/report'>Benchmark report</a>" \
    '{"report":"//localhost/report"}' \
    '["//[fd12::1]/report"]' \
    '[report](//192.168.1.20/report)' \
    'Evidence: http://3232235796/report' \
    'Evidence: http://0xc0a80114/report' \
    'Evidence: http://0300.0250.1.024/report' \
    'Evidence: http://local%68ost/report' \
    "Benchmark report: _$home//data/bench/report.md_" \
    "Benchmark report: _$home//state/report.md_" \
    "Benchmark report: _$home//config/report.md_" \
    "Benchmark report: _$home//projects/report.md_" \
    "Benchmark report: _$TMP_ROOT//override-data/report.md_" \
    "Benchmark report: _$TMP_ROOT//override-state/report.md_" \
    "Benchmark report: _$TMP_ROOT//override-config/report.md_" \
    "Benchmark report: _$TMP_ROOT//override-projects/report.md_" \
    '_/Users/alice/report.md_' \
    '_C:\Users\alice\report.md_' \
    '_.no-mistakes/runs/report.md_' \
    "Benchmark report: $home/./data/report.md" \
    "Benchmark report: $home/./state/report.md" \
    "Benchmark report: $home/./config/report.md" \
    "Benchmark report: $home/./projects/report.md" \
    "Benchmark report: $TMP_ROOT/./override-data/report.md" \
    "Benchmark report: $TMP_ROOT/./override-state/report.md" \
    "Benchmark report: $TMP_ROOT/./override-config/report.md" \
    "Benchmark report: $TMP_ROOT/./override-projects/report.md" \
    "Reports remain in $home/data." \
    "Reports remain in $home/state." \
    "Reports remain in $home/config." \
    "Reports remain in $home/projects." \
    "Reports remain in $TMP_ROOT/override-data." \
    "Reports remain in $TMP_ROOT/override-state." \
    "Reports remain in $TMP_ROOT/override-config." \
    "Reports remain in $TMP_ROOT/override-projects." \
    'Evidence: http://reader:p*ss@192.168.1.20/report' \
    'Evidence: http://0.0.0.0:8000/report' \
    'Evidence: http://[::]:8000/report' \
    'Evidence: http://[::ffff:0:0]/report'; do
    if FM_HOME="$home/./" FM_DATA_OVERRIDE="$TMP_ROOT/./override-data/" FM_STATE_OVERRIDE="$TMP_ROOT/override-state/./" \
      FM_CONFIG_OVERRIDE="$TMP_ROOT/override-config/./" FM_PROJECTS_OVERRIDE="$TMP_ROOT/./override-projects/" \
      FMX_DRY_RUN=1 "$ROOT/bin/fm-x-reply.sh" example-request "${args[@]}" \
      "$text" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
      fail "$method accepted private proof"
    fi
    [ ! -e "$home/state/x-outbox" ] && [ ! -e "$TMP_ROOT/override-state/x-outbox" ] \
      || fail "$method recorded unsafe outbound text"
    ! grep -q '/Users/example' "$TMP_ROOT/err" || fail "$method disclosed rejected text"
    ! grep -Fq '192.168.1.20' "$TMP_ROOT/err" || fail "$method disclosed rejected host"
    ! grep -Fq "$text" "$TMP_ROOT/err" || fail "$method disclosed rejected reference"
  done
  for directory in data state config projects; do
    for root in "$home/$directory" "$TMP_ROOT/relative-$directory"; do
      text="Benchmark report: $root/report.md"
      if (cd "$home" && FM_HOME=. FM_DATA_OVERRIDE=../relative-data/. \
        FM_STATE_OVERRIDE=../unused/../relative-state FM_CONFIG_OVERRIDE=../relative-config/./ \
        FM_PROJECTS_OVERRIDE=../relative-projects/ FMX_DRY_RUN=1 \
        "$ROOT/bin/fm-x-reply.sh" example-request "${args[@]}" "$text") \
        > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
        fail "$method accepted canonical reference with relative configuration"
      fi
      [ ! -e "$home/state/x-outbox" ] && [ ! -e "$TMP_ROOT/relative-state/x-outbox" ] \
        || fail "$method recorded canonical private reference"
      ! grep -Fq "$root" "$TMP_ROOT/err" || fail "$method disclosed canonical private reference"
    done
  done
  (cd "$home" && FM_HOME=. FMX_DRY_RUN=1 FMX_REPLY_PLATFORM=x FMX_REPLY_MAX_CHARS=280 \
    "$ROOT/bin/fm-x-reply.sh" example-request "${args[@]}" \
    'Benchmark: 50 iterations passed without oracle mismatches.') > "$TMP_ROOT/out" 2> "$TMP_ROOT/err" \
    || fail "$method refused useful public validation with relative home"
  for directory in data state config projects; do
    for root in "$home/operator home/./$directory" "$home/./override $directory"; do
      for quote in '' '"'; do
        text="Benchmark report: $quote$root/report.md$quote"
        if FM_HOME="$home/operator home/." FM_DATA_OVERRIDE="$home/override data/." \
          FM_STATE_OVERRIDE="$home/./override state" FM_CONFIG_OVERRIDE="$home/override config/." \
          FM_PROJECTS_OVERRIDE="$home/override projects/" FMX_DRY_RUN=1 \
          "$ROOT/bin/fm-x-reply.sh" example-request "${args[@]}" "$text" \
          > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
          fail "$method accepted private reference containing spaces"
        fi
        [ ! -e "$home/override state/x-outbox" ] || fail "$method recorded space-containing private reference"
        ! grep -Fq "$root" "$TMP_ROOT/err" || fail "$method disclosed space-containing private reference"
      done
    done
  done
  for name in 'operator (work)' "operator's work"; do
    for directory in data state config projects; do
      for root in "$home/$name/./$directory" "$home/override $name/$directory/."; do
        text="Benchmark report: \"$root/report.md\""
        if FM_HOME="$home/$name/." FM_DATA_OVERRIDE="$home/override $name/data/." \
          FM_STATE_OVERRIDE="$home/override $name/state/." FM_CONFIG_OVERRIDE="$home/override $name/config/." \
          FM_PROJECTS_OVERRIDE="$home/override $name/projects/." FMX_DRY_RUN=1 \
          "$ROOT/bin/fm-x-reply.sh" example-request "${args[@]}" "$text" \
          > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
          fail "$method accepted punctuation-containing private reference"
        fi
        [ ! -e "$home/override $name/state/x-outbox" ] || fail "$method recorded punctuated private reference"
        ! grep -Fq "$root" "$TMP_ROOT/err" || fail "$method disclosed punctuated private reference"
      done
    done
  done
  FM_HOME="$home" FMX_DRY_RUN=1 FMX_REPLY_PLATFORM=x FMX_REPLY_MAX_CHARS=280 \
    "$ROOT/bin/fm-x-reply.sh" example-request "${args[@]}" \
    'Source: src/home/components/, src/Users/components/, src/./home/components/.' \
    > "$TMP_ROOT/out" 2> "$TMP_ROOT/err" || fail "$method refused repository-relative directories"
  FM_HOME="$home" FMX_DRY_RUN=1 FMX_REPLY_PLATFORM=x FMX_REPLY_MAX_CHARS=280 \
    "$ROOT/bin/fm-x-reply.sh" example-request "${args[@]}" \
    '<a href="//example.org/home/alice">Report</a>; {"report":"//example.org/Users/alice"}' \
    > "$TMP_ROOT/out" 2> "$TMP_ROOT/err" || fail "$method refused public quoted references"
  FM_HOME="$home/" FMX_DRY_RUN=1 FMX_REPLY_PLATFORM=x FMX_REPLY_MAX_CHARS=280 \
    "$ROOT/bin/fm-x-reply.sh" example-request "${args[@]}" \
    'Benchmark: 50 iterations passed without oracle mismatches.' > "$TMP_ROOT/out" 2> "$TMP_ROOT/err" \
    || fail "$method refused useful public validation"
done
pass "answer and followup refuse private text before their publication boundary"
