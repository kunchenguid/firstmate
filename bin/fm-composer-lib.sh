#!/usr/bin/env bash
# bin/fm-composer-lib.sh - the ONE fleet-wide owner of composer classification:
# every shape a verified harness draws, every glyph, every container proof, and
# the empty|pending|pending-unproven|unknown verdict, shared by every
# session-provider adapter (tmux via bin/fm-tmux-lib.sh, and
# bin/backends/{herdr,orca,cmux,zellij,tern}.sh) and by fm-spawn.sh's kimi
# launch-readiness check.
#
# WHY THIS EXISTS (tasks fm-composer-shellglyph-safety and
# fm-composer-thin-adapter-refactor-r1): the adapters each carried their own
# copy of composer shape knowledge, and every copy drifted. The audited result
# (data/fm-composer-consolidation-audit-s1) was a 5-adapter x 6-harness matrix
# in which no adapter was right about more than five harnesses, no two adapters
# were wrong in the same places, and one harness was unreadable everywhere.
# The consolidation rule that prevents a recurrence: an adapter CAPTURES a
# screen and DESCRIBES its capabilities; it never classifies. A new harness
# shape is taught to fm_composer_classify_screen below, once, and every backend
# that can capture a screen learns it in the same commit.
#
# THE CAPABILITY MODEL: adapters differ in what their capture primitive can
# see, and those differences enter here as DATA (the <caps> argument), never as
# adapter code. Capability differences change how CONFIDENTLY a shape can be
# judged; they never change what the shapes ARE:
#   styled=1    the capture preserves ANSI styling, so ghost/placeholder text
#               is detectable and can be stripped (tmux -e, herdr --format
#               ansi, zellij dump-screen --ansi). With styled=0 (cmux, orca, tern)
#               ghost text is unreadable, so a bare glyph row or left-bar row
#               carrying trailing non-idle text degrades to `unknown` rather
#               than `pending`: the text may be the harness's own idle
#               suggestion, and a false `pending` blocks every safe caller.
#   cursor=1    a cursor row is supplied (tmux #{cursor_y} only). The cursor
#               anchors shape selection: the shape containing the cursor is the
#               composer. Without it, the bottom-most shape wins.
#   identity=1  a native agent identity/state probe exists (herdr `agent get`;
#               the tmux pi foreground-process probe). Identity is what makes
#               Pi's blank separated composer provable; with identity=0 that
#               shape stays `unknown`.
#   cortex=1    the caller proved the pane's foreground process is Cortex Code
#               (tmux exact process name, herdr native agent probe). Opt-in:
#               only then is a TITLED rounded top rule tolerated as a
#               composer; without it a titled box stays ambiguous.
#   cortex=ask  the caller can probe identity lazily (it declares identity=1)
#               and has no foreground-process proof of its own: the verdict
#               is `need-identity` when the bottom-most composer shape is a
#               titled rounded box with an agent prompt glyph, the only
#               shape Cortex's identity could change. A probe answering
#               `cortex` then proves it, as cortex=1 does. Other callers
#               never see this sentinel for a titled box.
#   rows=<n>    the capture's bounded row count (informational).
#
# THE STRICT BLANK-ROW RULE (captain decision blank-row-injection-posture,
# 2026-08-09): a blank or otherwise unidentified input row with no positive
# container proof is `unknown` and callers defer. This replaced tmux's
# permissive "blank cursor row = empty = safe to inject" rule fleet-wide: a
# blank row under the cursor can be a modal dialog, a dead shell between
# transcript rules, or a mid-redraw pane, and the away-mode injector types
# escalations into whatever it calls empty. Positive container proof means one
# of the shapes in the catalogue below.
#
# THE SHAPE CATALOGUE (all verified against real harnesses; byte-level
# captures in data/fm-composer-consolidation-audit-s1/report.md and
# docs/verification/runtime-backends.md):
#   bordered   - a complete boxed composer: a top border, side-bordered content
#                rows of the same family, and a bottom border (grok, kimi,
#                older claude). The bottom border may carry a TITLE (grok
#                writes its model name there). A title embedded in the family's
#                rule is tolerated at the aligned width, including Grok 1.0.44's
#                rounded typed model/effort title with ` · always-approve`; Grok 1.0.5's
#                typed title also permits its proven three-column overhang.
#   bare       - an agent prompt glyph row with no border at all (claude `❯`,
#                codex `›`, muse `⟩`, cursor `→`). The agent glyph is itself the container
#                proof; a bare SHELL glyph (`>` `$` `%` `#`) never is.
#                A bare composer's WRAP region (typed input continuing on the
#                rows beneath the glyph row) is bounded by blank rows, by
#                structural edges, and by the FURNITURE rows a harness draws
#                directly below its composer - omp's status row and
#                braille-only animation rows (declared once below, next to
#                the idle placeholders) - none of which is ever typed input.
#   left-bar   - opencode: rows prefixed by a heavy left bar `┃` with no
#                closing border, holding the idle hint, blank rows, and a
#                mode/model footer line.
#   separated  - pi: content rows between two solid horizontal `─` rules, no
#                glyph and no side border. Provable only with a live agent
#                identity reporting an idle/done pi (herdr `agent
#                get`; the tmux foreground-process probe), because a blank
#                region between two transcript rules is otherwise exactly the
#                strict rule's unidentifiable blank row.
#                A separated pair that closes over a bare AGENT-GLYPH row is a
#                different, self-proving thing: real claude 2.x draws exactly
#                that (`─` rule, `❯`+NBSP, `─` rule), so the glyph inside the
#                pair carries the shape and no identity is needed.
#   muse       - Muse Code 1.4.14: a prompt row (`❯` in 1.4.14, `⟩` in
#                0.1.0) between a titled top rule carrying `Voice input
#                (... to start)` and a solid bottom rule, with a
#                middle-dot status footer (`muse-wonder-1.0 · high ·
#                <path> · YOLO`) as the screen's last non-blank row. Its
#                rotating suggestion placeholder is drawn with only
#                ESC[0m before it - no dim or dark foreground - so ghost
#                stripping cannot prove it; it is recognised only inside
#                this container and only against Muse's own suggestion
#                catalogue below. Any other text in that row is typed
#                input.
#
# THE COMPOSER FOOTER ZONE (task firstmate-doorbell-vals-pending-p1): a
# harness draws its own furniture BELOW the composer - a user statusLine, a
# permission-mode hint - and the cursorless "bottom-most shape wins" rule
# looks exactly there. `→` (U+2192) is Cursor's prompt glyph but ordinary text
# everywhere else, so a statusLine opening with `→` was selected as a bare
# composer, swallowed the hint row under it as wrapped input, and answered
# `pending` on a visibly empty pane; `fm_task_inbox_ring` defers on exactly
# that verdict, so every steer to a claude worker on herdr was skipped
# (measured live 2026-09-20, claude 2.1.236 on herdr 0.8.0, three of five
# panes). The rule is owned once, by the cursorless selection boundary: an
# ENVELOPE that CLOSED over an agent prompt glyph is a proven composer
# container, so a BARE candidate among the contiguous non-blank rows below its
# closing row is that composer's own footer furniture and not a composer. The
# proven envelope is selected instead; when its proving glyph row is itself
# borderless, that row is the bare candidate it stood for, and the envelope's
# staleness probe resumes past the zone.
#
# THE ASYMMETRY that bounds it: `empty` is the one verdict that authorizes
# fm-send to type into a pane, so this rule may move a verdict only toward
# REFUSING, never toward `empty`. A false refusal costs one undelivered
# message; a false `empty` overwrites a visible draft or types into a working
# agent. So the zone counts only when EVERY row in it is demonstrably furniture
# (_fm_composer_row_is_composer_furniture): one unclaimed activity row
# (`Working on request...`) makes the whole run activity and the envelope above
# it stale, and a row leading with the SAME glyph the envelope was proven by
# (`❯ my typed draft`) is a live composer that keeps winning. The one exception
# is the selected row of Claude 2.1.291's slash-command popup, which carries
# that glyph too (_fm_composer_bare_is_popup_selection). Where a shape
# cannot demonstrate which it is, the refusal is the answer. The zone is
# bounded further by a blank row, and an envelope that closed over no glyph row
# (codex's `permissions: YOLO mode` startup banner) proves nothing and demotes
# nothing.
# The Kimi sibling of this rule: Kimi 2.1.1's shell-glyph box never proves a
# zone, but it pins its status bar and context cell directly below itself, so
# the staleness probe owns that footer separately through the pair proof at
# FM_COMPOSER_KIMI_CONTEXT_RE_DEFAULT, under the same every-row-demonstrably-
# furniture standard.
#
# COVERAGE: this is exercised for the bordered box and the pi separator pair,
# the two shapes claude 2.x renders. The opencode left bar is wired in for the
# same treatment but is UNEXERCISED - every left-bar row this repo records
# leads with plain text, and opencode's own prompt character is `>`, a SHELL
# glyph deliberately outside the agent set, so no opencode shape recorded here
# can prove a left-bar envelope and open a zone under it.
#
# THE SAFETY RULE for glyphs: a bare shell prompt glyph (`>` `$` `%` `#`) -
# what a pane shows once its agent has exited to a plain login shell - is a
# genuine empty agent composer ONLY inside a bordered container. On a bare row
# it is a dead-shell prompt and classifies `unknown` (never a safe injection
# target). A `$` followed immediately by a digit is Pi's cost footer, not this
# prompt (`FM_COMPOSER_PI_STATUS_RE_DEFAULT`).
# The AGENT glyphs `❯` (claude), `›` (codex), `⟩` (U+27E9, muse),
# `→` (U+2192, cursor), and `❭` (U+276D, devin) are a genuine empty agent
# composer either way.
# Both glyph sets are declared
# exactly once below; every decision reaches them through the declarations.
#
# GHOST/PLACEHOLDER TEXT (task afk-herdr-false-pending): a harness fills an
# otherwise-empty composer with de-emphasized ghost text - claude's rotating
# prompt suggestion, codex's idle suggestion, grok's placeholder, or cursor's
# idle placeholder - which a
# plain capture cannot tell apart from text a human typed. codex-cli 0.154.0
# draws its `Ask Codex to do anything` placeholder as SGR-2 dim text after the
# bare `›` glyph, which fm_composer_strip_ghost removes.
# fm_composer_strip_ghost is the ONE ANSI-aware extractor of "real typed
# content": it drops every de-emphasized run - dim/faint (SGR 2) AND a
# dark/muted TRUECOLOR foreground - and keeps only normal-intensity,
# normally-coloured text.
# Ghost stripping is a STYLE test, so it cannot see furniture a harness draws
# at normal intensity: codex-cli 0.154.0 animates a braille "starfield" around
# its idle composer in greys on both sides of the ghost luminance ceiling, so
# the brighter cells survive the strip and used to read as typed input. Those
# cells are recognised by SHAPE instead (fm_composer_strip_braille, declared
# next to the idle placeholders below), and only
# where a bare composer's furniture can sit: behind the glyph row's content
# and on the rows that bound its wrap region.
#
# UNICODE WHITESPACE (issue #1988; open PRs #1995/#2047 target the same
# defect and #1995's naming is adopted here so the implementations converge):
# a harness may separate its prompt glyph from composer content with a
# non-ASCII space. Real claude 2.x draws its EMPTY composer as exactly `❯`
# followed by U+00A0 NO-BREAK SPACE. POSIX `[[:space:]]` includes U+00A0 only
# under some locales, so every trim used to be locale-dependent: the same live
# pane read `empty` under a UTF-8 shell and `pending` under LC_ALL=C (a
# daemon, launchd, or ssh context), deferring every away-mode escalation.
# fm_composer_normalize_trim_var is the one fix: it maps every code point
# Unicode gives the property White_Space=Yes outside ASCII onto a plain ASCII
# space before any trim or comparison, byte-exactly, so the verdict cannot
# depend on the ambient locale. Glyph strips use literal byte-exact pattern
# removal for the same reason: `${v#?}` removes one BYTE under LC_ALL=C and
# one CHARACTER under UTF-8, which used to leave partial multibyte residue.
#
# Re-sourcing is a cheap idempotent redefinition, so this file needs no
# include guard (matching bin/fm-tmux-lib.sh).

# fm_composer_strip_ansi: drop every CSI escape sequence, leaving plain text.
# Used for STRUCTURAL row/shape detection, where ghost text must be KEPT so the
# composer box border or bare prompt glyph is still visible; content extraction
# uses fm_composer_strip_ghost instead. Reads the styled text on stdin and prints
# plain text (stdin-only, matching fm_composer_strip_ghost). The character class
# includes ':' so an ITU colon-form SGR (38:2::r:g:b) is stripped whole, not left
# with a dangling tail.
fm_composer_strip_ansi() {
  local text='' esc=$'\033'
  IFS= read -r -d '' text || true
  case "$text" in
    *"$esc"*) printf '%s' "$text" | LC_ALL=C sed "s/${esc}\\[[0-9;:?]*[[:alpha:]]//g" ;;
    *) printf '%s' "$text" ;;
  esac
}

# Every code point Unicode gives the property White_Space=Yes that lies OUTSIDE
# ASCII, as UTF-8 byte sequences. Built from octal escapes rather than written
# literally so each entry stays reviewable in source instead of being an
# invisible character:
#   U+0085 NEXT LINE                  U+00A0 NO-BREAK SPACE
#   U+1680 OGHAM SPACE MARK           U+2000..U+200A EN QUAD..HAIR SPACE
#   U+2028 LINE SEPARATOR             U+2029 PARAGRAPH SEPARATOR
#   U+202F NARROW NO-BREAK SPACE      U+205F MEDIUM MATHEMATICAL SPACE
#   U+3000 IDEOGRAPHIC SPACE
# ASCII whitespace is absent because POSIX `[[:space:]]` already covers it.
# U+200B ZERO WIDTH SPACE is deliberately absent: Unicode gives it
# White_Space=No (a format character), so listing it would substitute this
# owner's own guess for the property it claims to follow. The live harness
# guard (bin/fm-test-run.sh, live-harness-optin) is what catches a harness
# that starts drawing its composer with a character outside this property.
FM_COMPOSER_UNICODE_SPACES=()
for _fm_composer_space_octal in \
  '\0302\0205' '\0302\0240' '\0341\0232\0200' \
  '\0342\0200\0200' '\0342\0200\0201' '\0342\0200\0202' '\0342\0200\0203' \
  '\0342\0200\0204' '\0342\0200\0205' '\0342\0200\0206' '\0342\0200\0207' \
  '\0342\0200\0210' '\0342\0200\0211' '\0342\0200\0212' \
  '\0342\0200\0250' '\0342\0200\0251' '\0342\0200\0257' \
  '\0342\0201\0237' '\0343\0200\0200'; do
  printf -v _fm_composer_space_utf8 '%b' "$_fm_composer_space_octal"
  FM_COMPOSER_UNICODE_SPACES+=("$_fm_composer_space_utf8")
done
unset -v _fm_composer_space_octal _fm_composer_space_utf8

printf -v _FM_COMPOSER_WS_C2 '%b' '\0302'
printf -v _FM_COMPOSER_WS_E280 '%b' '\0342\0200'

# fm_composer_normalize_spaces_var: the ONE Unicode-whitespace mapping.
# Replaces in place through the named variable so no caller needs a subshell.
# Substitution, never deletion: deleting would silently join "foo<NBSP>bar"
# into one token, while a space preserves the separation the harness drew.
fm_composer_normalize_spaces_var() {  # <varname>
  local LC_ALL=C __fmns_name=$1 __fmns_text=${!1} __fmns_space
  case "$__fmns_text" in
    *"$_FM_COMPOSER_WS_C2"*|*"$_FM_COMPOSER_WS_E280"*|*"${FM_COMPOSER_UNICODE_SPACES[2]}"*|*"${FM_COMPOSER_UNICODE_SPACES[17]}"*|*"${FM_COMPOSER_UNICODE_SPACES[18]}"*) ;;
    *) return 0 ;;
  esac
  case "$__fmns_text" in
    *"$_FM_COMPOSER_WS_C2"*)
      __fmns_text=${__fmns_text//"${FM_COMPOSER_UNICODE_SPACES[0]}"/ }
      __fmns_text=${__fmns_text//"${FM_COMPOSER_UNICODE_SPACES[1]}"/ }
      ;;
  esac
  case "$__fmns_text" in
    *"$_FM_COMPOSER_WS_E280"*)
      for __fmns_space in "${FM_COMPOSER_UNICODE_SPACES[@]:3:14}"; do
        __fmns_text=${__fmns_text//"$__fmns_space"/ }
      done
      ;;
  esac
  case "$__fmns_text" in
    *"${FM_COMPOSER_UNICODE_SPACES[2]}"*)
      __fmns_text=${__fmns_text//"${FM_COMPOSER_UNICODE_SPACES[2]}"/ } ;;
  esac
  case "$__fmns_text" in
    *"${FM_COMPOSER_UNICODE_SPACES[17]}"*)
      __fmns_text=${__fmns_text//"${FM_COMPOSER_UNICODE_SPACES[17]}"/ } ;;
  esac
  case "$__fmns_text" in
    *"${FM_COMPOSER_UNICODE_SPACES[18]}"*)
      __fmns_text=${__fmns_text//"${FM_COMPOSER_UNICODE_SPACES[18]}"/ } ;;
  esac
  printf -v "$__fmns_name" '%s' "$__fmns_text"
}

# fm_composer_normalize_trim_var: the one whitespace-normalizing trim shared by
# this owner and every structural row scan - map Unicode whitespace onto ASCII
# space, then strip leading and trailing whitespace, in place through the named
# variable. Idempotent, locale-independent.
fm_composer_normalize_trim_var() {  # <varname>
  local __fmnt_name=$1 __fmnt_text
  fm_composer_normalize_spaces_var "$__fmnt_name"
  __fmnt_text=${!__fmnt_name}
  __fmnt_text="${__fmnt_text#"${__fmnt_text%%[![:space:]]*}"}"
  __fmnt_text="${__fmnt_text%"${__fmnt_text##*[![:space:]]}"}"
  printf -v "$__fmnt_name" '%s' "$__fmnt_text"
}

# fm_composer_kiro_scope: 0 when the caller has named the pane's harness as kiro
# through FM_COMPOSER_HARNESS, the one input that turns on the kiro-only composer
# rules (the near-gray ghost ceiling in fm_composer_strip_ghost and the hinted
# idle row, FM_COMPOSER_HINTED_IDLE_RE_DEFAULT). A caller that knows its target's
# recorded harness sets it for its reads (bin/fm-send.sh, bin/fm-control.sh, the
# watcher's and process-event re-rings); an unset or other value leaves every
# read exactly as it was before kiro existed.
fm_composer_kiro_scope() {
  [ "${FM_COMPOSER_HARNESS:-}" = kiro ]
}

# fm_composer_strip_ghost: the ONE fleet-wide ANSI-aware extractor of "real typed
# content" from a captured, styled composer row. Reads the styled line on stdin
# (from `tmux capture-pane -e`, `herdr pane read --format ansi`, or
# `zellij action dump-screen --ansi`) and prints the
# plain, non-ghost text on stdout, dropping:
#   - dim/faint runs (SGR 2): how claude and codex render ghost/suggestion text.
#     A reset (SGR 0) or normal-intensity (SGR 22) ends a dim run.
#   - dark/muted TRUECOLOR foreground runs (SGR 38;2;r;g;b or the colon form
#     38:2::r:g:b) whose perceived luminance (0.299R + 0.587G + 0.114B) is below
#     FM_COMPOSER_GHOST_LUMA_MAX (default 128): how grok renders its placeholder
#     and hint text. A reset (SGR 0), a default-foreground (SGR 39), any base
#     foreground colour (30-37 / 90-97), or a lighter 38;2 foreground ends the
#     dark-foreground run. This assumes a DARK terminal theme, the firstmate
#     fleet reality, where real typed input is bright and only de-emphasised UI
#     is dark; the SGR-2 signal above stays theme-independent. A 256-colour
#     foreground (38;5;n) is NOT luminance-tested - it is palette-dependent and
#     no fleet harness except kiro (below) uses it for ghost text, so it is kept
#     (real text wins: under-stripping merely defers, which the max-defer alarm
#     surfaces, while over-stripping would inject over real input).
# Raising FM_COMPOSER_GHOST_LUMA_MAX is not free: muse draws its `⟩` prompt glyph
# in truecolor 38;2;90;160;255, luminance ~149.9 (verified, muse 0.1.0-R708.1),
# the tightest margin over the 128 default in the fleet. Above ~150 that glyph is
# stripped as ghost text, which is why the bare-glyph fallback below must also
# recognise every agent glyph from the UNSTRIPPED plain row.
# Command Code draws its idle placeholder in truecolor 38;2;138;148;168,
# luminance ~147.3, while its typed text is the default foreground (verified
# live, Command Code 1.74.1 with COLORTERM=truecolor, which its launch pins; a
# 256-colour terminal gets the untested 38;5;145 instead). Raising the fleet-wide
# ceiling to reach it would over-strip other harnesses, so only a screen that the
# backend's identity probe attributes to Command Code is read with a fixed
# ceiling of 160 in its place (fm_composer_classify_screen).
#
# KIRO ONLY: when the caller names the pane's harness as kiro
# (FM_COMPOSER_HARNESS=kiro, see fm_composer_kiro_scope), a NEAR-ACHROMATIC run
# gets a higher ceiling, because kiro draws its idle placeholder in a grey above
# the 128 default. Every other harness, and a read with no harness named, keeps
# exactly the rules above: the wider ceiling read Claude's grey slash-command
# input (38;2;112;112;112, which the herdr payload proof reads with
# FM_COMPOSER_GHOST_LUMA_MAX=0) as a placeholder, so it is not a fleet default.
#   FM_COMPOSER_GHOST_GRAY_LUMA_MAX (default 180) applies when
#   FM_COMPOSER_GHOST_GRAY_SPREAD_MAX (default 12) covers the run's channel
#   spread (max channel minus min channel); every other run keeps the 128 default.
# The gray ceiling only ever RAISES the applicable ceiling. A near-gray run takes
# the higher of the two, so an operator who raises FM_COMPOSER_GHOST_LUMA_MAX
# above 180 still gets that wider strip on gray text as the knob documents.
#   kiro ghost      38;2;158;158;158  luminance 158.0  spread   0  -> stripped
#   grey real text  38;2;206;207;210  luminance 207.0  spread   4  -> kept
#   muse real glyph 38;2;90;160;255   luminance 149.9  spread 165  -> kept
# The same scope also luminance-tests a 256-colour foreground, because kiro
# draws the same grey in whichever encoding the terminal advertises:
# 38;2;158;158;158 on a truecolor pane and 38;5;247 - the identical grey, xterm
# level 158 - on a pane with no COLORTERM. Only the 232-255 greyscale ramp
# (level 8 + (n-232)*10) is tested, because it is the one index range whose RGB
# is fixed by definition rather than by a terminal theme. The 6x6x6 cube's
# r==g==b diagonal is arithmetically grey too and stays untested: kiro has not
# been measured drawing ghost text there, and widening the predicate is how the
# palette-dependence problem the 38;5 carve-out exists for gets in. A chromatic
# index is kept untested rather than converted, and indices 0-15 stay untested
# because every terminal theme remaps them. The base 30-37 / 90-97 foregrounds
# still just end a dark run.
# The dim/faint and dark-foreground states are tracked together as "de-emphasis";
# codes are processed left to right within a sequence, so "ESC[0;2m" reads as dim.
# LC_ALL=C makes awk walk bytes, so multibyte glyphs (e.g. ❯) and de-emphasised
# runs alike pass through or drop intact without locale-dependent classes.
fm_composer_strip_ghost() {
  local grayscope=0 text='' esc=$'\033'
  IFS= read -r -d '' text || true
  case "$text" in
    *"$esc"*) ;;
    *) printf '%s' "$text"; return 0 ;;
  esac
  fm_composer_kiro_scope && grayscope=1
  printf '%s' "$text" | LC_ALL=C awk -v lumamax="${FM_COMPOSER_GHOST_LUMA_MAX:-128}" -v grayscope="$grayscope" \
    -v graylumamax="${FM_COMPOSER_GHOST_GRAY_LUMA_MAX:-180}" \
    -v grayspreadmax="${FM_COMPOSER_GHOST_GRAY_SPREAD_MAX:-12}" '
    function sgr_code(v, b) {
      b = v
      sub(/:.*/, "", b)
      if (b == "") b = "0"
      return b
    }
    function skip_color_payload(a, p, k, mode, code) {
      if (index(a[p], ":") > 0) return p
      if (p >= k) return p
      mode = a[p + 1]
      code = sgr_code(mode)
      if (index(mode, ":") > 0) return p + 1
      if (code == "5") return p + 2
      if (code == "2") return p + 4
      return p + 1
    }
    # ceiling_for: the luminance ceiling that applies to one truecolor run.
    # Outside the kiro scope (grayscope 0) that is always lumamax. Inside it, a
    # NEAR-ACHROMATIC run (max channel minus min channel within grayspreadmax)
    # takes the HIGHER of graylumamax and lumamax, so the gray ceiling only ever
    # raises the applicable ceiling and never reduces an operator-set one.
    # Anything more saturated keeps lumamax.
    function ceiling_for(r, g, b,   hi, lo) {
      if (!grayscope) return lumamax
      hi = r; if (g > hi) hi = g; if (b > hi) hi = b
      lo = r; if (g < lo) lo = g; if (b < lo) lo = b
      if ((hi - lo) > grayspreadmax) return lumamax
      return (graylumamax > lumamax) ? graylumamax : lumamax
    }
    # palette_gray_level: the channel level of a 256-colour index in the 232-255
    # greyscale ramp, and -1 for EVERY other index and for every index outside
    # the kiro scope. A ramp entry has r == g == b, so its level IS its luminance.
    #
    # The ramp alone is deliberate, not an oversight. It is the only index range
    # whose RGB is fixed by definition rather than by a theme, so it needs no
    # palette guessing. The 6x6x6 cube diagonal is arithmetically grey too, but
    # it is NOT tested here: nothing has measured a harness drawing ghost text
    # there, and widening this predicate is how the palette-dependence problem
    # the 38;5 carve-out warns about gets in. The test asserting an index outside
    # 232-255 is untouched exists to hold that line.
    function palette_gray_level(n) {
      if (!grayscope) return -1
      if (n >= 232 && n <= 255) return 8 + (n - 232) * 10
      return -1
    }
    function gray_is_dark(lv) {
      return (lv >= 0 && lv < ceiling_for(lv, lv, lv)) ? 1 : 0
    }
    # fg38_is_dark: 1 when the SGR 38 foreground starting at param p is a
    # TRUECOLOR (38;2 / 38:2), or in the kiro scope a PALETTE GREY (38;5 / 38:5),
    # whose luminance is below the ceiling that applies to it; 0 otherwise (any
    # other palette index, a bright colour, or a malformed run).
    function fg38_is_dark(a, p, k,   spec, nf, f, r, g, b) {
      spec = a[p]
      if (index(spec, ":") > 0) {           # colon form: whole colour in a[p]
        nf = split(spec, f, ":")
        if (f[2] == "5" && nf >= 3) return gray_is_dark(palette_gray_level(f[nf] + 0))
        if (f[2] != "2" || nf < 5) return 0
        r = f[nf - 2] + 0; g = f[nf - 1] + 0; b = f[nf] + 0
        return ((299*r + 587*g + 114*b) / 1000 < ceiling_for(r, g, b)) ? 1 : 0
      }
      if (p + 1 > k) return 0
      if (a[p + 1] == "5") {
        if (p + 2 > k) return 0
        return gray_is_dark(palette_gray_level(a[p + 2] + 0))
      }
      if (a[p + 1] != "2" || p + 4 > k) return 0
      r = a[p + 2] + 0; g = a[p + 3] + 0; b = a[p + 4] + 0
      return ((299*r + 587*g + 114*b) / 1000 < ceiling_for(r, g, b)) ? 1 : 0
    }
    {
      line = $0; out = ""; dim = 0; darkfg = 0; n = length(line); i = 1
      while (i <= n) {
        c = substr(line, i, 1)
        if (c == "\033") {            # ESC: consume a CSI ... final-byte sequence
          j = i + 1
          if (substr(line, j, 1) == "[") {
            j++; params = ""
            while (j <= n) {
              cc = substr(line, j, 1)
              if (cc ~ /[@-~]/) break
              params = params cc; j++
            }
            if (j <= n && substr(line, j, 1) == "m") {   # SGR: update de-emphasis
              if (params == "") params = "0"
              k = split(params, a, ";")
              for (p = 1; p <= k; p++) {
                v = a[p]; code = sgr_code(v)
                if (code == "38") {
                  darkfg = fg38_is_dark(a, p, k, lumamax)
                  p = skip_color_payload(a, p, k)
                } else if (code == "48" || code == "58") {
                  p = skip_color_payload(a, p, k)
                } else if (code == "2") dim = 1
                else if (code == "0") { dim = 0; darkfg = 0 }
                else if (code == "22") dim = 0
                else if (code == "39") darkfg = 0
                else if (code + 0 >= 30 && code + 0 <= 37) darkfg = 0
                else if (code + 0 >= 90 && code + 0 <= 97) darkfg = 0
              }
            }
            if (j <= n) { i = j + 1; continue }
          }
          i = i + 1; continue          # lone/other ESC: drop the ESC byte only
        }
        if (dim == 0 && darkfg == 0) out = out c   # keep only non-de-emphasised bytes
        i++
      }
      print out
    }
  '
}


# --- Delivery-only rendered busy footers (backend-agnostic) -------------------
#
# These live here, in the ONE shared composer/delivery owner, rather than in any
# single backend adapter, because every backend needs them for the SAME job:
# proving a submitted Enter actually landed. Keeping them in bin/fm-tmux-lib.sh
# made cursor's signature reachable only from tmux, even though herdr, zellij,
# cmux, orca, and tern run the same harnesses and face the same acknowledgement
# problem.
#
# This is a DELIVERY guard, deliberately NOT a worker-state source. The semantic
# busy contract - what firstmate records and supervises on - is owned by
# bin/fm-busy-lib.sh, which forbids classifying a harness from rendered text.
# Matching a footer to confirm a keystroke landed is a different question from
# asking what a worker is doing, and the two must not be conflated.
# Delivery-only rendered busy footers per harness. claude/codex: "esc to
# interrupt"; opencode: "esc interrupt"; pi: "Working..."; omp: "Working…"; grok: "Ctrl+c:cancel"; agy: "esc to cancel";
# devin: "esc twice to interrupt" and its "❭ Guide Devin while it works" working composer;
# cortex: "(esc to interrupt)" on its spinner row and "Type to queue message..." in its working composer;
# commandcode: "esc to interrupt" beside a bullet-framed elapsed cell.
# kiro: "Kiro is working".
# Claude's current spinner has a rotating glyph and word, but every active-turn
# line has an ellipsis followed by a parenthesized elapsed duration. Keep this
# signature separate from the shared default because that shape is not generic
# enough to classify arbitrary harness output safely.
# Kimi's anchored moon-phase spinner is separate because bare moon glyphs in
# ordinary output must not classify another harness as busy. Leading whitespace is
# OPTIONAL; whitespace on both sides of the separator is REQUIRED because every
# captured spinner row had it. A zero-whitespace form has NEVER been observed and
# is deliberately not matched. The line end is intentionally unanchored because
# rotating tip text follows and is not required to be present. The idle status
# bar's lowercase `thinking` label and independently rotating tip text are not
# busy signals on their own.
# The full moon-phase set remains locale- and emoji-font-sensitive because Kimi
# exposes no stable ASCII busy token.
# The harness-less default is the UNION of the per-harness tokens below, used
# when a caller has no recorded harness for the pane (the submit cores read the
# baseline and the post-Enter transition this way). cursor's `ctrl+c to stop` is
# part of that union for the same reason the others are: without it a cursor
# submit could never be acknowledged, because cursor parks its terminal cursor
# outside its composer and the composer verdict is therefore always `unknown`.
# agy's `esc to cancel` is part of the union for the same reason: an explicit
# tmux agy endpoint reaches the submit core with no recorded harness, and its
# bare `>` composer verdict is `unknown`, so the busy footer is the only
# turn-started acknowledgement that path can read. kiro's `Kiro is working` is
# in the union for two reasons of its own: the footer renders ON the composer
# row, so a mid-turn composer read is `pending` and only a busy read lets
# fm_composer_queued_enter_verdict convert that to `empty`; and the submit core
# takes its pre-typing baseline with no harness, so without the literal an
# already-busy kiro pane reads `idle` and wrongly arms the idle-to-busy
# confirmation.
FM_DELIVERY_BUSY_REGEX_DEFAULT='esc (to )?interrupt|Working(\.\.\.|…)|Ctrl\+c:cancel|ctrl\+c to stop|esc[[:space:]]+to[[:space:]]+cancel|esc twice to interrupt|^[[:space:]]*❭ Guide Devin while it works$|^[[:space:]]*›[[:space:]]+Kiro is working'
FM_DELIVERY_CLAUDE_BUSY_REGEX_DEFAULT='esc to interrupt|…[[:space:]]+\([0-9]+[smh]'
# Devin 3000.11.1: the working composer and interrupt hint are independent
# delivery signals. Neither is used as semantic worker-state evidence.
FM_DELIVERY_DEVIN_BUSY_REGEX_DEFAULT='esc twice to interrupt|^[[:space:]]*❭ Guide Devin while it works$'
# Cortex Code 1.1.104: the spinner row ends `(esc to interrupt)` and the working
# composer reads `Type to queue message...`, with a `Type to queue next message`
# footer. Independent delivery signals, never semantic worker-state evidence.
FM_DELIVERY_CORTEX_BUSY_REGEX_DEFAULT='\(esc to interrupt\)|Type to queue message\.\.\.|Type to queue next message'
# Command Code 1.74.1 renders one status row while a turn runs, for example
# ` ○ Contemplificating…  esc to interrupt • 2s • ↓ 41`: the `esc to interrupt`
# token and the bullet-framed elapsed cell are independent delivery signals, and
# the idle footer carries neither. Delivery guard only; recorded worker state
# comes from the commandcode-mod writer in bin/fm-busy-lib.sh.
FM_DELIVERY_COMMANDCODE_BUSY_REGEX_DEFAULT='esc to interrupt|•[[:space:]]+[0-9]+[smh]([[:space:]]+[0-9]+[smh])*[[:space:]]+•'
FM_DELIVERY_CODEX_BUSY_REGEX_DEFAULT='esc to interrupt'
FM_DELIVERY_OPENCODE_BUSY_REGEX_DEFAULT='esc interrupt'
FM_DELIVERY_PI_BUSY_REGEX_DEFAULT='Working\.\.\.'
# omp (Oh My Pi) renders its TUI busy line as `Working…` with U+2026 HORIZONTAL
# ELLIPSIS, not Pi's three ASCII dots (verified byte-level on omp 18.1.2,
# re-verified live on 18.1.11 through the Herdr backend). Only the TUI form is
# accepted: every supervised omp pane is the TUI, and the three-dot spelling its
# headless -p mode writes to stderr never reaches a pane. The status row's
# leading braille spinner plus elapsed cell (`⠧ 11s`) is the second, independent
# busy signal, so no single vendor string is load-bearing; its idle form is a
# static identity glyph with no elapsed time.
# The spinner is an alternation of omp 18.1.11's unicode-preset frames (its
# `status` set ⣾⣽⣻⢿⡿⣟⣯⣷ and `activity` set ⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏, read from the
# build that rendered the live `⠧`), declared once for the busy regex and the
# status-row furniture rule below. It is deliberately NOT a bracket range over
# the braille block: GNU grep rejects a range between multibyte endpoints
# ("Invalid collation character"), so `[⠁-⣿]` compiled on macOS and failed
# every omp busy and furniture read on Linux CI.
FM_OMP_SPINNER_FRAMES_RE='(⠋|⠙|⠹|⠸|⠼|⠴|⠦|⠧|⠇|⠏|⣾|⣽|⣻|⢿|⡿|⣟|⣯|⣷)'
FM_DELIVERY_OMP_BUSY_REGEX_DEFAULT='Working…|^[[:space:]]*'"$FM_OMP_SPINNER_FRAMES_RE"'[[:space:]]+[0-9]+[smh]'
FM_DELIVERY_GROK_BUSY_REGEX_DEFAULT='Ctrl\+c:cancel'
# cursor-agent's busy footer. The TOKEN is matched, not the spinner verb: the
# same version rendered both `Working` and `Running` beside its braille spinner
# in two consecutive turns, while `ctrl+c to stop` was present for the whole
# turn and absent the instant it ended (verified live, 2026.08.11-e8db854).
# This is a DELIVERY guard only - it acknowledges a submit and gates away-mode
# injection. Cursor's recorded worker state comes from its transcript fold in
# bin/fm-busy-lib.sh, never from this row.
FM_DELIVERY_CURSOR_BUSY_REGEX_DEFAULT='ctrl\+c to stop'
# agy (Antigravity CLI) renders a pinned status row while a turn runs: the
# `esc to cancel` token on the left and the model cell on the right (verified
# live, agy 1.2.0; the idle row shows `? for shortcuts` instead). The
# `Generating...` spinner word beside it is a free-floating output line and is
# deliberately not matched, so echoed worker output cannot fake an
# acknowledgement. Delivery guard only; recorded worker state comes from the
# agy-regex fold in bin/fm-busy-lib.sh.
FM_DELIVERY_AGY_BUSY_REGEX_DEFAULT='esc[[:space:]]+to[[:space:]]+cancel'
FM_DELIVERY_DROID_BUSY_REGEX_DEFAULT='^[[:space:]]*[^[:space:]]+[[:space:]]+(Thinking|Executing|Streaming)\.\.\.[[:space:]]+\(Press ESC to stop\)'
# polytoken renders a live elapsed row above its composer separators while a
# turn runs - ` Running for 11.12s`, with a leading space and an unanchored
# tail of border furniture (verified live, 0.8.19; the turn-end rows are
# `Completed in <t>`, `Errored after <t>`, and `Canceled after <t>`, all
# deliberately distinct from the busy token). Delivery guard only; recorded
# worker state comes from the polytoken-hook fold in bin/fm-busy-lib.sh, and
# echoed worker output naming the token can fake only this acknowledgement,
# never a busy-state verdict.
# It is deliberately not part of the harness-less union above, so a pane with
# no recorded harness never reads it as busy.
FM_DELIVERY_POLYTOKEN_BUSY_REGEX_DEFAULT='^[[:space:]]*Running for [0-9]+([.][0-9]+)?s'
# kiro (Kiro CLI) renders its composer footer as `› Kiro is working · Type to
# steer · Ctrl+S to queue` while a turn runs, and an idle footer of
# `Trust All Tools active ... /quit to exit` or the `ask a question or describe
# a task` placeholder otherwise (verified live, kiro-cli 2.21.4). The
# harness-named `Kiro is working` literal is matched rather than the bare
# `esc to cancel` token kiro also renders in its tool-call region and shares with
# agy, so echoed worker output cannot fake an acknowledgement. Delivery guard
# only; recorded worker state comes from the kiro-hook record in
# bin/fm-busy-lib.sh, which never consults this footer. The match is anchored to
# the footer row (`›` glyph first), so prose that merely names the phrase, such
# as a grep of these docs in another harness's pane, is never read as busy.
FM_DELIVERY_KIRO_BUSY_REGEX_DEFAULT='^[[:space:]]*›[[:space:]]+Kiro is working'
FM_DELIVERY_KIMI_BUSY_REGEX_DEFAULT='^[[:space:]]*(🌑|🌒|🌓|🌔|🌕|🌖|🌗|🌘)[[:space:]]+·[[:space:]]+'

fm_busy_lines_match() {  # [harness]
  local harness=${1:-} lines regex
  IFS= read -r -d '' lines || true
  if [ -n "${FM_BUSY_REGEX:-}" ]; then
    regex=$FM_BUSY_REGEX
  else
    case "$harness" in
      claude) regex=$FM_DELIVERY_CLAUDE_BUSY_REGEX_DEFAULT ;;
      devin) regex=$FM_DELIVERY_DEVIN_BUSY_REGEX_DEFAULT ;;
      cortex) regex=$FM_DELIVERY_CORTEX_BUSY_REGEX_DEFAULT ;;
      hermes) regex='^[[:space:]]*─.*·[[:space:]]*[0-9]+([.][0-9]+)?s[[:space:]]*│|^[[:space:]]*([a-z0-9][a-z0-9_-]*[[:space:]]+)?❯[[:space:]]+Ctrl[+]C to interrupt…' ;;
      commandcode) regex=$FM_DELIVERY_COMMANDCODE_BUSY_REGEX_DEFAULT ;;
      codex) regex=$FM_DELIVERY_CODEX_BUSY_REGEX_DEFAULT ;;
      opencode) regex=$FM_DELIVERY_OPENCODE_BUSY_REGEX_DEFAULT ;;
      pi|pi-signed) regex=$FM_DELIVERY_PI_BUSY_REGEX_DEFAULT ;;
      omp) regex=$FM_DELIVERY_OMP_BUSY_REGEX_DEFAULT ;;
      grok) regex=$FM_DELIVERY_GROK_BUSY_REGEX_DEFAULT ;;
      agy) regex=$FM_DELIVERY_AGY_BUSY_REGEX_DEFAULT ;;
      droid) regex=$FM_DELIVERY_DROID_BUSY_REGEX_DEFAULT ;;
      polytoken) regex=$FM_DELIVERY_POLYTOKEN_BUSY_REGEX_DEFAULT ;;
      kiro) regex=$FM_DELIVERY_KIRO_BUSY_REGEX_DEFAULT ;;
      kimi) regex=$FM_DELIVERY_KIMI_BUSY_REGEX_DEFAULT ;;
      cursor) regex=$FM_DELIVERY_CURSOR_BUSY_REGEX_DEFAULT ;;
      '') regex=$FM_DELIVERY_BUSY_REGEX_DEFAULT ;;
      *)
        # A supplied harness must never borrow another harness's signature.
        # Register its verified signature explicitly before classifying it busy.
        regex=
        ;;
    esac
  fi
  [ -n "$regex" ] && printf '%s' "$lines" | grep -qiE "$regex"
}

# The prompt glyphs, each declared exactly once (see THE SAFETY RULE above).
# AGENT glyphs are a genuine empty agent composer on any row, bordered or bare.
# SHELL glyphs are one only INSIDE a composer container; on a bare row they are
# a dead-shell prompt and must never read `empty`. Newline-separated and
# consumed by `read` rather than word splitting, so `$`, `%`, and `#` stay
# literal and no entry is ever exposed to pathname expansion.
FM_COMPOSER_AGENT_PROMPT_GLYPHS=$(printf '%s\n' '❯' '›' '⟩' '→' '❭')
FM_COMPOSER_SHELL_PROMPT_GLYPHS=$(printf '%s\n' '>' '$' '%' '#')
_FM_COMPOSER_AGENT_PROMPT_GLYPHS_DEFAULT=$FM_COMPOSER_AGENT_PROMPT_GLYPHS
_FM_COMPOSER_SHELL_PROMPT_GLYPHS_DEFAULT=$FM_COMPOSER_SHELL_PROMPT_GLYPHS

# The ONE fleet-wide idle-placeholder set: composer text a harness renders in
# an EMPTY composer that a plain capture cannot tell from typed text. Grok's
# bordered placeholder and opencode's left-bar hint (which uses either three
# ASCII periods or U+2026 and continues with a rotating quoted suggestion,
# hence the unanchored tail). cursor-agent renders
# two, both anchored: `Plan, search, build anything` in a fresh session and
# `Add a follow-up` once a turn has completed (verified live on cursor-agent
# 2026.08.11-e8db854, and again on 2026.10.19-6bbf2c4 as one fully dim run).
# Devin renders the anchored `Ask Devin to build features,
# fix bugs, or work on your code` as dim text after its `❭` glyph (verified
# live, devin 3000.11.1). Cortex Code renders `Type your message...` when idle
# and `Type to queue message...` while a turn runs, inside its bordered `›`
# composer: a reverse-video cursor cell on the first letter, then dim text
# (verified live, cortex 1.1.104); the plain row is what these anchors match.
# Command Code renders the anchored `Ask your question...`
# after its `❯` glyph (verified live, Command Code 1.74.1); its truecolor is too
# bright for the default ghost ceiling, so fm_composer_classify_screen reads its
# screen with a raised one. kiro's bare `›` composer needs no entry here: see
# FM_COMPOSER_HINTED_IDLE_RE_DEFAULT below. FM_COMPOSER_IDLE_RE overrides for an unverified harness;
# matching is case-insensitive.
FM_COMPOSER_IDLE_RE_DEFAULT='^Type a message\.\.\.$|^Ask anything(\.\.\.|…)|^Plan, search, build anything$|^Add a follow-up$|^Ask Devin to build features, fix bugs, or work on your code$|^Ask your question\.\.\.$|^Type your message\.\.\.$|^Type to queue message\.\.\.$'

# KIRO ONLY (fm_composer_kiro_scope): idle placeholders that carry a submit hint
# typed input never renders, so the whole anchored row proves an empty composer
# whatever its colour. Every other harness ignores this set. kiro-cli
# 2.21.x draws `ask a question or describe a task ↵` in near-gray, which the
# ghost strip removes; 2.28.0 draws the same row in the default foreground,
# which no stripper can remove. Typed text, even the placeholder words, renders
# with no `↵` (verified live, kiro-cli 2.28.0), so this match reads `empty` even
# on a styled capture where an FM_COMPOSER_IDLE_RE collision reads `pending`.
FM_COMPOSER_HINTED_IDLE_RE_DEFAULT='^ask a question or describe a task ↵$'

# Opencode draws a mode/model footer line INSIDE its left-bar composer
# ("Build · GPT-5.5 Fast OpenAI · high"). It is composer furniture, not typed
# text, and only the run's LAST row is ever matched against it.
# The pattern stays deliberately narrow: the space after the separator is
# required (`[[:space:]]+`, never `[[:space:]]*`), and it admits no mode word
# beyond opencode's own Build/Plan pair, because this exemption is the one
# path that can turn a row holding typed text into `empty`, and `empty` is the
# verdict that authorizes typing into a live session. Widening it to admit a
# colour that ghost stripping currently reaches (for example a differently
# dimmed mode cell) belongs with a fresh live capture in
# docs/verification/runtime-backends.md, not with a regex edit.
FM_COMPOSER_LEFTBAR_FOOTER_RE_DEFAULT='^(Build|Plan)[[:space:]]+·[[:space:]]+'
# Claude draws its permission-mode hint on its own row directly below the
# composer (` ⏵⏵ bypass permissions on (shift+tab to cycle)`, ` ⏵⏵ accept edits
# on`, ` ⏸ plan mode on`; verified live through Herdr on claude 2.1.236). The
# leading mode marker is the whole test - the trailing wording is free text and
# is deliberately not matched - and the marker is quantifier-free so the same
# bytes match under LC_ALL=C as under a UTF-8 locale.
FM_COMPOSER_MODE_HINT_RE_DEFAULT='^[[:space:]]*(⏵|⏸)'
# Grok 1.0.62 draws its key-hint row below its bordered composer: two or more
# `Key:action` cells joined by a box-drawing bar (`Shift+Tab:mode  │  Ctrl+x:shortcuts`
# idle, `Enter:send  │  Opt+Enter:newline  │  Shift+Tab:mode  │  Ctrl+x:`
# typed). It may sit directly under the bottom border, where the cursorless
# staleness probe would otherwise read it as a lower live shape. Accept only
# the observed `Enter:send now` and `Ctrl+;:queue` cells as multiword-action
# and punctuation-key exceptions. Consulted only at that boundary,
# never on a composer content row; every row after this one still needs proof.
FM_COMPOSER_GROK_HINT_RE_DEFAULT='^(Enter:send now|Ctrl\+;:queue|[A-Z][A-Za-z]*(\+[A-Za-z.]+)*:[a-z]*)([[:space:]]+│[[:space:]]+(Enter:send now|Ctrl\+;:queue|[A-Z][A-Za-z]*(\+[A-Za-z.]+)*:[a-z]*))+$'
# omp (Oh My Pi) draws a one-row status line directly BELOW its borderless
# composer: an identity or spinner cell, then middle-dot separated model, path,
# git, and context cells. Verified live through Herdr on omp 18.1.11:
# ` π  · ◔ GPT-6-Astra · 🌳 …-workspace · ⑂ detached · ◫ 15.4%/272K ⟲ · (sub)`
# idle under the unicode preset, ` 󰵗  ·  qwen3:8b ·  … ·  36.7%/41K` under
# nerd, and ` ⠧ 11s  · …` while busy. Without this rule the bare composer's
# wrap region walks straight into that row and an idle omp pane reads
# `pending`, the false verdict that skipped the doorbell on the first live omp
# worker. A row is omp status furniture when it opens with omp's identity cell
# then a middle dot (`π` under the unicode preset, `󰵗` under nerd: the
# `icon.omp` of those omp 18.1.11 presets, never an arbitrary short token, so
# a wrapped typed row such as `fix · tests` stays composer input; the ascii
# preset's `pi` is deliberately absent because that preset's `sep.dot` is
# ` - `, so its status row never carries a middle dot and a `pi ·` alternative
# could only ever match typed text), when it opens with one of omp's spinner
# frames then an elapsed cell, or when it carries the context-usage cell after
# a middle dot. It is consulted only as the boundary BELOW a bare composer,
# never on the composer row itself.
FM_COMPOSER_OMP_STATUS_RE_DEFAULT='^[[:space:]]*(π|󰵗)[[:space:]]+·[[:space:]]|^[[:space:]]*'"$FM_OMP_SPINNER_FRAMES_RE"'[[:space:]]+[0-9]+[smh]([[:space:]]|$)|[[:space:]]·[[:space:]].*[0-9]+(\.[0-9]+)?%/[0-9]+K'
# Kimi 2.1.1 pins a two-row status bar DIRECTLY below its bordered composer
# (2.0.0 left the rows below the box blank): a status row
# (` Never Ask  K3 thinking: max  …/path  fm/branch`; 2.0.0 drew
# `auto  K2.7 Coding thinking  /some/path`) and a right-aligned context-usage
# row (`context: 4% (37.4k/1M)`). Every cell survives ghost stripping (verified
# live through Herdr on Kimi Code CLI 2.1.1: 38;2;232;168;56 tier,
# 38;2;224;224;224 model/context, 38;2;136;136;136 path/branch - all at or
# above the 128 luminance ceiling), so the run reaches the cursorless
# staleness probe as contiguous unclaimed activity and an idle Kimi composer
# classified `unknown`, which broke Kimi spawn readiness and brief-delivery
# confirmation fleet-wide on the cursorless backends (fm-spawn.sh's
# launch-then-confirm gates take their composer half from this owner).
# The anchored context cell is the proof; the status row is whatever Kimi
# draws directly above it (tier, model, effort, path, branch - all
# version-variable), so the PAIR is the shape, never either row alone: a
# context cell directly below the box, and a status row with nothing Kimi
# above it, both stay unclaimed and keep the probe's refusal.
# Consulted only as the boundary BELOW a selected bordered or left-bar
# envelope, exactly as the mode hint above: typed text lives inside the box,
# so rows pinned below it are the harness's own footer or the envelope is
# stale, and the probe's rejection resumes at the first unclaimed row.
FM_COMPOSER_KIMI_CONTEXT_RE_DEFAULT='^[[:space:]]*context:[[:space:]]*[0-9]+(\.[0-9]+)?%[[:space:]]*\([0-9]+(\.[0-9]+)?[kKmM]?/[0-9]+(\.[0-9]+)?[kKmM]?\)[[:space:]]*$'
# codex-cli 0.162.1 draws its footer DIRECTLY below the bare `›` row, with no
# blank row between them (verified live through Orca):
# `  GPT-6.1-Sol medium · fm/branch · Context 77% left · 33.8M in · ...` and
# `  ? for shortcuts            ⚠ 3 warnings · f2 to view`.
# Earlier codex releases left a blank row there, which already bounded the
# wrap region. The model/effort/context status row, shortcut hint (optionally
# after `← for agents ·`), and warnings row must each match completely.
# A bare `Context N% left` continuation is input, not a status row: a hint-only
# layout cannot distinguish it from a draft. The trailing-run validation in
# _fm_composer_codex_footer_run below owns when matching rows form a boundary.
FM_COMPOSER_CODEX_WARNINGS_RE_DEFAULT='⚠[[:space:]]+[0-9]+ warnings?[[:space:]]+·[[:space:]]+f2 to view'
FM_COMPOSER_CODEX_FOOTER_RE_DEFAULT='^[[:space:]]*(([^[:space:]·]+[[:space:]]+(none|minimal|low|medium|high|xhigh|max)[[:space:]]+·[[:space:]]+([^[:space:]·]+[[:space:]]+·[[:space:]]+)?)Context [0-9]+% left([[:space:]]+·[[:space:]]+[0-9]+(\.[0-9]+)?[KMB]?[[:space:]]+(in|out))*([[:space:]]+·[[:space:]]+weekly [0-9]+% left)?|(← for agents[[:space:]]+·[[:space:]]+)?\? for shortcuts([[:space:]]+'"$FM_COMPOSER_CODEX_WARNINGS_RE_DEFAULT"')?|'"$FM_COMPOSER_CODEX_WARNINGS_RE_DEFAULT"')[[:space:]]*$'
# The per-glyph placeholder table: the exact text a harness renders after its
# OWN agent glyph in an EMPTY bare composer, one `<glyph><TAB><placeholder>`
# line per entry. Unlike the fleet-wide idle set above, an entry is bound to
# its harness's glyph and matched exactly and case-sensitively against the
# whole row, so an UNSTYLED capture (cmux, orca), which cannot see the dim
# styling that marks it as ghost text, may read that one row `empty`.
# A real plain draft containing those exact bytes also reads `empty`; this
# accepted ambiguity is limited to the exact per-glyph entry.
# Any other text after the glyph, including a prefix or extension of the
# placeholder, keeps the plain-capture `unknown` degradation.
# codex-cli 0.162.1 renders `Ask Codex to do anything` (verified live through
# Orca). Claude's empty bare row is `❯` plus U+00A0 and needs no entry; its
# rotating suggestion is not a fixed string and stays `unknown` unstyled.
FM_COMPOSER_BARE_PLACEHOLDERS_DEFAULT=$(printf '%s\t%s\n' '›' 'Ask Codex to do anything')
# Muse Code's suggestion catalogue (muse 1.4.14, read from the installed
# binary and verified live on tmux, muse-wonder-1.0): when its composer is
# empty, Muse draws one of these rotating suggestions after its prompt
# glyph with only ESC[0m before it - no dim, faint, or dark-foreground
# styling for fm_composer_strip_ghost to strip - so an idle pane read
# `pending` and every doorbell was deferred. The catalogue is consulted
# ONLY on a prompt row proven to sit inside Muse's own container
# (_fm_composer_muse_prompt_row: Voice-input rule, prompt row and its
# wraps, solid rule, status footer last); the same bytes anywhere else, and any other
# text inside that container, keep their ordinary verdict. Matching is
# exact after _fm_composer_muse_normalize on both sides: case-insensitive
# (1.4.14 renders `Ctrl+B` as `ctrl+b`) and with Muse's rendered Alt
# spellings `alt(option)+` and `option+` read as `alt+`.
# A wrapped suggestion is joined across the rows between the glyph and
# the separator, and a trailing `...` or `…` is empty only when the stem
# is at least 24 characters and a unique proper prefix of one catalogue
# entry. An extension with no ellipsis stays pending.
# A typed line that is exactly a catalogue entry reads `empty` inside
# the container - the same accepted ambiguity as the per-glyph table
# above, confined to Muse's container.
FM_COMPOSER_MUSE_SUGGESTIONS_DEFAULT=$(printf '%s\n' \
  'Type @ to search and insert workspace file paths' \
  'Start a message with ! to run a shell command yourself' \
  'Paste an image with Ctrl+V' \
  'Press Alt+V to dictate instead of typing' \
  'Tab queues or steers while a run is active' \
  'Press ? on an empty composer to see keyboard shortcuts' \
  'Press Ctrl+O to expand collapsed tool output' \
  '/side asks a quick question without touching this thread' \
  '/fork branches the conversation from the latest point' \
  '/goal pins a session objective with a progress bar' \
  '/resume reopens a past session (--last for the latest)' \
  "Ask to 'use a workflow' to fan out parallel agents on big tasks" \
  "Say 'use a workflow' to fan out agents on big tasks" \
  'Ask to monitor a running build or log and get pinged on changes' \
  '/agent opens the subagent command center' \
  '/tasks shows workflows, subagents and terminals in one place' \
  '/loop 10m <prompt> schedules a recurring prompt' \
  'Ctrl+B sends the selected task to the background queue' \
  '/skills browses ready-made skills for repeatable procedures' \
  '/plugins marketplace installs new commands and skills' \
  '/effort adjusts reasoning depth vs speed' \
  "/usage shows this session's token usage" \
  '/export saves the conversation to a text file')

# _fm_composer_muse_normalize: print <text> lowercased with Muse's
# rendered Alt key spellings folded to `alt+`.
_fm_composer_muse_normalize() {  # <text>
  local text=$1
  case "$text" in
    *[A-Z]*) text=$(printf '%s' "$text" | tr '[:upper:]' '[:lower:]') ;;
  esac
  text=${text//"alt(option)+"/alt+}
  text=${text//"option+"/alt+}
  printf '%s' "$text"
}

_fm_composer_muse_match_rows() {
  local body=$1 rest=$2 row
  while [[ $body == *$'\n'* ]]; do
    row=${body%%$'\n'*}
    [[ $rest == "$row"* ]] || return 1
    rest=${rest#"$row"}
    rest=${rest# }
    body=${body#*$'\n'}
  done
  if [ "${3:-}" = prefix ]; then
    [[ $rest == "$body"?* ]] && [ "$(( ${#2} - ${#rest} + ${#body} ))" -ge 24 ]
  else
    [ "$rest" = "$body" ]
  fi
}

FM_COMPOSER_MUSE_SUGGESTIONS_NORMALIZED=''
_fm_composer_muse_suggestion_matches() {  # <body>
  local entry body_norm stem hits=0
  if [ -z "$FM_COMPOSER_MUSE_SUGGESTIONS_NORMALIZED" ]; then
    FM_COMPOSER_MUSE_SUGGESTIONS_NORMALIZED=$(_fm_composer_muse_normalize "$FM_COMPOSER_MUSE_SUGGESTIONS_DEFAULT")
  fi
  body_norm=$(_fm_composer_muse_normalize "$1")
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    _fm_composer_muse_match_rows "$body_norm" "$entry" && return 0
  done <<EOF
$FM_COMPOSER_MUSE_SUGGESTIONS_NORMALIZED
EOF
  # A truncated hint keeps the ellipsis Muse draws when the row is narrow.
  # The stem must be a unique proper prefix: the whole entry plus an
  # ellipsis is an extension, and a short stem that fits two entries is not
  # a placeholder.
  case "$body_norm" in
    *...) stem=${body_norm%...} ;;
    *…) stem=${body_norm%…} ;;
    *) return 1 ;;
  esac
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    if _fm_composer_muse_match_rows "$stem" "$entry" prefix; then
      hits=$((hits + 1))
    fi
  done <<EOF
$FM_COMPOSER_MUSE_SUGGESTIONS_NORMALIZED
EOF
  [ "$hits" -eq 1 ]
}

fm_composer_is_doorbell_copies() {
  local held line
  held=$(printf '%s' "$1" | tr -d '[:space:]') || return 1
  line=$(printf '%s' "$2" | tr -d '[:space:]') || return 1
  [ -n "$held" ] && [ -n "$line" ] || return 1
  while [ "${held#"$line"}" != "$held" ]; do
    held=${held#"$line"}
  done
  [ -z "$held" ]
}

# fm_composer_muse_admission_withheld: 0 when <screen> shows Muse's own
# turn-admission banner. The captured 1.5.0 row is
# `! Message not sent — turn admission intake is not durable; ack withheld`
# (em dash or hyphen). The
# warning marker keeps a launch brief that merely quotes the sentence from
# matching. A miss returns 1.
fm_composer_muse_admission_withheld() {  # <screen>
  local plain=$1 line joined='' warning='! Message not sent - turn admission intake is not durable; ack withheld'
  warning=${warning// /}
  [ -n "$plain" ] || return 1
  plain=$(printf '%s\n' "$plain" | fm_composer_strip_ansi)
  while IFS= read -r line || [ -n "$line" ]; do
    fm_composer_normalize_trim_var line
    case "$line" in
      '') joined=''; continue ;;
      '!'*) joined='' ;;
      *) [ -n "$joined" ] || continue ;;
    esac
    line=${line//[[:space:]]/}
    joined="$joined${line//—/-}"
    [[ $joined == "$warning"* ]] && return 0
    if [[ $warning != "$joined"* ]]; then
      joined=''
    fi
  done <<EOF
$plain
EOF
  return 1
}

# _fm_composer_muse_prompt_row: 0 when <plain-screen> holds Muse's composer
# container, and set FM_COMPOSER_MUSE_PROMPT_ROW and
# FM_COMPOSER_MUSE_BODY_LAST to that container's glyph row and last body
# row.
_fm_composer_muse_prompt_row() {  # <plain-screen>
  local plain=$1 line trimmed n=0 i glyph sep footer_row
  local glyph_char='' last_nonblank=-1
  local -a rows=()
  FM_COMPOSER_MUSE_PROMPT_ROW=-1
  FM_COMPOSER_MUSE_BODY_LAST=-1
  case "$plain" in
    *'Voice input ('*) ;;
    *) return 1 ;;
  esac
  while IFS= read -r line || [ -n "$line" ]; do
    trimmed=$line
    fm_composer_normalize_trim_var trimmed
    rows[n]=$trimmed
    if [ -n "$trimmed" ]; then
      last_nonblank=$n
    fi
    n=$((n + 1))
  done <<EOF
$plain
EOF
  i=0
  while [ "$i" -lt "$n" ]; do
    case "${rows[i]}" in
      '──'*'Voice input ('*'to start)'*) ;;
      *) i=$((i + 1)); continue ;;
    esac
    glyph=$((i + 1))
    if [ "$glyph" -ge "$n" ] \
      || ! fm_composer_leading_agent_glyph_var glyph_char "${rows[glyph]}" \
      || [ -z "$glyph_char" ]; then
      i=$((i + 1))
      continue
    fi
    sep=$((glyph + 1))
    while [ "$sep" -lt "$n" ]; do
      if _fm_composer_pi_separator_row "${rows[sep]}"; then
        break
      fi
      if [ -z "${rows[sep]}" ]; then
        sep=$n
        break
      fi
      sep=$((sep + 1))
    done
    if [ "$sep" -ge "$n" ] || ! _fm_composer_pi_separator_row "${rows[sep]}"; then
      i=$((i + 1))
      continue
    fi
    footer_row=$((sep + 1))
    if [ "$footer_row" -ge "$n" ]; then
      i=$((i + 1))
      continue
    fi
    case "${rows[footer_row]}" in
      *' · '*' · '*) ;;
      *)
        i=$((i + 1))
        continue
        ;;
    esac
    if [ "$footer_row" -eq "$last_nonblank" ]; then
      FM_COMPOSER_MUSE_PROMPT_ROW=$glyph
      FM_COMPOSER_MUSE_BODY_LAST=$((sep - 1))
      return 0
    fi
    i=$((i + 1))
  done
  return 1
}

# _fm_composer_muse_body: print the prompt body (glyph stripped, wrap
# rows between the glyph and the separator preserved) of the
# container _fm_composer_muse_prompt_row just proved in <screen>. The
# plain row is authoritative: Muse's suggestion and its typed text are
# drawn in the same unstripped style, so styling proves neither.
_fm_composer_muse_body() {  # <screen> <prompt-row>
  local screen=$1 first=$2 last=${FM_COMPOSER_MUSE_BODY_LAST:-$2}
  local row part glyph='' joined=''
  case "$last" in ''|*[!0-9-]*) last=$first ;; esac
  if [ "$last" -lt "$first" ]; then
    last=$first
  fi
  row=$first
  while [ "$row" -le "$last" ]; do
    part=$(_fm_composer_screen_row "$row" "$screen")
    part=$(printf '%s\n' "$part" | fm_composer_strip_ansi)
    fm_composer_normalize_trim_var part
    if [ "$row" -eq "$first" ] && fm_composer_leading_agent_glyph_var glyph "$part"; then
      part=${part#*"$glyph"}
      fm_composer_normalize_trim_var part
    fi
    if [ -n "$joined" ] && [ -n "$part" ]; then
      joined+=$'\n'
    fi
    joined+="$part"
    row=$((row + 1))
  done
  printf '%s' "$joined"
}

# _fm_composer_muse_verdict: the Muse-container verdict. An empty row
# or a catalogue suggestion is `empty`; any other text is real typed
# input - `pending` when styling is present to prove it, `unknown` on a
# plain capture (the usual bare-row degradation, never `empty`).
_fm_composer_muse_verdict() {  # <screen> <styled> <prompt-row>
  local body styled=$2
  body=$(_fm_composer_muse_body "$1" "$3")
  if [ -z "$body" ] || _fm_composer_muse_suggestion_matches "$body"; then
    printf 'empty'; return 0
  fi
  if [ "$styled" = 1 ]; then printf 'pending'; else printf 'unknown'; fi
}
# Pi's footer stats row opens at column 0 with the session cost when every
# token counter is zero (`$0.000 (sub) 5.4%/272k (auto)` on pi 0.85.1).
# That leading `$` is a cost cell, not a dead-shell prompt, only when a digit
# follows it immediately; `$` then whitespace stays a prompt.
# Consulted only as the dead-shell exception below, never as composer content,
# so the same string typed between the separator pair still reads pending.
FM_COMPOSER_PI_STATUS_RE_DEFAULT='^\$[0-9]+(\.[0-9]+)?([[:space:]]|$)'
# Braille-pattern cells (U+2800..U+28FF) are animation furniture: codex-cli
# 0.154.0 draws an idle "starfield" of them on the row above its `›` prompt
# row, on the `›` row itself after the dim `Ask Codex to do anything`
# placeholder, and on the row below it (verified live through Herdr on
# codex-cli 0.154.0, gpt-6-astra, fast mode). The cells are truecolor greys
# whose luminance straddles FM_COMPOSER_GHOST_LUMA_MAX, so the brighter ones
# survive ghost stripping. The rule, applied by shape rather than style:
#   - a row whose non-whitespace content is entirely braille cells is screen
#     furniture; it never counts as wrapped typed content and it bounds a bare
#     composer's wrap region exactly as the status rows above do;
#   - braille cells behind the glyph row's content are stripped before that
#     row's emptiness decision when NOTHING else follows the glyph;
#   - a row that mixes braille with any other non-whitespace text stays typed
#     content, because a human can type a braille character.
# fm_composer_strip_braille is the ONE byte-exact remover: under LC_ALL=C awk
# walks bytes and drops every UTF-8 sequence E2 A0..A3 80..BF. It is
# deliberately not a grep bracket range over the block, for the reason
# FM_OMP_SPINNER_FRAMES_RE records (GNU grep rejects a range between multibyte
# endpoints). Reads stdin, prints the line with its braille cells removed.
printf -v _FM_COMPOSER_BRAILLE_A0 '%b' '\0342\0240'
printf -v _FM_COMPOSER_BRAILLE_A1 '%b' '\0342\0241'
printf -v _FM_COMPOSER_BRAILLE_A2 '%b' '\0342\0242'
printf -v _FM_COMPOSER_BRAILLE_A3 '%b' '\0342\0243'

fm_composer_strip_braille() {
  local LC_ALL=C text=''
  IFS= read -r -d '' text || true
  case "$text" in
    *"$_FM_COMPOSER_BRAILLE_A0"*|*"$_FM_COMPOSER_BRAILLE_A1"*|*"$_FM_COMPOSER_BRAILLE_A2"*|*"$_FM_COMPOSER_BRAILLE_A3"*) ;;
    *) printf '%s' "$text"; return 0 ;;
  esac
  printf '%s' "$text" | LC_ALL=C awk '
    {
      line = $0; out = ""; n = length(line); i = 1
      while (i <= n) {
        c = substr(line, i, 1)
        if (c == "\342" && i + 2 <= n) {
          c2 = substr(line, i + 1, 1); c3 = substr(line, i + 2, 1)
          if (c2 >= "\240" && c2 <= "\243" && c3 >= "\200" && c3 <= "\277") {
            i += 3; continue
          }
        }
        out = out c; i++
      }
      print out
    }
  '
}

# The bounded row window for adapters that use tail-capture composer reads and
# for the shared inbox confirmation read. One shared policy (previously three
# per-backend variables that had drifted to 20/20/200) keeps stale scrollback
# (startup banners, old transcript boxes) out of those candidate sets. tmux
# and Herdr adapter composer reads use their visible viewports instead; Herdr
# also uses this value as the minimum Ctrl+U clear budget after a refused proof.
FM_COMPOSER_CAPTURE_LINES=${FM_COMPOSER_CAPTURE_LINES:-20}

# Pi allows a multi-line composer between its horizontal separators. Bound the
# structural candidate so two unrelated transcript rules with an arbitrarily
# large region between them can never be promoted into a composer.
FM_COMPOSER_PI_MAX_LINES=${FM_COMPOSER_PI_MAX_LINES:-8}

# Column overhang of Grok 1.0.5's titled bottom border over its aligned top
# and content rows, captured live in issue #3436's 2026-09-14 idle repro
# (see docs/verification/runtime-backends.md). Not re-verified against a live
# Grok install since; may need to change if a future Grok release renders a
# different overhang or scales it with title/model-name length.
FM_COMPOSER_GROK_TITLE_OVERHANG=3

# 0 when <content> is exactly one glyph drawn from <glyph-list>.
_fm_composer_is_prompt_glyph() {  # <content> <glyph-list>
  local content=$1 glyph
  if [ "$2" = "$_FM_COMPOSER_AGENT_PROMPT_GLYPHS_DEFAULT" ]; then
    case "$content" in '❯'|'›'|'⟩'|'→'|'❭') return 0 ;; *) return 1 ;; esac
  elif [ "$2" = "$_FM_COMPOSER_SHELL_PROMPT_GLYPHS_DEFAULT" ]; then
    case "$content" in '>'|'$'|'%'|'#') return 0 ;; *) return 1 ;; esac
  fi
  while IFS= read -r glyph; do
    [ -n "$glyph" ] || continue
    [ "$content" = "$glyph" ] && return 0
  done <<EOF
$2
EOF
  return 1
}

# fm_composer_leading_prompt_glyph_var: set <out-varname> to the ONE prompt
# glyph <content> begins with once its leading whitespace is ignored, or to the
# empty string (returning 1) when it begins with none. Both glyph lists are
# reached here, so no caller can respell them and drift. Returning the matched
# glyph as a LITERAL string lets every caller remove it byte-exactly with
# `${v#"$glyph"}`, which is correct in every locale.
fm_composer_leading_prompt_glyph_var() {  # <out-varname> <content>
  local __fmpg_out=$1 __fmpg_text=$2 __fmpg_glyph
  __fmpg_text="${__fmpg_text#"${__fmpg_text%%[![:space:]]*}"}"
  if [ "$FM_COMPOSER_AGENT_PROMPT_GLYPHS" = "$_FM_COMPOSER_AGENT_PROMPT_GLYPHS_DEFAULT" ] \
     && [ "$FM_COMPOSER_SHELL_PROMPT_GLYPHS" = "$_FM_COMPOSER_SHELL_PROMPT_GLYPHS_DEFAULT" ]; then
    case "$__fmpg_text" in
      '❯'*) printf -v "$__fmpg_out" '%s' '❯'; return 0 ;;
      '›'*) printf -v "$__fmpg_out" '%s' '›'; return 0 ;;
      '⟩'*) printf -v "$__fmpg_out" '%s' '⟩'; return 0 ;;
      '→'*) printf -v "$__fmpg_out" '%s' '→'; return 0 ;;
      '❭'*) printf -v "$__fmpg_out" '%s' '❭'; return 0 ;;
      '>'*) printf -v "$__fmpg_out" '%s' '>'; return 0 ;;
      '$'*) printf -v "$__fmpg_out" '%s' '$'; return 0 ;;
      '%'*) printf -v "$__fmpg_out" '%s' '%'; return 0 ;;
      '#'*) printf -v "$__fmpg_out" '%s' '#'; return 0 ;;
    esac
    printf -v "$__fmpg_out" '%s' ''
    return 1
  fi
  while IFS= read -r __fmpg_glyph; do
    [ -n "$__fmpg_glyph" ] || continue
    case "$__fmpg_text" in
      "$__fmpg_glyph"*) printf -v "$__fmpg_out" '%s' "$__fmpg_glyph"; return 0 ;;
    esac
  done <<EOF
$FM_COMPOSER_AGENT_PROMPT_GLYPHS
$FM_COMPOSER_SHELL_PROMPT_GLYPHS
EOF
  printf -v "$__fmpg_out" '%s' ''
  return 1
}

# fm_composer_leading_agent_glyph_var: like the above but AGENT glyphs only.
# The bare-row shape must never be anchored by a shell glyph (dead-shell rule).
fm_composer_leading_agent_glyph_var() {  # <out-varname> <content>
  local __fmag_out=$1 __fmag_text=$2 __fmag_glyph
  __fmag_text="${__fmag_text#"${__fmag_text%%[![:space:]]*}"}"
  if [ "$FM_COMPOSER_AGENT_PROMPT_GLYPHS" = "$_FM_COMPOSER_AGENT_PROMPT_GLYPHS_DEFAULT" ]; then
    case "$__fmag_text" in
      '❯'*) printf -v "$__fmag_out" '%s' '❯'; return 0 ;;
      '›'*) printf -v "$__fmag_out" '%s' '›'; return 0 ;;
      '⟩'*) printf -v "$__fmag_out" '%s' '⟩'; return 0 ;;
      '→'*) printf -v "$__fmag_out" '%s' '→'; return 0 ;;
      '❭'*) printf -v "$__fmag_out" '%s' '❭'; return 0 ;;
    esac
    printf -v "$__fmag_out" '%s' ''
    return 1
  fi
  while IFS= read -r __fmag_glyph; do
    [ -n "$__fmag_glyph" ] || continue
    case "$__fmag_text" in
      "$__fmag_glyph"*) printf -v "$__fmag_out" '%s' "$__fmag_glyph"; return 0 ;;
    esac
  done <<EOF
$FM_COMPOSER_AGENT_PROMPT_GLYPHS
EOF
  printf -v "$__fmag_out" '%s' ''
  return 1
}

fm_composer_leading_shell_glyph_var() {  # <out-varname> <content>
  local __fmsg_out=$1 __fmsg_text=$2 __fmsg_glyph
  __fmsg_text="${__fmsg_text#"${__fmsg_text%%[![:space:]]*}"}"
  if [ "$FM_COMPOSER_SHELL_PROMPT_GLYPHS" = "$_FM_COMPOSER_SHELL_PROMPT_GLYPHS_DEFAULT" ]; then
    case "$__fmsg_text" in
      '>'*) printf -v "$__fmsg_out" '%s' '>'; return 0 ;;
      '$'*) printf -v "$__fmsg_out" '%s' '$'; return 0 ;;
      '%'*) printf -v "$__fmsg_out" '%s' '%'; return 0 ;;
      '#'*) printf -v "$__fmsg_out" '%s' '#'; return 0 ;;
    esac
    printf -v "$__fmsg_out" '%s' ''
    return 1
  fi
  while IFS= read -r __fmsg_glyph; do
    [ -n "$__fmsg_glyph" ] || continue
    case "$__fmsg_text" in
      "$__fmsg_glyph"*) printf -v "$__fmsg_out" '%s' "$__fmsg_glyph"; return 0 ;;
    esac
  done <<EOF
$FM_COMPOSER_SHELL_PROMPT_GLYPHS
EOF
  printf -v "$__fmsg_out" '%s' ''
  return 1
}

fm_composer_idle_matches() {
  local content=$1 idle_re=$2 idle_case=$3
  [ -n "$idle_re" ] || return 1
  if [ "$idle_re" = "$FM_COMPOSER_IDLE_RE_DEFAULT" ]; then
    case "$content" in
      [Tt][Yy][Pp][Ee]*|[Aa][Ss][Kk]*|[Pp][Ll][Aa][Nn],*|[Aa][Dd][Dd]*) ;;
      *) return 1 ;;
    esac
  fi
  case "$idle_case" in
    insensitive) printf '%s' "$content" | grep -qiE "$idle_re" ;;
    *) printf '%s' "$content" | grep -qE "$idle_re" ;;
  esac
}

# fm_composer_classify_content: the single shared composer-content verdict.
#   <bordered> 1 when <content> came from a genuine agent-composer container (a
#              bordered composer box, an identity-proven separated composer, or
#              a structurally-identified left-bar row); 0 for a bare
#              agent-glyph row, where only the agent glyph itself is proof.
#   <content>  the candidate composer content, border-stripped by the caller.
#   [idle_re]  optional idle-placeholder regex; empty means no idle matching.
#              The screen classifier below passes the resolved fleet-wide idle
#              set; this parameter stays pure so a direct caller's semantics
#              cannot shift underneath it.
#   [idle_case] `sensitive` (default) or `insensitive`.
#   [plain_content] the UNSTRIPPED plain row, consulted when ghost stripping
#              emptied an unbordered row: muse's `⟩` sits at luminance ~150,
#              close enough to the ghost threshold that a raised threshold
#              strips it, and the plain row is what keeps that pane readable.
# Content and plain_content are normalized and re-trimmed on entry, so the
# verdict never depends on which whitespace alphabet the calling adapter
# trimmed with.
fm_composer_classify_content() {  # <bordered> <content> [idle_re] [idle_case] [plain_content] [placeholder-position] [styled]
  local bordered=$1 idle_re=${3:-} idle_case=${4:-sensitive} content plain_content glyph=''
  local placeholder_position=${6:-0} styled=${7:-1} idle_collision=0
  content=$2
  fm_composer_normalize_trim_var content
  plain_content=${5:-$2}
  fm_composer_normalize_trim_var plain_content
  if [ "$bordered" != 1 ] && [ -z "$content" ] && [ -n "$plain_content" ]; then
    if _fm_composer_is_prompt_glyph "$plain_content" "$FM_COMPOSER_AGENT_PROMPT_GLYPHS"; then
      printf 'empty'; return 0
    fi
    # Ghost stripping emptied the row, glyph included. cursor-agent 2026.10.19
    # draws `→` and `Add a follow-up` as one SGR 2 run and parks the terminal
    # cursor below the footer, so there is no reverse-video remnant for the
    # rule below to see. The plain row is the same anchored idle placeholder.
    # Bright typed text is not stripped, so it never arrives here. Unstyled
    # input has no de-emphasis proof and stays unknown. A shell glyph is not
    # an agent glyph, so a dead shell still cannot read empty.
    if [ "$styled" = 1 ]; then
      local plain_body=$plain_content plain_glyph=''
      if fm_composer_leading_agent_glyph_var plain_glyph "$plain_body"; then
        plain_body=${plain_body#*"$plain_glyph"}
        fm_composer_normalize_trim_var plain_body
        if fm_composer_idle_matches "$plain_body" "$idle_re" "$idle_case"; then
          printf 'empty'; return 0
        fi
      fi
    fi
    printf 'unknown'; return 0
  fi
  if _fm_composer_is_prompt_glyph "$content" "$FM_COMPOSER_AGENT_PROMPT_GLYPHS"; then
    printf 'empty'; return 0
  fi
  if _fm_composer_is_prompt_glyph "$content" "$FM_COMPOSER_SHELL_PROMPT_GLYPHS"; then
    if [ "$bordered" = 1 ]; then printf 'empty'; else printf 'unknown'; fi
    return 0
  fi
  [ -n "$content" ] || { printf 'empty'; return 0; }
  fm_composer_idle_matches "$content" "$idle_re" "$idle_case" && idle_collision=1
  if fm_composer_leading_prompt_glyph_var glyph "$content"; then
    content=${content#*"$glyph"}
  fi
  fm_composer_normalize_trim_var content
  [ -n "$content" ] || { printf 'empty'; return 0; }
  if [ -n "$idle_re" ] && fm_composer_kiro_scope \
     && fm_composer_idle_matches "$content" "$FM_COMPOSER_HINTED_IDLE_RE_DEFAULT" sensitive; then
    printf 'empty'; return 0
  fi
  fm_composer_idle_matches "$content" "$idle_re" "$idle_case" && idle_collision=1
  # Ghost stripping can leave a REMNANT of an idle placeholder rather than
  # emptying it, because a terminal draws the cell under its cursor in reverse
  # video (SGR 7) - neither dim/faint nor a dark foreground, so that one
  # character survives a stripper built for the other two. cursor-agent renders
  # exactly this shape: a dim `Plan, search, build anything` whose first
  # character is reverse-video, leaving a lone `P` (verified live on
  # cursor-agent 2026.08.11-e8db854). Judging that remnant on its own reads
  # `pending` on a genuinely idle pane.
  # The plain row is the styling-independent signal, so consult it here. This
  # stays safe in the false-EMPTY direction because it demands the remnant be a
  # PROPER, strictly shorter substring of a plain row that matches a full
  # anchored placeholder: real typed text is uniformly bright, so stripping
  # leaves it EQUAL to the plain row and it falls through to `pending` below.
  # Typing a strict substring of a placeholder is equally safe - the plain row
  # is then that substring, which the anchored placeholder pattern cannot match.
  if [ "$idle_collision" != 1 ] && [ "$styled" = 1 ] && [ -n "$plain_content" ]; then
    local plain_body=$plain_content plain_glyph=''
    if fm_composer_leading_prompt_glyph_var plain_glyph "$plain_body"; then
      plain_body=${plain_body#*"$plain_glyph"}
    fi
    fm_composer_normalize_trim_var plain_body
    if [ "${#content}" -lt "${#plain_body}" ] \
       && fm_composer_idle_matches "$plain_body" "$idle_re" "$idle_case"; then
      case "$plain_body" in
        *"$content"*) printf 'empty'; return 0 ;;
      esac
    fi
  fi
  if [ "$idle_collision" = 1 ]; then
    if [ "$placeholder_position" = 1 ] && [ "$bordered" = 1 ] && [ "$styled" != 1 ]; then
      printf 'empty'; return 0
    fi
    if [ "$styled" != 1 ]; then
      printf 'unknown'; return 0
    fi
  fi
  printf 'pending'; return 0
}

# --- The screen classifier ---------------------------------------------------
#
# fm_composer_classify_screen <caps> <screen> [cursor_row] [identity]
#   <caps>       newline-separated key=value capability facts (see header).
#   <screen>     the captured screen: ANSI-preserving when styled=1, plain
#                otherwise.
#   [cursor_row] zero-based row index of the cursor within <screen>, only
#                meaningful when caps carry cursor=1.
#   [identity]   "<agent>\t<status>" from the backend's native identity probe,
#                or `probe-absent` when the probe found no live identity; only
#                meaningful when caps carry identity=1.
# Prints exactly one verdict: empty | pending | pending-unproven | unknown,
# or the internal sentinel `need-identity` when caps declare identity=1, no
# identity result was supplied, and the verdict depends on it. Adapters answer
# `need-identity` by running their identity probe once and re-calling with
# either its result or `probe-absent`; the sentinel never escapes an adapter.
# Identity stays a lazy second pass: an adapter probes only on `need-identity`
# or, on tmux, to recheck an `unknown` read for Command Code, so a definite
# non-pi read never pays for the probe.
#
# Consumers that can overwrite input or confirm delivery must accept only the
# exact positive proof they require (`empty`), so unrecognized future verdicts
# fail safe by default.

# _fm_composer_pi_separator_row: a solid pi separator - nothing but `─`, at
# least 8 columns wide. The width floor is a literal substring test so it is
# byte-exact in every locale.
_fm_composer_pi_separator_row() {  # <trimmed-row>
  local row=$1
  [ -n "$row" ] || return 1
  [ -z "${row//─/}" ] || return 1
  case "$row" in
    *────────*) return 0 ;;
  esac
  return 1
}

# _fm_composer_titled_rule_row: 0 when a trimmed row is a composer rule with a
# session title burned into it (Claude Code draws a named session's title into
# its composer's TOP rule: `──────── <name> ─`, issues #5601 and #5558), proven
# by collapsing to exactly the column width of <plain-rule-spaces>, the partner
# closing rule already mapped to spaces.
#
# This is deliberately NOT a relaxation of _fm_composer_pi_separator_row, and
# the two must not be merged: that predicate also feeds the pi identity
# conjunction, so it stays strictly dashes-only. This one has the single
# consumer _fm_composer_bare_rule_sandwich.
#
# The row must OPEN with the same 8-column dash run the strict separator
# requires. Width is proven by comparing canonical space strings, never by
# `${#row}`, which counts characters under UTF-8 and bytes under LC_ALL=C
# (issue #1988). Title text is ASCII-printable only, the same boundary
# _fm_composer_titled_bottom_ok holds; any other glyph leaves residue, and the
# verdict stays `unknown`, the safe direction.
_fm_composer_titled_rule_row() {  # <trimmed-row> <plain-rule-spaces>
  local row=$1 expected=$2 spaces
  case "$row" in
    ────────*) ;;
    *) return 1 ;;
  esac
  spaces=${row//─/ }
  spaces=$(printf '%s' "$spaces" | LC_ALL=C sed 's/[!-~]/ /g')
  case "$spaces" in
    *[![:space:]]*) return 1 ;;
  esac
  [ "$spaces" = "$expected" ]
}

# Row-scan results are returned through FM_COMPOSER_SCAN_* globals (bash 3.2
# has no nameref); they are internal to this owner.
_fm_composer_scan_screen() {  # <plain-screen> <cursor-or-empty> [extract-wrap] [cortex]
  local pane=$1 cy=${2:-} cortex_proven=${4:-0}
  local line indent left_stripped trimmed kind family side_family
  local top_inner top_spaces='' geometry_check=0 geometry_ambiguous=0 titled_top=0 titled_cand=0
  local content_inner content_spaces bottom_inner bottom_spaces glyph
  local current_indent='' current_family='' row=0 top=-1 valid=0 content_rows=0
  # Complete-box results: the box containing the cursor (cursor mode) or the
  # bottom-most complete box (no cursor).
  FM_COMPOSER_SCAN_BOX_TOP=-1
  FM_COMPOSER_SCAN_BOX_BOTTOM=-1
  FM_COMPOSER_SCAN_BOX_AMBIG=0
  # 1 when the selected (bottom-most, or cursor-holding) complete box is a
  # titled rounded box with an agent prompt glyph row that went unproven: the
  # one shape a Cortex identity would change (see the cortex=ask capability).
  FM_COMPOSER_SCAN_CORTEX_CANDIDATE=0
  FM_COMPOSER_SCAN_INCOMPLETE_BOX_FROM=-1
  FM_COMPOSER_SCAN_UNSAFE=0
  FM_COMPOSER_SCAN_CURSOR_EDGE=0
  FM_COMPOSER_SCAN_BARE_ROW=-1
  FM_COMPOSER_SCAN_SHELL_ROW=-1
  FM_COMPOSER_SCAN_LEFTBAR_START=-1
  FM_COMPOSER_SCAN_LEFTBAR_END=-1
  FM_COMPOSER_SCAN_PI_PAIR_FOUND=0
  FM_COMPOSER_SCAN_PI_PAIR_VALID=0
  FM_COMPOSER_SCAN_PI_OPEN=-1
  FM_COMPOSER_SCAN_PI_CLOSE=-1
  FM_COMPOSER_SCAN_PI_LAST_SEPARATOR=-1
  # The glyph PROOF of each envelope: the first row strictly inside it whose
  # content leads with an agent prompt glyph once its side borders are
  # stripped, and that glyph. This is what tells a composer container from a
  # decorative banner; it is recorded here, on the one pass that already walks
  # and trims every row, so the footer zone never re-reads the screen.
  FM_COMPOSER_SCAN_BOX_GLYPH_ROW=-1
  FM_COMPOSER_SCAN_BOX_GLYPH=
  FM_COMPOSER_SCAN_PI_GLYPH_ROW=-1
  FM_COMPOSER_SCAN_PI_GLYPH=
  FM_COMPOSER_SCAN_LEFTBAR_GLYPH_ROW=-1
  FM_COMPOSER_SCAN_LEFTBAR_GLYPH=
  local leftbar_start=-1 pi_open=-1 pi_lines=0 pi_max
  local probe row_glyph row_glyph_row
  local box_glyph_row=-1 box_glyph='' pi_glyph_row=-1 pi_glyph=''
  pi_max=$FM_COMPOSER_PI_MAX_LINES
  case "$pi_max" in ''|*[!0-9]*|0) pi_max=8 ;; esac
  while IFS= read -r line; do
    indent=${line%%[![:space:]]*}
    left_stripped="${line#"${line%%[![:space:]]*}"}"
    trimmed=$left_stripped
    fm_composer_normalize_trim_var trimmed
    kind=
    family=
    case "$trimmed" in
      '╭'*'╮') kind=top; family=rounded ;;
      '┌'*'┐') kind=top; family=light ;;
      '╔'*'╗') kind=top; family=double ;;
      '┏'*'┓') kind=top; family=heavy ;;
      '╰'*'╯') kind=bottom; family=rounded ;;
      '└'*'┘') kind=bottom; family=light ;;
      '╚'*'╝') kind=bottom; family=double ;;
      '┗'*'┛') kind=bottom; family=heavy ;;
      '+'*'+') kind=ascii; family=ascii ;;
    esac
    # This row's glyph proof, computed once for every envelope that contains
    # it: the same side-border strip _fm_composer_row_content performs, then
    # the agent-glyph test. A border row never carries a proof.
    row_glyph=''
    row_glyph_row=-1
    if [ -z "$kind" ]; then
      probe=$trimmed
      case "$probe" in
        '│'*'│') probe=${probe#│}; probe=${probe%│} ;;
        '┃'*'┃') probe=${probe#┃}; probe=${probe%┃} ;;
        '║'*'║') probe=${probe#║}; probe=${probe%║} ;;
        '|'*'|') probe=${probe#|}; probe=${probe%|} ;;
        '┃'*) probe=${probe#┃} ;;
      esac
      fm_composer_normalize_trim_var probe
      if fm_composer_leading_agent_glyph_var glyph "$probe"; then
        row_glyph=$glyph
        row_glyph_row=$row
      fi
    fi
    # Pi separator rows: a solid `─` rule at least 8 columns wide. A separator
    # closes the preceding candidate and immediately opens the next, so an
    # earlier transcript rule can never outrank the live bottom composer pair.
    if _fm_composer_pi_separator_row "$trimmed"; then
      FM_COMPOSER_SCAN_PI_LAST_SEPARATOR=$row
      if [ "$pi_open" -ge 0 ]; then
        FM_COMPOSER_SCAN_PI_PAIR_FOUND=1
        FM_COMPOSER_SCAN_PI_OPEN=$pi_open
        FM_COMPOSER_SCAN_PI_CLOSE=$row
        if [ "$pi_lines" -le "$pi_max" ]; then
          FM_COMPOSER_SCAN_PI_PAIR_VALID=1
        else
          FM_COMPOSER_SCAN_PI_PAIR_VALID=0
        fi
        FM_COMPOSER_SCAN_PI_GLYPH_ROW=$pi_glyph_row
        FM_COMPOSER_SCAN_PI_GLYPH=$pi_glyph
      fi
      pi_open=$row
      pi_lines=0
      pi_glyph_row=-1
      pi_glyph=''
    else
      if [ "$pi_open" -ge 0 ]; then
        pi_lines=$((pi_lines + 1))
        if [ "$pi_glyph_row" -lt 0 ] && [ "$row_glyph_row" -ge 0 ]; then
          pi_glyph_row=$row_glyph_row
          pi_glyph=$row_glyph
        fi
      fi
    fi
    # Left-bar rows (opencode): a heavy left bar `┃` opening the row with no
    # closing side border. A `┃…┃` row is a bordered box row, not a left bar.
    case "$trimmed" in
      '┃'*'┃') leftbar_start=-1 ;;
      '┃'*)
        if [ "$leftbar_start" -lt 0 ]; then
          leftbar_start=$row
          FM_COMPOSER_SCAN_LEFTBAR_GLYPH_ROW=-1
          FM_COMPOSER_SCAN_LEFTBAR_GLYPH=
        fi
        FM_COMPOSER_SCAN_LEFTBAR_START=$leftbar_start
        FM_COMPOSER_SCAN_LEFTBAR_END=$row
        if [ "$FM_COMPOSER_SCAN_LEFTBAR_GLYPH_ROW" -lt 0 ] && [ "$row_glyph_row" -ge 0 ]; then
          FM_COMPOSER_SCAN_LEFTBAR_GLYPH_ROW=$row_glyph_row
          FM_COMPOSER_SCAN_LEFTBAR_GLYPH=$row_glyph
        fi
        ;;
      *) leftbar_start=-1 ;;
    esac
    # Bare agent-glyph rows: the glyph itself is the container proof. Bare
    # shell glyphs are deliberately not candidates (dead-shell rule). Keep
    # lower shell prompts as staleness evidence for cursorless selection.
    # Pi's cost footer can open with `$0.000`; that is furniture, not a prompt.
    if [ "$top" -lt 0 ] && fm_composer_leading_shell_glyph_var glyph "$trimmed" \
       && ! _fm_composer_row_is_pi_status "$trimmed" \
       && ! _fm_composer_row_is_cortex_status "$trimmed"; then
      FM_COMPOSER_SCAN_SHELL_ROW=$row
    elif fm_composer_leading_agent_glyph_var glyph "$trimmed"; then
      FM_COMPOSER_SCAN_BARE_ROW=$row
    fi
    # Cursor safety: a cursor sitting on a structural edge row is never an
    # input row.
    if [ -n "$cy" ] && [ "$row" -eq "$cy" ] && fm_composer_row_has_edge "$trimmed"; then
      FM_COMPOSER_SCAN_CURSOR_EDGE=1
    fi
    # Complete-box state machine (all border families, geometry, ambiguity).
    if [ "$kind" = top ] || { [ "$kind" = ascii ] && [ "$top" -lt 0 ]; }; then
      if [ -n "$cy" ] && [ "$top" -ge 0 ] && [ "$top" -lt "$cy" ] && [ "$cy" -le "$row" ]; then
        FM_COMPOSER_SCAN_UNSAFE=1
      fi
      top=$row
      FM_COMPOSER_SCAN_INCOMPLETE_BOX_FROM=$row
      current_family=$family
      current_indent=$indent
      valid=1
      content_rows=0
      box_glyph_row=-1
      box_glyph=''
      geometry_ambiguous=0
      geometry_check=1
      titled_top=0
      titled_cand=0
      top_inner=$trimmed
      case "$family" in
        rounded) top_inner=${top_inner#╭}; top_inner=${top_inner%╮}; top_spaces=${top_inner//─/ } ;;
        light) top_inner=${top_inner#┌}; top_inner=${top_inner%┐}; top_spaces=${top_inner//─/ } ;;
        double) top_inner=${top_inner#╔}; top_inner=${top_inner%╗}; top_spaces=${top_inner//═/ } ;;
        heavy) top_inner=${top_inner#┏}; top_inner=${top_inner%┓}; top_spaces=${top_inner//━/ } ;;
        ascii) top_inner=${top_inner#+}; top_inner=${top_inner%+}; top_spaces=${top_inner//-/ } ;;
      esac
      case "$top_spaces" in
        *[![:space:]]*)
          # A TITLED top rule (Cortex Code writes the session name there,
          # verified cortex 1.1.104) is tolerated only for a pane the caller
          # proved is Cortex (the cortex=1 capability: tmux exact foreground
          # process name, herdr native agent probe), only on the rounded
          # family, and only when the title is printable ASCII embedded in
          # the rule, so the inner still starts and ends with `─` and every
          # title cell collapses to a space; the bottom rule and every
          # content row are then held to that same width. The tolerance is
          # also conditional on the box proving an agent prompt glyph row
          # when it closes (titled_top), because a titled box with no glyph
          # is exactly the decorative banner or dialog this rule must keep
          # ambiguous. Without the identity every titled box stays ambiguous.
          if [ "$cortex_proven" = 1 ] && [ "$family" = rounded ] \
             && _fm_composer_titled_rule_inner_ok "$top_inner"; then
            titled_top=1
            top_spaces=${top_inner//─/ }
            top_spaces=$(printf '%s' "$top_spaces" | LC_ALL=C sed 's/[!-~]/ /g')
          else
            [ "$family" != rounded ] || ! _fm_composer_titled_rule_inner_ok "$top_inner" \
              || titled_cand=1
            geometry_check=0
            geometry_ambiguous=1
          fi
          ;;
      esac
    elif [ "$kind" = bottom ] || { [ "$kind" = ascii ] && [ "$top" -ge 0 ]; }; then
      if [ "$top" -ge 0 ] && [ "$family" = "$current_family" ] \
         && [ "$valid" = 1 ] && [ "$content_rows" -gt 0 ]; then
        [ "$indent" = "$current_indent" ] || geometry_ambiguous=1
        if [ "$geometry_check" = 1 ]; then
          bottom_inner=$trimmed
          case "$family" in
            rounded) bottom_inner=${bottom_inner#╰}; bottom_inner=${bottom_inner%╯}; bottom_spaces=${bottom_inner//─/ } ;;
            light) bottom_inner=${bottom_inner#└}; bottom_inner=${bottom_inner%┘}; bottom_spaces=${bottom_inner//─/ } ;;
            double) bottom_inner=${bottom_inner#╚}; bottom_inner=${bottom_inner%╝}; bottom_spaces=${bottom_inner//═/ } ;;
            heavy) bottom_inner=${bottom_inner#┗}; bottom_inner=${bottom_inner%┛}; bottom_spaces=${bottom_inner//━/ } ;;
            ascii) bottom_inner=${bottom_inner#+}; bottom_inner=${bottom_inner%+}; bottom_spaces=${bottom_inner//-/ } ;;
          esac
          if [ "$bottom_spaces" != "$top_spaces" ]; then
            # A TITLED bottom border (grok writes its model name there) is
            # tolerated when the inner still starts and ends with the family's
            # own rule glyph: the corners, family, indent, and every content
            # row's geometry were already proven. Anything else is ambiguity.
            if ! _fm_composer_titled_bottom_ok "$family" "$bottom_inner" "$top_spaces"; then
              geometry_ambiguous=1
            fi
          fi
        fi
        if [ "$titled_top" = 1 ] && [ "$box_glyph_row" -lt 0 ]; then
          geometry_ambiguous=1
        fi
        if [ -n "$cy" ]; then
          if [ "$top" -lt "$cy" ] && [ "$cy" -le "$row" ]; then
            FM_COMPOSER_SCAN_BOX_TOP=$top
            FM_COMPOSER_SCAN_BOX_BOTTOM=$row
            FM_COMPOSER_SCAN_BOX_AMBIG=$geometry_ambiguous
            FM_COMPOSER_SCAN_BOX_GLYPH_ROW=$box_glyph_row
            FM_COMPOSER_SCAN_BOX_GLYPH=$box_glyph
            FM_COMPOSER_SCAN_CORTEX_CANDIDATE=0
            [ "$titled_cand" != 1 ] || [ "$box_glyph_row" -lt 0 ] || FM_COMPOSER_SCAN_CORTEX_CANDIDATE=1
          fi
        else
          FM_COMPOSER_SCAN_BOX_TOP=$top
          FM_COMPOSER_SCAN_BOX_BOTTOM=$row
          FM_COMPOSER_SCAN_BOX_AMBIG=$geometry_ambiguous
          FM_COMPOSER_SCAN_BOX_GLYPH_ROW=$box_glyph_row
          FM_COMPOSER_SCAN_BOX_GLYPH=$box_glyph
          FM_COMPOSER_SCAN_CORTEX_CANDIDATE=0
          [ "$titled_cand" != 1 ] || [ "$box_glyph_row" -lt 0 ] || FM_COMPOSER_SCAN_CORTEX_CANDIDATE=1
        fi
        FM_COMPOSER_SCAN_INCOMPLETE_BOX_FROM=-1
      else
        if [ "$FM_COMPOSER_SCAN_INCOMPLETE_BOX_FROM" -lt 0 ]; then
          FM_COMPOSER_SCAN_INCOMPLETE_BOX_FROM=$row
        fi
        if [ -n "$cy" ]; then
          if { [ "$top" -ge 0 ] && [ "$top" -lt "$cy" ] && [ "$cy" -le "$row" ]; } \
             || [ "$row" -eq "$cy" ]; then
            FM_COMPOSER_SCAN_UNSAFE=1
          fi
        fi
      fi
      top=-1
      current_family=
      current_indent=
      valid=0
      content_rows=0
    elif [ "$top" -ge 0 ]; then
      side_family=
      case "$trimmed" in
        '│'*'│') side_family=single ;;
        '┃'*'┃') side_family=heavy ;;
        '║'*'║') side_family=double ;;
        '|'*'|') side_family=ascii ;;
      esac
      case "$current_family:$side_family" in
        rounded:single|light:single|heavy:heavy|double:double|ascii:ascii)
          content_rows=$((content_rows + 1))
          if [ "$box_glyph_row" -lt 0 ] && [ "$row_glyph_row" -ge 0 ]; then
            box_glyph_row=$row_glyph_row
            box_glyph=$row_glyph
          fi
          [ "$indent" = "$current_indent" ] || geometry_ambiguous=1
          if [ "$geometry_check" = 1 ]; then
            content_inner=$trimmed
            case "$side_family" in
              single) content_inner=${content_inner#│}; content_inner=${content_inner%│} ;;
              heavy) content_inner=${content_inner#┃}; content_inner=${content_inner%┃} ;;
              double) content_inner=${content_inner#║}; content_inner=${content_inner%║} ;;
              ascii) content_inner=${content_inner#|}; content_inner=${content_inner%|} ;;
            esac
            if content_spaces=$(fm_composer_geometry_spaces "$content_inner"); then
              [ "$content_spaces" = "$top_spaces" ] || geometry_ambiguous=1
            else
              geometry_ambiguous=1
            fi
          fi
          ;;
        *) valid=0 ;;
      esac
    fi
    row=$((row + 1))
  done <<EOF
$pane
EOF
  if [ -n "$cy" ] && [ "$top" -ge 0 ] && [ "$top" -lt "$cy" ]; then
    FM_COMPOSER_SCAN_UNSAFE=1
  fi
}

# 0 when <title> is exactly the typed Grok model/effort title shape.
_fm_composer_grok_typed_title_ok() {  # <title>
  local title=$1 effort model
  case "$title" in
    'Grok '*\ \(low\)) effort=low ;;
    'Grok '*\ \(medium\)) effort=medium ;;
    'Grok '*\ \(high\)) effort=high ;;
    'Grok '*\ \(xhigh\)) effort=xhigh ;;
    *) return 1 ;;
  esac
  model=${title#Grok }
  model=${model%" ($effort)"}
  [ -n "$model" ] || return 1
  case "$model" in *[!A-Za-z0-9._-]*) return 1 ;; esac
  return 0
}

# 0 when a rounded top rule's inner (corners already stripped) reads as a
# printable ASCII TITLE embedded in the rule: it starts and ends with `─` and
# the title between them is printable ASCII only, so a non-ASCII or malformed
# title stays ambiguous. Rounded only: Cortex Code draws no other family. The
# caller gates this on the cortex=1 capability.
_fm_composer_titled_rule_inner_ok() {  # <top-inner>
  local inner=$1 spaces
  fm_composer_normalize_trim_var inner
  case "$inner" in
    '─'*'─') ;;
    *) return 1 ;;
  esac
  spaces=${inner//─/ }
  spaces=$(printf '%s' "$spaces" | LC_ALL=C sed 's/[!-~]/ /g')
  case "$spaces" in
    *[![:space:]]*) return 1 ;;
  esac
  return 0
}

# 0 when a mismatched bottom border reads as a legitimate TITLE: the trimmed
# inner (corners already stripped) still starts and ends with the family's own
# rule glyph, so the title is embedded IN the rule rather than replacing it.
_fm_composer_titled_bottom_ok() {  # <family> <bottom-inner> <top-spaces>
  local family=$1 inner=$2 expected=$3 dash spaces title
  fm_composer_normalize_trim_var inner
  case "$family" in
    rounded|light) dash='─' ;;
    double) dash='═' ;;
    heavy) dash='━' ;;
    ascii) dash='-' ;;
    *) return 1 ;;
  esac
  case "$inner" in
    "$dash"*"$dash") ;;
    *) return 1 ;;
  esac
  title=${inner//"$dash"/}
  fm_composer_normalize_trim_var title
  # Grok 1.0.44 appends its approval mode after the typed title, joined by a
  # mid-dot. Only that exact suffix on a typed Grok title is known; the single
  # mid-dot column is swapped for an ASCII one so it cannot survive as residue
  # in the geometry comparison, while any other mid-dot stays non-space.
  case "$title" in
    *' · always-approve')
      # Only the rounded family was observed for this approval-title shape.
      [ "$family" = rounded ] || return 1
      if [[ "$title" == 'Weekly limit left: '* ]]; then
        printf '%s' "$title" | grep -Eq '^Weekly limit left: [0-9]+% · Grok [A-Za-z0-9._-]+ \((low|medium|high|xhigh)\) · always-approve$' || return 1
      else
        _fm_composer_grok_typed_title_ok "${title%' · always-approve'}" || return 1
      fi
      inner=${inner//·/.}
      ;;
  esac
  spaces=${inner//"$dash"/ }
  spaces=$(printf '%s' "$spaces" | LC_ALL=C sed 's/[!-~]/ /g')
  case "$spaces" in
    *[![:space:]]*) return 1 ;;
  esac
  [ "$spaces" = "$expected" ] && return 0

  # Grok 1.0.5 renders its real model title FM_COMPOSER_GROK_TITLE_OVERHANG
  # columns wider than the otherwise aligned top and content rows (issue
  # #3436; see the constant's definition for provenance and caveats). Accept
  # only that exact overhang and only the typed Grok model/effort title
  # shape, which Grok 1.0.44's approval suffix can never match: 1.0.44 draws
  # that title at the aligned width, so no overhang shape carrying it has
  # been observed and none is accepted. This keeps arbitrary malformed bottoms
  # ambiguous while preserving the complete-box proof around a genuinely idle
  # or pending Grok composer.
  local overhang
  overhang=$(printf '%*s' "$FM_COMPOSER_GROK_TITLE_OVERHANG" '')
  [ "$spaces" = "$expected$overhang" ] || return 1
  _fm_composer_grok_typed_title_ok "$title"
}

# fm_composer_row_has_edge: 0 when the trimmed row starts or ends with a
# box-drawing/edge glyph - a structural row, never an input row.
# The half-block glyphs are edges too. Herdr draws a composer's top and bottom
# rules with ▄ and ▀ instead of the box-drawing family, so without them a bare
# composer's WRAP region walks straight through its own closing rule and
# swallows the footer below it - which reads as real typed text and turns an
# idle pane into a false `pending`. Measured live on a herdr cursor pane, where
# the wrap region ran from the composer row through the model and path rows.
fm_composer_row_has_edge() {  # <trimmed-row>
  local row=$1
  fm_composer_normalize_trim_var row
  case "$row" in
    '│'*|*'│'|'┃'*|*'┃'|'║'*|*'║'|'╭'*|*'╭'|'╮'*|*'╮'|\
    '┌'*|*'┌'|'┐'*|*'┐'|'╔'*|*'╔'|'╗'*|*'╗'|'┏'*|*'┏'|'┓'*|*'┓'|\
    '╰'*|*'╰'|'╯'*|*'╯'|'└'*|*'└'|'┘'*|*'┘'|'╚'*|*'╚'|'╝'*|*'╝'|\
    '┗'*|*'┗'|'┛'*|*'┛'|'─'*|*'─'|'━'*|*'━'|'═'*|*'═'|'|'*|*'|'|'+'*|*'+'|\
    '▀'*|*'▀'|'▄'*|*'▄'|'▁'*|*'▁'|'▔'*|*'▔')
      return 0
      ;;
  esac
  return 1
}

# fm_composer_geometry_spaces: prove a box content row blank to the same width
# as its border. One leading prompt glyph is blanked (every prompt glyph
# occupies one column), the content is normalized so a Unicode space cannot
# defeat the blankness proof, then every remaining ASCII-printable is mapped to
# a space; any other residue fails the proof.
fm_composer_geometry_spaces() {  # <content-inner> -> spaces
  local LC_ALL=C content=$1 glyph
  fm_composer_normalize_spaces_var content
  if fm_composer_leading_prompt_glyph_var glyph "$content"; then
    content=${content/"$glyph"/ }
  fi
  content=${content//!/ }
  content=${content//[\"-~]/ }
  case "$content" in
    *[![:space:]]*) return 1 ;;
  esac
  printf '%s' "$content"
}

# _fm_composer_screen_row_into: store row <n> (zero-based) of <screen> in <varname>.
_fm_composer_screen_row_into() {  # <varname> <n> <screen>
  local __fmsr_var=$1 __fmsr_target=$2 __fmsr_idx=0 __fmsr_line
  printf -v "$__fmsr_var" '%s' ''
  while IFS= read -r __fmsr_line || [ -n "$__fmsr_line" ]; do
    if [ "$__fmsr_idx" -eq "$__fmsr_target" ]; then
      printf -v "$__fmsr_var" '%s' "$__fmsr_line"
      return 0
    fi
    __fmsr_idx=$((__fmsr_idx + 1))
  done <<EOF
$3
EOF
}

# _fm_composer_screen_row: print row <n> (zero-based) of <screen>.
_fm_composer_screen_row() {  # <n> <screen>
  local target=$1 idx=0 line
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$idx" -eq "$target" ]; then
      printf '%s\n' "$line"
      return 0
    fi
    idx=$((idx + 1))
  done <<EOF
$2
EOF
}

_fm_composer_strip_box_sides_var() {  # <varname>
  local __fmsbs_var=$1 __fmsbs_s=${!1}
  fm_composer_normalize_trim_var __fmsbs_s
  case "$__fmsbs_s" in
    '│'*'│') __fmsbs_s=${__fmsbs_s#│}; __fmsbs_s=${__fmsbs_s%│} ;;
    '┃'*'┃') __fmsbs_s=${__fmsbs_s#┃}; __fmsbs_s=${__fmsbs_s%┃} ;;
    '║'*'║') __fmsbs_s=${__fmsbs_s#║}; __fmsbs_s=${__fmsbs_s%║} ;;
    '|'*'|') __fmsbs_s=${__fmsbs_s#|}; __fmsbs_s=${__fmsbs_s%|} ;;
  esac
  fm_composer_normalize_trim_var __fmsbs_s
  printf -v "$__fmsbs_var" '%s' "$__fmsbs_s"
}

# _fm_composer_row_content: extract the classification content of one raw row:
# ghost-strip when styled, plain otherwise, normalize-trim, and strip one
# matching pair of side border glyphs.
_fm_composer_row_content() {  # <raw-row> <styled> -> content on stdout
  local raw=$1 styled=$2 stripped
  if [ "$styled" = 1 ]; then
    stripped=$(printf '%s\n' "$raw" | fm_composer_strip_ghost)
  else
    stripped=$(printf '%s\n' "$raw" | fm_composer_strip_ansi)
  fi
  _fm_composer_strip_box_sides_var stripped
  printf '%s' "$stripped"
}

# _fm_composer_classify_rows: shared multi-row container verdict for the box
# and separated shapes: pending beats empty, an unreadable row is unknown, and
# geometry ambiguity turns pending into pending-unproven and empty into
# unknown (an ambiguous container is not positive proof).
_fm_composer_classify_rows() {  # <screen> <styled> <ambiguous> <first-row> <last-row>
  local screen=$1 styled=$2 ambiguous=$3 first=$4 last=$5
  local row raw='' content='' plain='' state unknown_seen=0
  row=$first
  while [ "$row" -le "$last" ]; do
    if [ "$styled" = 1 ] && [ "${_FM_COMPOSER_GHOST_LOADED:-0}" = 1 ]; then
      _fm_composer_screen_row_into content "$row" "$_FM_COMPOSER_GHOST_SCREEN"
      _fm_composer_strip_box_sides_var content
    elif [ "$styled" != 1 ] && [ -n "${_FM_COMPOSER_PLAIN_SCREEN+x}" ]; then
      _fm_composer_screen_row_into content "$row" "$_FM_COMPOSER_PLAIN_SCREEN"
      _fm_composer_strip_box_sides_var content
    else
      _fm_composer_screen_row_into raw "$row" "$screen"
      content=$(_fm_composer_row_content "$raw" "$styled")
    fi
    if [ -n "${_FM_COMPOSER_PLAIN_SCREEN+x}" ]; then
      _fm_composer_screen_row_into plain "$row" "$_FM_COMPOSER_PLAIN_SCREEN"
      _fm_composer_strip_box_sides_var plain
    else
      [ -n "$raw" ] || _fm_composer_screen_row_into raw "$row" "$screen"
      plain=$(_fm_composer_row_content "$raw" 0)
    fi
    state=$(fm_composer_classify_content 1 "$content" \
      "${FM_COMPOSER_IDLE_RE:-$FM_COMPOSER_IDLE_RE_DEFAULT}" insensitive "$plain" 1 "$styled")
    case "$state" in
      pending)
        if [ "$ambiguous" = 1 ]; then printf 'pending-unproven'; else printf 'pending'; fi
        return 0
        ;;
      unknown) unknown_seen=1 ;;
    esac
    raw=''
    row=$((row + 1))
  done
  if [ "$unknown_seen" = 1 ] || [ "$ambiguous" = 1 ]; then
    printf 'unknown'
  else
    printf 'empty'
  fi
}

# _fm_composer_classify_bare_row: the bare agent-glyph row verdict, including
# the styled=0 degradation: without styling, trailing text after the glyph may
# be the harness's own idle suggestion (claude's rotating dim hint, codex's
# `Use /skills ...`), so it must read `unknown` rather than a false `pending`.
_fm_composer_classify_bare_row() {  # <screen> <styled> <row>
  local screen=$1 styled=$2 row=$3 raw='' content='' plain='' state
  if [ "$styled" = 1 ] && [ "${_FM_COMPOSER_GHOST_LOADED:-0}" = 1 ]; then
    _fm_composer_screen_row_into content "$row" "$_FM_COMPOSER_GHOST_SCREEN"
    _fm_composer_strip_box_sides_var content
  elif [ "$styled" != 1 ] && [ -n "${_FM_COMPOSER_PLAIN_SCREEN+x}" ]; then
    _fm_composer_screen_row_into content "$row" "$_FM_COMPOSER_PLAIN_SCREEN"
    _fm_composer_strip_box_sides_var content
  else
    _fm_composer_screen_row_into raw "$row" "$screen"
    content=$(_fm_composer_row_content "$raw" "$styled")
  fi
  if [ -n "${_FM_COMPOSER_PLAIN_SCREEN+x}" ]; then
    _fm_composer_screen_row_into plain "$row" "$_FM_COMPOSER_PLAIN_SCREEN"
    _fm_composer_strip_box_sides_var plain
  else
    [ -n "$raw" ] || _fm_composer_screen_row_into raw "$row" "$screen"
    plain=$(_fm_composer_row_content "$raw" 0)
  fi
  _fm_composer_bare_row_strip_furniture_var content
  _fm_composer_bare_row_strip_furniture_var plain
  state=$(fm_composer_classify_content 0 "$content" \
    "${FM_COMPOSER_IDLE_RE:-$FM_COMPOSER_IDLE_RE_DEFAULT}" insensitive "$plain" 0 "$styled")
  if [ "$styled" != 1 ] && [ "$state" != empty ] \
     && _fm_composer_bare_row_is_placeholder "$plain"; then
    printf 'empty'
    return 0
  fi
  if [ "$styled" != 1 ] && [ "$state" = pending ]; then
    printf 'unknown'
    return 0
  fi
  printf '%s' "$state"
}

# _fm_composer_row_is_omp_status: 0 when the trimmed row is omp's status line
# (FM_COMPOSER_OMP_STATUS_RE_DEFAULT above) - composer furniture that sits
# below a bare composer and must bound its wrap region exactly as an edge does.
_fm_composer_row_is_omp_status() {  # <trimmed-row>
  if [ -z "${FM_COMPOSER_OMP_STATUS_RE:-}" ]; then
    local LC_ALL=C __omp_s=$1
    case "$__omp_s" in
      *'·'*|*"$_FM_COMPOSER_BRAILLE_A0"*|*"$_FM_COMPOSER_BRAILLE_A1"*|*"$_FM_COMPOSER_BRAILLE_A2"*|*"$_FM_COMPOSER_BRAILLE_A3"*) ;;
      *) return 1 ;;
    esac
  fi
  fm_composer_idle_matches "$1" "${FM_COMPOSER_OMP_STATUS_RE:-$FM_COMPOSER_OMP_STATUS_RE_DEFAULT}" sensitive
}

# _fm_composer_row_is_kimi_context: 0 when the trimmed row is Kimi's pinned
# context-usage cell and nothing else (FM_COMPOSER_KIMI_CONTEXT_RE_DEFAULT).
_fm_composer_row_is_kimi_context() {  # <trimmed-row>
  fm_composer_idle_matches "$1" "${FM_COMPOSER_KIMI_CONTEXT_RE:-$FM_COMPOSER_KIMI_CONTEXT_RE_DEFAULT}" sensitive
}

# _fm_composer_kimi_footer_pair_at: 0 when rows <n> and <n>+1 of
# <plain-screen> are Kimi 2.1.1's pinned footer pair below its bordered
# composer: the status row directly above the anchored context cell (the
# proof at FM_COMPOSER_KIMI_CONTEXT_RE_DEFAULT). The status row's own content
# is never matched - tier, model, effort, path, branch, and hints are all
# version-variable - but it must be non-blank, carry no structural edge, and
# lead with no prompt glyph. Requiring the whole pair is what confines the
# rule to verified Kimi frames: either row alone below an envelope stays
# unclaimed activity. Consulted only by the cursorless staleness probe below
# a selected envelope, where it can only move the probe PAST rows the harness
# itself pins there; the first unclaimed row keeps the probe's rejection.
_fm_composer_kimi_footer_pair_at() {  # <plain-screen> <row>
  local plain=$1 row=$2 trimmed below glyph
  trimmed=$(_fm_composer_screen_row "$row" "$plain")
  fm_composer_normalize_trim_var trimmed
  [ -n "$trimmed" ] || return 1
  if fm_composer_row_has_edge "$trimmed"; then return 1; fi
  if fm_composer_leading_prompt_glyph_var glyph "$trimmed"; then return 1; fi
  below=$(_fm_composer_screen_row "$((row + 1))" "$plain")
  fm_composer_normalize_trim_var below
  _fm_composer_row_is_kimi_context "$below"
}

# _fm_composer_row_is_codex_footer: match one complete candidate row; only
# _fm_composer_codex_footer_run may establish a bare composer's boundary.
_fm_composer_row_is_codex_footer() {  # <trimmed-row>
  case "$1" in
    *'Context '*|*'? for shortcuts'*|*'⚠'*) ;;
    *) return 1 ;;
  esac
  fm_composer_idle_matches "$1" "$FM_COMPOSER_CODEX_FOOTER_RE_DEFAULT" sensitive
}

# A boundary needs a trailing run through the capture's bottom: at most one
# model/status row, then at most one hint, then optional warnings (inline on
# the hint or on their own row). Omitted rows are allowed, but warnings alone
# are not. Only blank rows may follow the run. Ordinary content, reversed
# order, or duplicate rows keep the candidate inside composer input.
_fm_composer_codex_footer_run() {
  local plain=$1 first=$2 line order=0 next idx=0
  while IFS= read -r line; do
    if [ "$idx" -lt "$first" ]; then
      idx=$((idx + 1))
      continue
    fi
    idx=$((idx + 1))
    fm_composer_normalize_trim_var line
    if [ -z "$line" ]; then
      [ "$order" -gt 0 ] || return 1
      order=4
      continue
    fi
    _fm_composer_row_is_codex_footer "$line" || return 1
    case "$line" in
      *'? for shortcuts'*'⚠'*) next=3 ;;
      *'? for shortcuts'*) next=2 ;;
      '⚠'*) [ "$order" -gt 0 ] || return 1; next=3 ;;
      *) next=1 ;;
    esac
    [ "$next" -gt "$order" ] || return 1
    order=$next
  done <<EOF
$plain
EOF
  [ "$order" -gt 0 ]
}

# _fm_composer_bare_row_is_placeholder: 0 when the plain bare <row> is exactly
# an agent glyph followed by that glyph's own entry in
# FM_COMPOSER_BARE_PLACEHOLDERS_DEFAULT, and nothing else.
_fm_composer_bare_row_is_placeholder() {  # <plain-row>
  local row=$1 glyph='' body entry_glyph entry_text
  fm_composer_leading_agent_glyph_var glyph "$row" || return 1
  body=${row#*"$glyph"}
  fm_composer_normalize_trim_var body
  [ -n "$body" ] || return 1
  while IFS=$'\t' read -r entry_glyph entry_text; do
    [ "$entry_glyph" = "$glyph" ] && [ "$entry_text" = "$body" ] && return 0
  done <<EOF
$FM_COMPOSER_BARE_PLACEHOLDERS_DEFAULT
EOF
  return 1
}

# _fm_composer_row_is_pi_status: 0 when the trimmed row is Pi's dollar-first
# footer stats row (FM_COMPOSER_PI_STATUS_RE_DEFAULT above). Furniture below
# the separated pair; a `$` cost cell must not count as a dead-shell prompt.
_fm_composer_row_is_pi_status() {  # <trimmed-row>
  fm_composer_idle_matches "$1" "$FM_COMPOSER_PI_STATUS_RE_DEFAULT" sensitive
}

# _fm_composer_row_is_cortex_status: 0 when the trimmed row is Cortex Code's
# mode line drawn under its composer (`>> bypass safeguards  |  teams: off  |
# plan: off  |  guard: on ...`, verified cortex 1.1.104). Its leading `>>` would
# otherwise read as a dead-shell prompt below the composer and make the
# composer unprovable. The wording follows the terminal width (`teams: off` at
# 100 columns, `teams mode: off` at 120), so the match needs the `>> ` opener,
# a `teams` cell, and a later `plan` cell, all ` | ` separated.
_fm_composer_row_is_cortex_status() {  # <trimmed-row>
  case "$1" in
    '>> '*' | '*teams*' | '*plan*) return 0 ;;
  esac
  return 1
}

# _fm_composer_row_is_braille_furniture: 0 when the row is non-blank and its
# non-whitespace content is entirely braille cells (fm_composer_strip_braille
# above) - an animation row that never counts as typed content and bounds a
# bare composer's wrap region. A blank row is not furniture (the blank-row
# rules own it), and a row mixing braille with anything else is not either.
_fm_composer_row_is_braille_furniture() {  # <row>
  local row=$1 rest
  fm_composer_normalize_trim_var row
  [ -n "$row" ] || return 1
  rest=$(printf '%s\n' "$row" | fm_composer_strip_braille)
  fm_composer_normalize_trim_var rest
  [ -z "$rest" ]
}

# _fm_composer_bare_row_strip_furniture_var: on a bare agent-glyph row, reduce
# the row to its glyph when everything behind the glyph is braille furniture,
# in place through the named variable; a row whose tail carries anything else,
# and a row with no agent glyph, are left untouched. This is the glyph-row half
# of the braille rule: codex 0.154's starfield cells behind its (stripped)
# placeholder must not stand in for typed input.
_fm_composer_bare_row_strip_furniture_var() {  # <varname>
  local __fmbf_name=$1 __fmbf_text=${!1} __fmbf_glyph='' __fmbf_body
  fm_composer_leading_agent_glyph_var __fmbf_glyph "$__fmbf_text" || return 0
  __fmbf_body=${__fmbf_text#*"$__fmbf_glyph"}
  if _fm_composer_row_is_braille_furniture "$__fmbf_body"; then
    printf -v "$__fmbf_name" '%s' "$__fmbf_glyph"
  fi
}

# _fm_composer_wrap_region_ok: 0 when every row STRICTLY BELOW <glyph-row>
# through <cursor-row> is non-blank and carries no structural edge - the
# contiguity proof that those rows are the bare composer's wrapped input
# rather than unrelated screen content.
_fm_composer_wrap_region_ok() {  # <plain-screen> <glyph-row> <cursor-row>
  local plain=$1 g=$2 cy=$3 row line trimmed glyph
  row=$((g + 1))
  while [ "$row" -le "$cy" ]; do
    line=$(_fm_composer_screen_row "$row" "$plain")
    trimmed=$line
    fm_composer_normalize_trim_var trimmed
    [ -n "$trimmed" ] || return 1
    if fm_composer_row_has_edge "$trimmed"; then return 1; fi
    if _fm_composer_row_is_omp_status "$trimmed"; then return 1; fi
    if _fm_composer_codex_footer_run "$plain" "$row"; then return 1; fi
    if _fm_composer_row_is_braille_furniture "$trimmed"; then return 1; fi
    if fm_composer_leading_shell_glyph_var glyph "$trimmed"; then return 1; fi
    row=$((row + 1))
  done
  return 0
}

# _fm_composer_classify_bare_wrap: the bare composer plus its wrap region.
# Content is the glyph row (glyph stripped) plus every continuation row down
# to the cursor. Ghost-stripped-to-nothing rows are an empty composer whose
# suggestion happened to wrap; any surviving text is pending when styling can
# prove it real and unknown otherwise (the same styled=0 degradation as the
# glyph row itself).
_fm_composer_classify_bare_wrap() {  # <screen> <styled> <glyph-row> <cursor-row>
  local screen=$1 styled=$2 g=$3 cy=$4 row raw='' content='' glyph='' text_seen=0
  row=$g
  while [ "$row" -le "$cy" ]; do
    if [ "$styled" = 1 ] && [ "${_FM_COMPOSER_GHOST_LOADED:-0}" = 1 ]; then
      _fm_composer_screen_row_into content "$row" "$_FM_COMPOSER_GHOST_SCREEN"
      _fm_composer_strip_box_sides_var content
    elif [ "$styled" != 1 ] && [ -n "${_FM_COMPOSER_PLAIN_SCREEN+x}" ]; then
      _fm_composer_screen_row_into content "$row" "$_FM_COMPOSER_PLAIN_SCREEN"
      _fm_composer_strip_box_sides_var content
    else
      _fm_composer_screen_row_into raw "$row" "$screen"
      content=$(_fm_composer_row_content "$raw" "$styled")
    fi
    if [ "$row" -eq "$g" ]; then
      _fm_composer_bare_row_strip_furniture_var content
      if fm_composer_leading_agent_glyph_var glyph "$content"; then
        content=${content#*"$glyph"}
      fi
    fi
    fm_composer_normalize_trim_var content
    [ -z "$content" ] || text_seen=1
    row=$((row + 1))
  done
  if [ "$text_seen" = 0 ]; then
    printf 'empty'
    return 0
  fi
  if [ "$styled" = 1 ]; then printf 'pending'; else printf 'unknown'; fi
}

# OpenCode renders the pane's working directory and git branch as a right-aligned
# "<cwd>:<branch>" indicator inside the composer's bottom rows, present since
# 1.18.0 (upstream anomalyco/opencode#36457, merged 2026-07-11) and drawn
# whenever the pane has an active session and no higher-priority footer hint;
# observed live on 1.18.31, tmux backend, 2026-09-18 (dated evidence in
# docs/verification/runtime-backends.md). The string wraps over up to three
# rail-width fragments on the rows immediately above the mode/model footer
# row, and its final fragment is drawn at the right end of the footer row
# itself. The fragments are drawn in a grey whose luminance sits exactly on
# the ghost-luma ceiling (RGB 128,128,128), so they survive
# fm_composer_strip_ghost and an idle 1.18.31 pane used to answer `pending`,
# which skipped the steering doorbell, the watcher's re-ring ladder, and
# /exit typing for every such worker. The recognition is structural, never a
# match on one machine's paths, and position-gated, so a wrong call defers
# except the documented residual: a lone whitespace-free "~/..." or absolute
# "/<name>..." token typed
# so far right that its text starts beyond the region's midpoint
# (_fm_composer_leftbar_cwd_start).

# _fm_composer_leftbar_cwd_start: the first row of that furniture run inside
# a leftbar composer region (<first-row>..<last-row>), or -1 when the region
# carries none. Recognition is structural and position-gated:
#   - the run is the contiguous rows immediately above the footer row (the
#     region's LAST row, which must match the footer); the
#     string wraps BOTTOM-aligned, so a cwd:branch shorter than the rail
#     leaves blank rail rows ABOVE its fragments and never between them and
#     the footer (verified live on 1.18.31, 2026-09-18: the one-fragment
#     "~/.treehouse/anvil-99d6f9/2/anvil:fm/" sat directly above the footer
#     under two blank rail rows, tests/fixtures/opencode-1.18.31-cwd/
#     opencode-1.18.31-idle-short-cwd.ansi), so the walk tolerates no gap;
#   - every run row's content is a single whitespace-free token that does
#     NOT start at the composer's left edge: its gap after the bar exceeds
#     half the REGION's width (the widest trimmed plain row across the
#     region), so real typed text - which starts at the left edge, inside
#     the left half - is still typed text, and a path-shaped string a user
#     typed there is typed text too (position, not shape alone, decides);
#   - the run's TOPMOST fragment itself begins with "~/" (a cwd under $HOME)
#     or is an absolute path with at least one character that is neither "/"
#     nor whitespace after its leading slash (a cwd outside $HOME, such as a
#     worktree pool under /srv), so the fragments concatenate to a path,
#     optionally followed by ":<branch>" (each fragment is a single
#     whitespace-free token). Checking the top fragment's own bytes keeps a
#     typed lone "~" above the run from assembling a false "~/" across the
#     typed-row boundary. A lone "/" (or a run of slashes only) is
#     deliberately NOT accepted: a composer holding only "/" is the first
#     keystroke of a slash command and must never read empty. A typed slash
#     command such as "/exit" starts at the left edge and fails the position
#     gate above, so only a right-half token is at stake. The string's
#     final fragment at the right end of the footer row is not read: that
#     row is already furniture by the footer regex.
# Anything else - a left-edge token, a multi-word row, a fragment that is
# not part of such a path - ends the walk and leaves the rows to the
# ordinary verdict, so a wrong call defers (pending) unless the composer's
# only content is a lone whitespace-free token that starts in the right
# half of the region; that residual is accepted and pinned by test. A
# fragment with no path start (a bare tail
# continuation, or a rail whose string is too long for the composer's
# visible rows) fails the check by construction, deferring instead; a
# truncated rail whose topmost visible fragment happens to begin at a
# "/<name>" wrap boundary is still furniture and is accepted.
# The tests operate on the plain row (fm_composer_strip_ansi), so the
# recognition is styling-independent and holds under any
# FM_COMPOSER_GHOST_LUMA_MAX.
_fm_composer_leftbar_cwd_start() {  # <screen> <first-row> <last-row>
  local screen=$1 first=$2 last=$3
  local plain row raw rest frag indent len width=0 top_frag='' start=-1
  local footer_re=${FM_COMPOSER_LEFTBAR_FOOTER_RE:-$FM_COMPOSER_LEFTBAR_FOOTER_RE_DEFAULT}
  if [ -n "${FM_COMPOSER_PRELOADED_PLAIN_FILE:-}" ] \
    && [ -f "$FM_COMPOSER_PRELOADED_PLAIN_FILE" ] && [ ! -L "$FM_COMPOSER_PRELOADED_PLAIN_FILE" ] && [ -r "$FM_COMPOSER_PRELOADED_PLAIN_FILE" ]; then
    plain=$(<"$FM_COMPOSER_PRELOADED_PLAIN_FILE")
  else
    plain=$(printf '%s\n' "$screen" | fm_composer_strip_ansi)
  fi
  # The footer row is the region's LAST row (the same rule the classification
  # loop applies); the furniture run ends on the row above it, and a last row
  # that is not the footer leaves the region without such furniture.
  raw=$(_fm_composer_screen_row "$last" "$plain")
  rest=$(_fm_composer_leftbar_plain_content "$raw")
  fm_composer_idle_matches "$rest" "$footer_re" sensitive || return 1
  # The region's width: the widest trimmed plain row across first..last. The
  # furniture is right-aligned and the widest rows reach the pane's right
  # edge in the live captures, so this tracks the composer's real width; a
  # short token typed into an otherwise empty composer must not clear a
  # position gate measured against its own short row.
  row=$first
  while [ "$row" -le "$last" ]; do
    raw=$(_fm_composer_screen_row "$row" "$plain")
    rest=$raw
    fm_composer_normalize_trim_var rest
    len=${#rest}
    if [ "$len" -gt "$width" ]; then width=$len; fi
    row=$((row + 1))
  done
  row=$((last - 1))
  while [ "$row" -ge "$first" ]; do
    raw=$(_fm_composer_screen_row "$row" "$plain")
    rest=$raw
    fm_composer_normalize_trim_var rest
    case "$rest" in
      '┃'*) rest=${rest#┃} ;;
      *) break ;;
    esac
    fm_composer_normalize_spaces_var rest
    indent=${rest%%[![:space:]]*}
    indent=${#indent}
    frag=$rest
    frag=${frag#"${frag%%[![:space:]]*}"}
    frag=${frag%"${frag##*[![:space:]]}"}
    [ -n "$frag" ] || break
    case "$frag" in *[[:space:]]*) break ;; esac
    # Position, not shape alone: typed input starts at the composer's left
    # edge, so a fragment whose gap after the bar does not exceed half the
    # region's width is typed text and ends the run. The width is the
    # region's, not this row's own length: a short space-prefixed token
    # typed into an otherwise empty composer must not clear a gate measured
    # against its own short row.
    [ $((indent * 2)) -gt "$width" ] || break
    top_frag=$frag
    start=$row
    row=$((row - 1))
  done
  [ -n "$top_frag" ] || return 1
  # The prefix is checked on the TOPMOST recognised fragment's own bytes, not
  # on the concatenation: a typed lone "~" directly above the run must not be
  # absorbed into the run; it stays an ordinary typed row above it.
  # A shell case pattern cannot spell a literal "~/" without shellcheck
  # SC2088 (tilde does not expand in quotes), so the prefix is built once.
  local tilde tilde_slash
  tilde=$(printf '~')
  tilde_slash="$tilde/"
  case "$top_frag" in
    "$tilde_slash"*) printf '%s\n' "$start"; return 0 ;;
    /*[!/]*) printf '%s\n' "$start"; return 0 ;;
  esac
  return 1
}

# _fm_composer_classify_leftbar: opencode's left-bar composer. Blank rows and
# the idle hint read empty; the run's LAST row may be the mode/model footer
# (composer furniture, never typed text), and the right-aligned
# cwd:branch furniture OpenCode draws there since 1.18.0 (the rows
# immediately above that footer, recognised by
# _fm_composer_leftbar_cwd_start) is composer furniture too. Real content is
# pending when styling can prove it real, unknown otherwise.
# _fm_composer_row_is_leftbar_footer: 0 when the run's LAST row is opencode's
# own mode/model/branch line (FM_COMPOSER_LEFTBAR_FOOTER_RE_DEFAULT above)
# rather than typed text. Proved from BOTH forms of that row - the ghost-
# stripped content and the ANSI-stripped plain row - because opencode draws
# the footer's identifying cells DE-EMPHASISED: verified live on opencode
# 1.19.0, which renders the mode word at RGB 67;133;190 and the middle-dot
# separators at 111;110;105, luminances 119.8 and 109.7 against the 128
# ghost threshold. fm_composer_strip_ghost exists to answer "what did the human
# type?", so it deleted exactly the cells that identify the footer, the
# column-zero anchor became unreachable on every styled backend (tmux, Herdr,
# Zellij - which is all of them, since the unstyled row keeps its styling
# bytes), and a real idle composer read `pending`: the verdict that refuses
# every send, restart, and shutdown and skips every steer doorbell. Proving the
# furniture on the row ghost stripping cannot reach is the fix. What makes that
# safe is what the plain form can and cannot newly reach: a row is exempted by
# the plain form only when the ghost-stripped row still fails the pattern,
# which means the stripped content is non-empty while its own leading
# `Build`/`Plan` cell was deleted as ghost. Nothing opencode draws
# de-emphasises a typed row's own leading cells - only its furniture is drawn
# dimmed - so the only rows the plain form admits beyond the stripped one are
# de-emphasised furniture, and the mode footer is the only furniture opencode
# draws that opens with a mode word. That makes the exemption self-confirming
# rather than asserted, and it is the argument to recheck when a new opencode
# release moves a colour.
_fm_composer_row_is_leftbar_footer() {  # <stripped-content> <plain-content> <footer-re>
  fm_composer_idle_matches "$1" "$3" sensitive && return 0
  fm_composer_idle_matches "$2" "$3" sensitive
}

# _fm_composer_leftbar_plain_content: the left-bar content cell's second form,
# normalized exactly like the ghost-stripped cell it is paired with, and the
# ONE definition of that form: the classifier, the extractor, and the
# cwd/branch recogniser all prove the footer from it, so they cannot drift.
# Only the LAST row of a run can exempt anything (see
# _fm_composer_row_is_leftbar_footer), so every call site takes it from here
# inside its last-row branch rather than paying a second capture and sed on
# every row of every composer read.
_fm_composer_leftbar_plain_content() {  # <raw-row> -> plain content on stdout
  local plain
  plain=$(_fm_composer_row_content "$1" 0)
  case "$plain" in
    '┃'*) plain=${plain#┃} ;;
  esac
  fm_composer_normalize_trim_var plain
  printf '%s' "$plain"
}

_fm_composer_classify_leftbar() {  # <screen> <styled> <first-row> <last-row>
  local screen=$1 styled=$2 first=$3 last=$4
  local row raw content pending_seen=0 footer_re leading_blank=1 placeholder_position=0 cwd_start
  footer_re=${FM_COMPOSER_LEFTBAR_FOOTER_RE:-$FM_COMPOSER_LEFTBAR_FOOTER_RE_DEFAULT}
  cwd_start=$(_fm_composer_leftbar_cwd_start "$screen" "$first" "$last") || cwd_start=-1
  row=$first
  while [ "$row" -le "$last" ]; do
    if [ "$cwd_start" -ge 0 ] && [ "$row" -ge "$cwd_start" ]; then
      row=$((row + 1)); continue
    fi
    raw=$(_fm_composer_screen_row "$row" "$screen")
    content=$(_fm_composer_row_content "$raw" "$styled")
    case "$content" in
      '┃'*) content=${content#┃} ;;
    esac
    fm_composer_normalize_trim_var content
    if [ -z "$content" ]; then row=$((row + 1)); continue; fi
    if [ "$leading_blank" = 1 ] && [ "$row" -gt "$first" ]; then
      placeholder_position=1
    else
      placeholder_position=0
    fi
    leading_blank=0
    if [ "$placeholder_position" = 1 ] \
       && fm_composer_idle_matches "$content" "${FM_COMPOSER_IDLE_RE:-$FM_COMPOSER_IDLE_RE_DEFAULT}" insensitive; then
      row=$((row + 1)); continue
    fi
    if [ "$row" -eq "$last" ] \
       && _fm_composer_row_is_leftbar_footer "$content" \
              "$(_fm_composer_leftbar_plain_content "$raw")" "$footer_re"; then
      row=$((row + 1)); continue
    fi
    pending_seen=1
    row=$((row + 1))
  done
  if [ "$pending_seen" = 1 ]; then
    if [ "$styled" = 1 ]; then printf 'pending'; else printf 'unknown'; fi
  else
    printf 'empty'
  fi
}

_fm_composer_leftbar_floor_row() {  # <trimmed-row>
  local row=$1 blocks
  case "$row" in
    '╹▀'*) blocks=${row#╹} ;;
    *) return 1 ;;
  esac
  [ -z "${blocks//▀/}" ]
}

# _fm_composer_row_is_composer_furniture: 0 when <trimmed-row> is DEMONSTRABLY
# a harness's own furniture drawn below its composer, given <proof-glyph> - the
# agent glyph that proved the envelope above it. Exactly four things qualify,
# every one of them already owned elsewhere in this file:
#   - omp's status row and braille-only animation rows, the two furniture rows
#     that already bound a bare composer's wrap region;
#   - claude's permission-mode hint row (FM_COMPOSER_MODE_HINT_RE_DEFAULT);
#   - a row leading with an agent glyph OTHER than the one that proved the
#     envelope. One pane runs one harness, so a foreign prompt glyph is never
#     that harness's second composer - this is the `→` statusLine that started
#     the whole task, `→` being Cursor's glyph on a claude pane.
# Everything else - unclaimed activity (`Working on request...`), and above all
# a row leading with the SAME glyph the envelope was proven by (`❯ my typed
# draft`, which is a live composer) - is NOT furniture, so the envelope above
# it stays stale and the verdict stays a refusal.
_fm_composer_row_is_composer_furniture() {  # <trimmed-row> <proof-glyph>
  local row=$1 proof=$2 glyph=''
  [ -n "$row" ] || return 1
  _fm_composer_row_is_omp_status "$row" && return 0
  _fm_composer_row_is_braille_furniture "$row" && return 0
  fm_composer_idle_matches "$row" \
    "${FM_COMPOSER_MODE_HINT_RE:-$FM_COMPOSER_MODE_HINT_RE_DEFAULT}" sensitive && return 0
  fm_composer_leading_agent_glyph_var glyph "$row" || return 1
  [ -n "$proof" ] && [ "$glyph" != "$proof" ]
}

# _fm_composer_locate_footer_zone: THE composer footer zone of <plain> (see THE
# COMPOSER FOOTER ZONE in this file's header). Records the bottom-most
# glyph-PROVEN envelope in FM_COMPOSER_FOOTER_AFTER (its closing row, including
# the opencode left bar's half-block floor), FM_COMPOSER_FOOTER_GLYPH (the
# proving row) and FM_COMPOSER_FOOTER_LAST (the contiguous non-blank run below
# the closing row). The proof itself is read from the row scan, which already
# recorded it on its single pass.
#
# The zone is furniture only if EVERY row in it is: one non-furniture row makes
# the whole run unclaimed activity, the envelope above it stale, and this
# function return 1. That is the asymmetry this rule is held to - it may only
# ever move a verdict toward refusing, never toward `empty`, because `empty` is
# the one verdict that authorizes fm-send to type into the pane. Returns 1 too
# when no envelope is glyph-proven, when a blank row sits directly beneath it,
# or when the run holds no bare candidate at all (nothing to demote).
_fm_composer_locate_footer_zone() {  # <plain>
  local plain=$1 close next trimmed proof=''
  FM_COMPOSER_FOOTER_AFTER=-1
  FM_COMPOSER_FOOTER_GLYPH=-1
  FM_COMPOSER_FOOTER_LAST=-1
  if [ "$FM_COMPOSER_SCAN_BOX_BOTTOM" -gt "$FM_COMPOSER_FOOTER_AFTER" ] \
     && [ "$FM_COMPOSER_SCAN_BOX_GLYPH_ROW" -ge 0 ]; then
    FM_COMPOSER_FOOTER_AFTER=$FM_COMPOSER_SCAN_BOX_BOTTOM
    FM_COMPOSER_FOOTER_GLYPH=$FM_COMPOSER_SCAN_BOX_GLYPH_ROW
    proof=$FM_COMPOSER_SCAN_BOX_GLYPH
  fi
  if [ "$FM_COMPOSER_SCAN_LEFTBAR_END" -ge 0 ] \
     && [ "$FM_COMPOSER_SCAN_LEFTBAR_GLYPH_ROW" -ge 0 ]; then
    close=$FM_COMPOSER_SCAN_LEFTBAR_END
    next=$((close + 1))
    trimmed=$(_fm_composer_screen_row "$next" "$plain")
    fm_composer_normalize_trim_var trimmed
    if _fm_composer_leftbar_floor_row "$trimmed"; then close=$next; fi
    if [ "$close" -gt "$FM_COMPOSER_FOOTER_AFTER" ]; then
      FM_COMPOSER_FOOTER_AFTER=$close
      FM_COMPOSER_FOOTER_GLYPH=$FM_COMPOSER_SCAN_LEFTBAR_GLYPH_ROW
      proof=$FM_COMPOSER_SCAN_LEFTBAR_GLYPH
    fi
  fi
  if [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 1 ] \
     && [ "$FM_COMPOSER_SCAN_PI_CLOSE" -gt "$FM_COMPOSER_FOOTER_AFTER" ] \
     && [ "$FM_COMPOSER_SCAN_PI_GLYPH_ROW" -ge 0 ]; then
    FM_COMPOSER_FOOTER_AFTER=$FM_COMPOSER_SCAN_PI_CLOSE
    FM_COMPOSER_FOOTER_GLYPH=$FM_COMPOSER_SCAN_PI_GLYPH_ROW
    proof=$FM_COMPOSER_SCAN_PI_GLYPH
  fi
  [ "$FM_COMPOSER_FOOTER_AFTER" -ge 0 ] || return 1
  # Nothing below the envelope can be demoted unless a bare candidate sits
  # there, so settle that from the scan's own record before walking any rows.
  [ "$FM_COMPOSER_SCAN_BARE_ROW" -gt "$FM_COMPOSER_FOOTER_AFTER" ] || return 1
  FM_COMPOSER_FOOTER_LAST=$FM_COMPOSER_FOOTER_AFTER
  next=$((FM_COMPOSER_FOOTER_AFTER + 1))
  while :; do
    trimmed=$(_fm_composer_screen_row "$next" "$plain")
    fm_composer_normalize_trim_var trimmed
    [ -n "$trimmed" ] || break
    _fm_composer_row_is_composer_furniture "$trimmed" "$proof" || return 1
    FM_COMPOSER_FOOTER_LAST=$next
    next=$((next + 1))
  done
  [ "$FM_COMPOSER_SCAN_BARE_ROW" -gt "$FM_COMPOSER_FOOTER_AFTER" ] \
    && [ "$FM_COMPOSER_SCAN_BARE_ROW" -le "$FM_COMPOSER_FOOTER_LAST" ]
}

# _fm_composer_bare_is_popup_selection: 0 when bare agent-glyph <row> is the
# selected row of a slash-command suggestion popup, not a composer of its own.
# Claude Code 2.1.291 marks the selected suggestion with the same `❯` its
# composer uses (`  ❯ /exit    Exit the CLI`, where 2.1.289 drew it unmarked),
# so that row became the bottom-most bare candidate and the whole popup was
# read as the typed text. It runs after _fm_composer_locate_footer_zone, whose
# FM_COMPOSER_FOOTER_AFTER and FM_COMPOSER_FOOTER_GLYPH name the envelope the
# popup sits under. Every condition must hold, so that the demotion can only
# swap one non-empty read for another and never move a verdict toward `empty`:
#   - the row lies below the closing row of a glyph-proven envelope;
#   - that envelope's own glyph row leads with its agent glyph on <plain-screen>,
#     the borderless row the caller falls back to;
#   - that glyph row holds typed text opening with `/`, the only input that
#     opens the popup, so the envelope it falls back to is non-empty. It is read
#     from <screen> through _fm_composer_row_content, the same ghost-stripped
#     view the verdict and the extractor read;
#   - the row opens `/` (or `…`, a name truncated to its column) and carries a
#     gap of two or more spaces before its description. A numbered-choice
#     dialog row (`❯ 1. Yes`) has neither, and stays a bare candidate.
_fm_composer_bare_is_popup_selection() {  # <plain-screen> <screen> <styled> <row>
  local plain=$1 screen=$2 styled=$3 row=$4 trimmed glyph='' rest
  [ "$row" -ge 0 ] && [ "$FM_COMPOSER_FOOTER_GLYPH" -ge 0 ] \
    && [ "$row" -gt "$FM_COMPOSER_FOOTER_AFTER" ] || return 1
  trimmed=$(_fm_composer_screen_row "$FM_COMPOSER_FOOTER_GLYPH" "$plain")
  fm_composer_normalize_trim_var trimmed
  fm_composer_leading_agent_glyph_var glyph "$trimmed" || return 1
  rest=$(_fm_composer_screen_row "$FM_COMPOSER_FOOTER_GLYPH" "$screen")
  rest=$(_fm_composer_row_content "$rest" "$styled")
  rest=${rest#"$glyph"}
  fm_composer_normalize_trim_var rest
  case "$rest" in /*) ;; *) return 1 ;; esac
  trimmed=$(_fm_composer_screen_row "$row" "$plain")
  fm_composer_normalize_trim_var trimmed
  fm_composer_leading_agent_glyph_var glyph "$trimmed" || return 1
  rest=${trimmed#*"$glyph"}
  fm_composer_normalize_trim_var rest
  [[ $rest =~ ^(/|…)[^[:space:]].*[[:space:]]{2,}[^[:space:]] ]]
}

# _fm_composer_bare_rule_sandwich: 0 when bare agent-glyph <row> sits in its
# own titled composer: a titled rule directly above it and the screen's only
# unmatched separator below it, which is that composer's closing rule. Input
# longer than the pane wraps, so the rows between the glyph row and the
# closing rule may be its wrap rows: contiguous, non-blank, edge-free, and no
# more than the FM_COMPOSER_PI_MAX_LINES bound a separator pair accepts.
#
# The cursorless staleness rule reads an unmatched separator BELOW a candidate
# as proof the candidate is scrollback. A titled top rule never opens the
# separator pair, so the composer's own closing rule becomes that unmatched
# separator and a genuinely idle composer read `unknown`. The titled rule
# directly above and an unbroken wrap region down to the rule keep the
# staleness rule intact everywhere else: a glyph stranded in scrollback has
# transcript rows, not its own rules, around it.
_fm_composer_bare_rule_sandwich() {  # <plain-screen> <row>
  local plain=$1 row=$2 above below close next max
  [ "$row" -ge 1 ] || return 1
  close=$FM_COMPOSER_SCAN_PI_LAST_SEPARATOR
  max=$FM_COMPOSER_PI_MAX_LINES
  case "$max" in ''|*[!0-9]*|0) max=8 ;; esac
  [ "$close" -gt "$row" ] && [ "$((close - row))" -le "$max" ] || return 1
  next=$((row + 1))
  while [ "$next" -lt "$close" ]; do
    below=$(_fm_composer_screen_row "$next" "$plain")
    fm_composer_normalize_trim_var below
    [ -n "$below" ] || return 1
    fm_composer_row_has_edge "$below" && return 1
    next=$((next + 1))
  done
  below=$(_fm_composer_screen_row "$close" "$plain")
  fm_composer_normalize_trim_var below
  _fm_composer_pi_separator_row "$below" || return 1
  above=$(_fm_composer_screen_row "$((row - 1))" "$plain")
  fm_composer_normalize_trim_var above
  _fm_composer_titled_rule_row "$above" "${below//─/ }"
}

_fm_composer_select_cursorless() {  # <plain-screen> <screen> <styled>
  local plain=$1 screen=$2 styled=$3 generic=-1 next boundary raw trimmed glyph bare footer=0
  FM_COMPOSER_SELECTED_KIND=
  FM_COMPOSER_SELECTED_FIRST=-1
  FM_COMPOSER_SELECTED_LAST=-1
  FM_COMPOSER_SELECTED_AMBIG=0
  if _fm_composer_locate_footer_zone "$plain"; then footer=1; fi
  if [ "$FM_COMPOSER_SCAN_BOX_BOTTOM" -ge 0 ]; then
    generic=$FM_COMPOSER_SCAN_BOX_BOTTOM
    FM_COMPOSER_SELECTED_KIND=box
    FM_COMPOSER_SELECTED_FIRST=$((FM_COMPOSER_SCAN_BOX_TOP + 1))
    FM_COMPOSER_SELECTED_LAST=$((FM_COMPOSER_SCAN_BOX_BOTTOM - 1))
    FM_COMPOSER_SELECTED_AMBIG=$FM_COMPOSER_SCAN_BOX_AMBIG
  fi
  # A bare candidate standing in a proven envelope's footer zone is that
  # harness's own furniture, never a composer. The envelope it sits under is
  # what the screen actually shows, so when that envelope's proving glyph row
  # is itself borderless, the bare candidate moves UP to it; otherwise the
  # envelope (box, left bar) stays selected on its own. The selected row of the
  # slash-command popup under that envelope is demoted the same way.
  bare=$FM_COMPOSER_SCAN_BARE_ROW
  if [ "$footer" = 1 ] || _fm_composer_bare_is_popup_selection "$plain" "$screen" "$styled" "$bare"; then
    trimmed=$(_fm_composer_screen_row "$FM_COMPOSER_FOOTER_GLYPH" "$plain")
    fm_composer_normalize_trim_var trimmed
    if fm_composer_leading_agent_glyph_var glyph "$trimmed"; then
      bare=$FM_COMPOSER_FOOTER_GLYPH
    else
      bare=-1
    fi
  fi
  if [ "$bare" -gt "$generic" ]; then
    generic=$bare
    FM_COMPOSER_SELECTED_KIND=bare
    FM_COMPOSER_SELECTED_FIRST=$bare
    FM_COMPOSER_SELECTED_LAST=$bare
  fi
  if [ "$FM_COMPOSER_SCAN_LEFTBAR_END" -gt "$generic" ]; then
    generic=$FM_COMPOSER_SCAN_LEFTBAR_END
    FM_COMPOSER_SELECTED_KIND=leftbar
    FM_COMPOSER_SELECTED_FIRST=$FM_COMPOSER_SCAN_LEFTBAR_START
    FM_COMPOSER_SELECTED_LAST=$FM_COMPOSER_SCAN_LEFTBAR_END
  fi
  if [ "$FM_COMPOSER_SCAN_INCOMPLETE_BOX_FROM" -gt "$generic" ]; then
    FM_COMPOSER_SELECTED_KIND=
    return 1
  fi
  if [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 1 ] \
     && [ "$FM_COMPOSER_SCAN_PI_CLOSE" -gt "$generic" ] \
     && [ "$generic" -lt "$FM_COMPOSER_SCAN_PI_OPEN" ]; then
    generic=$FM_COMPOSER_SCAN_PI_CLOSE
    FM_COMPOSER_SELECTED_KIND=pi
    FM_COMPOSER_SELECTED_FIRST=$((FM_COMPOSER_SCAN_PI_OPEN + 1))
    FM_COMPOSER_SELECTED_LAST=$((FM_COMPOSER_SCAN_PI_CLOSE - 1))
  fi
  if [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 0 ] \
     && [ "$FM_COMPOSER_SCAN_PI_LAST_SEPARATOR" -gt "$generic" ]; then
    # Spare only a bare glyph inside its own titled composer rules; see
    # _fm_composer_bare_rule_sandwich for why that shape is not scrollback.
    if ! { [ "$FM_COMPOSER_SELECTED_KIND" = bare ] \
           && [ "$generic" = "$FM_COMPOSER_SCAN_BARE_ROW" ] \
           && _fm_composer_bare_rule_sandwich "$plain" "$FM_COMPOSER_SCAN_BARE_ROW"; }; then
      FM_COMPOSER_SELECTED_KIND=
      return 1
    fi
  fi
  if [ "$FM_COMPOSER_SCAN_SHELL_ROW" -gt "$generic" ]; then
    FM_COMPOSER_SELECTED_KIND=
    return 1
  fi
  if [ "$FM_COMPOSER_SELECTED_KIND" = bare ]; then
    next=$((FM_COMPOSER_SELECTED_LAST + 1))
    # In the kiro scope a hinted idle placeholder is the whole composer, so the
    # row below it (kiro's `/copy to clipboard` footer) is never wrapped input.
    if fm_composer_kiro_scope; then
      trimmed=$(_fm_composer_screen_row "$FM_COMPOSER_SELECTED_FIRST" "$plain")
      fm_composer_normalize_trim_var trimmed
      if fm_composer_leading_agent_glyph_var glyph "$trimmed"; then
        trimmed=${trimmed#*"$glyph"}
        fm_composer_normalize_trim_var trimmed
        fm_composer_idle_matches "$trimmed" "$FM_COMPOSER_HINTED_IDLE_RE_DEFAULT" sensitive \
          && next=-1
      fi
    fi
    while [ "$next" -ge 0 ]; do
      raw=$(_fm_composer_screen_row "$next" "$plain")
      trimmed=$raw
      fm_composer_normalize_trim_var trimmed
      [ -n "$trimmed" ] || break
      fm_composer_row_has_edge "$trimmed" && break
      _fm_composer_row_is_omp_status "$trimmed" && break
      _fm_composer_codex_footer_run "$plain" "$next" && break
      _fm_composer_row_is_braille_furniture "$trimmed" && break
      FM_COMPOSER_SELECTED_LAST=$next
      next=$((next + 1))
    done
  fi
  if [ "$FM_COMPOSER_SELECTED_KIND" = box ] \
     || [ "$FM_COMPOSER_SELECTED_KIND" = leftbar ]; then
    boundary=$FM_COMPOSER_SELECTED_LAST
    if [ "$FM_COMPOSER_SELECTED_KIND" = box ]; then
      boundary=$FM_COMPOSER_SCAN_BOX_BOTTOM
    else
      next=$((boundary + 1))
      raw=$(_fm_composer_screen_row "$next" "$plain")
      trimmed=$raw
      fm_composer_normalize_trim_var trimmed
      if _fm_composer_leftbar_floor_row "$trimmed"; then
        boundary=$next
      fi
    fi
    # The same footer zone, read from the other side: rows this envelope's own
    # glyph proved to be its furniture are not the lower live shape that makes
    # the envelope stale, so the staleness probe resumes past them.
    next=$((boundary + 1))
    if [ "$footer" = 1 ] && [ "$FM_COMPOSER_FOOTER_AFTER" = "$boundary" ]; then
      next=$((FM_COMPOSER_FOOTER_LAST + 1))
    fi
    # Kimi 2.1.1 pins its status bar and context cell DIRECTLY below its
    # bordered composer - the same harness-owned footer the zone above owns
    # for glyph-proven envelopes, under a box whose shell-glyph content never
    # locates one. The walk skips only the whole declared pair; the first
    # unclaimed row keeps the rejection below.
    while _fm_composer_kimi_footer_pair_at "$plain" "$next"; do
      next=$((next + 2))
    done
    raw=$(_fm_composer_screen_row "$next" "$plain")
    trimmed=$raw
    fm_composer_normalize_trim_var trimmed
    # Only the single hint row immediately below the selected box is furniture.
    # The probe resumes on the row after it.
    if [ "$FM_COMPOSER_SELECTED_KIND" = box ] && [ "$next" = "$((boundary + 1))" ] \
       && fm_composer_idle_matches "$trimmed" "$FM_COMPOSER_GROK_HINT_RE_DEFAULT" sensitive; then
      next=$((next + 1))
      raw=$(_fm_composer_screen_row "$next" "$plain")
      trimmed=$raw
      fm_composer_normalize_trim_var trimmed
    fi
    if [ -n "$trimmed" ] && ! fm_composer_row_has_edge "$trimmed"; then
      FM_COMPOSER_SELECTED_KIND=
      return 1
    fi
  fi
  [ -n "$FM_COMPOSER_SELECTED_KIND" ]
}

fm_composer_extract_selected_content() {  # <caps> <screen>
  local caps=$1 screen=$2 styled=0 kv plain row raw content glyph joined='' footer_re prompt_row=-1
  local leading_blank=1 placeholder_position=0 prompt_is_shell=0 cwd_start muse_row='' muse_body=''
  footer_re=${FM_COMPOSER_LEFTBAR_FOOTER_RE:-$FM_COMPOSER_LEFTBAR_FOOTER_RE_DEFAULT}
  while IFS= read -r kv; do
    [ "$kv" = styled=1 ] && styled=1
  done <<EOF
$caps
EOF
  if [ -n "${FM_COMPOSER_PRELOADED_PLAIN_FILE:-}" ] \
    && [ -f "$FM_COMPOSER_PRELOADED_PLAIN_FILE" ] && [ ! -L "$FM_COMPOSER_PRELOADED_PLAIN_FILE" ] && [ -r "$FM_COMPOSER_PRELOADED_PLAIN_FILE" ]; then
    plain=$(<"$FM_COMPOSER_PRELOADED_PLAIN_FILE")
  else
    plain=$(printf '%s\n' "$screen" | fm_composer_strip_ansi)
  fi
  _fm_composer_scan_screen "$plain" '' 1
  # Muse's container is not selected by the generic cursorless rules
  # (its top rule is titled, so the separator pair never closes over
  # it); its content is the prompt-row body, with a catalogue suggestion
  # extracting as no content at all.
  if _fm_composer_muse_prompt_row "$plain"; then
    muse_row=$FM_COMPOSER_MUSE_PROMPT_ROW
    muse_body=$(_fm_composer_muse_body "$screen" "$muse_row")
    if [ -n "$muse_body" ] && ! _fm_composer_muse_suggestion_matches "$muse_body"; then
      printf '%s' "${muse_body//$'\n'/ }"
    fi
    return 0
  fi
  _fm_composer_select_cursorless "$plain" "$screen" "$styled" || return 1
  row=$FM_COMPOSER_SELECTED_FIRST
  cwd_start=-1
  if [ "$FM_COMPOSER_SELECTED_KIND" = leftbar ]; then
    cwd_start=$(_fm_composer_leftbar_cwd_start "$screen" \
      "$FM_COMPOSER_SELECTED_FIRST" "$FM_COMPOSER_SELECTED_LAST") || cwd_start=-1
  fi
  while [ "$row" -le "$FM_COMPOSER_SELECTED_LAST" ]; do
    raw=$(_fm_composer_screen_row "$row" "$screen")
    content=$(_fm_composer_row_content "$raw" "$styled")
    placeholder_position=0
    case "$FM_COMPOSER_SELECTED_KIND" in
      bare)
        if [ "$row" -eq "$FM_COMPOSER_SELECTED_FIRST" ] \
           && fm_composer_leading_agent_glyph_var glyph "$content"; then
          content=${content#*"$glyph"}
        fi
        ;;
      leftbar)
        case "$content" in '┃'*) content=${content#┃} ;; esac
        fm_composer_normalize_trim_var content
        if [ -z "$content" ]; then
          :
        elif [ "$leading_blank" = 1 ] && [ "$row" -gt "$FM_COMPOSER_SELECTED_FIRST" ]; then
          placeholder_position=1
          leading_blank=0
        else
          leading_blank=0
        fi
        ;;
      box)
        if [ "$prompt_row" -lt 0 ] \
           && fm_composer_leading_prompt_glyph_var glyph "$content"; then
          prompt_row=$row
          placeholder_position=1
          if _fm_composer_is_prompt_glyph "$glyph" "$FM_COMPOSER_SHELL_PROMPT_GLYPHS"; then
            prompt_is_shell=1
          fi
          content=${content#*"$glyph"}
        elif [ "$prompt_row" -lt 0 ]; then
          placeholder_position=1
        fi
        ;;
    esac
    fm_composer_normalize_spaces_var content
    fm_composer_normalize_trim_var content
    # A styled agent-glyph placeholder disappears above when ghost stripping
    # proves it is furniture. If the same placeholder-looking bytes survive
    # styling, they are real user input and must remain in the extracted content
    # (the zellij paste proof depends on observing exactly what was typed).
    # OpenCode's left-bar hint and legacy shell-glyph boxed placeholders have no
    # such styling proof, so their structurally fixed positions remain the two
    # idle-regex exceptions here.
    if [ "$cwd_start" -ge 0 ] && [ "$row" -ge "$cwd_start" ]; then
      row=$((row + 1))
      continue
    fi
    if [ -z "$content" ] \
       || { { [ "$FM_COMPOSER_SELECTED_KIND" = leftbar ] \
              || { [ "$FM_COMPOSER_SELECTED_KIND" = box ] && [ "$prompt_is_shell" = 1 ]; }; } \
            && [ "$placeholder_position" = 1 ] \
            && fm_composer_idle_matches "$content" "${FM_COMPOSER_IDLE_RE:-$FM_COMPOSER_IDLE_RE_DEFAULT}" insensitive; } \
       || { [ "$FM_COMPOSER_SELECTED_KIND" = leftbar ] \
            && [ "$row" -eq "$FM_COMPOSER_SELECTED_LAST" ] \
            && _fm_composer_row_is_leftbar_footer "$content" \
                   "$(_fm_composer_leftbar_plain_content "$raw")" "$footer_re"; }; then
      row=$((row + 1))
      continue
    fi
    joined="${joined}${joined:+ }$content"
    row=$((row + 1))
  done
  printf '%s\n' "$joined" | LC_ALL=C awk '{$1=$1; printf "%s", $0}'
}

# fm_composer_blocking_dialog: name a screen whose next Enter would answer it.
# Prints the name and returns 0 only for the recorded structure of a known dialog:
# the heading on its own line, then its choice rows, with the recorded footer
# as the last non-blank row. A heading buried in a sentence, or prose after the footer,
# is not that dialog.
# The strings alone are not enough, because a diff, a note, or a test fixture
# on the pane can quote all of them above a normal composer. A miss returns 1
# and prints nothing.
# A terminal yes/no confirmation is named too (fm_composer_yes_no_prompt): it
# has no heading to prove, so its last row alone is the structure.
# Recorded 2026-10-05 on Claude Code 2.1.289: /exit while a background shell
# is still running opens this picker, and its selected row is Exit and stop tasks.
fm_composer_blocking_dialog() {  # <screen> -> dialog name
  local name
  fm_composer_blocking_dialog_into name "${1-}" || return 1
  printf '%s' "$name"
}

# fm_composer_blocking_dialog_into <out-var> <screen>: the same verdict and
# name, assigned rather than printed. Every recorded dialog below is matched in
# ONE awk pass over the ANSI-stripped screen, in the order listed; the verdict
# for the last screen read is kept, so the several per-poll readers of one
# capture share a single pass. Each recorded structure needs literal text that
# the stripped screen must hold (_fm_composer_dialog_text_present), so a screen
# holding none of it skips the pass; the pass itself is unchanged.
_FM_COMPOSER_DIALOG_MEMO_SCREEN=
_FM_COMPOSER_DIALOG_MEMO_NAME=
_FM_COMPOSER_DIALOG_MEMO_SET=0
fm_composer_blocking_dialog_into() {
  local __fcbd_out=$1 __fcbd_screen=${2-} __fcbd_name='' __fcbd_plain
  printf -v "$__fcbd_out" '%s' ''
  [ -n "$__fcbd_screen" ] || return 1
  if [ "$_FM_COMPOSER_DIALOG_MEMO_SET" = 1 ] && [ "$__fcbd_screen" = "$_FM_COMPOSER_DIALOG_MEMO_SCREEN" ]; then
    __fcbd_name=$_FM_COMPOSER_DIALOG_MEMO_NAME
  else
    case "$__fcbd_screen" in
      *$'\033'*) __fcbd_plain=$(printf '%s\n' "$__fcbd_screen" | fm_composer_strip_ansi) ;;
      *) __fcbd_plain=$__fcbd_screen ;;
    esac
    if _fm_composer_dialog_text_present "$__fcbd_plain"; then
      __fcbd_name=$(LC_ALL=C awk "$_FM_COMPOSER_YES_NO_AWK$_FM_COMPOSER_DIALOG_AWK" <<< "$__fcbd_plain")
    fi
    _FM_COMPOSER_DIALOG_MEMO_SCREEN=$__fcbd_screen
    _FM_COMPOSER_DIALOG_MEMO_NAME=$__fcbd_name
    _FM_COMPOSER_DIALOG_MEMO_SET=1
  fi
  [ -n "$__fcbd_name" ] || return 1
  printf -v "$__fcbd_out" '%s' "$__fcbd_name"
}

# 0 when the ANSI-stripped <screen> holds literal text that some recorded
# dialog below requires: a dialog heading or first option, or the yes/no row,
# which lowercased holds `y/n`, `s/n` (yes/no), or `for yes`.
_fm_composer_dialog_text_present() {  # <screen>
  case "$1" in
    *'Background work is running'*|*'You hit your weekly limit.'*) return 0 ;;
    *'Sign in with ChatGPT'*|*'Background server has incompatible feature settings'*) return 0 ;;
    *[yYsS]/[nN]*|*[Ff][Oo][Rr]' '[Yy][Ee][Ss]*) return 0 ;;
  esac
  return 1
}

# The recorded dialogs, one state set each, read in a single pass:
# Recorded 2026-10-05 on Claude Code 2.1.289: /exit while a background shell
# is still running opens this picker, and its selected row is Exit and stop tasks.
# Recorded 2026-10-19 on Grok 4.7 over Herdr: a prompt sent at 0% weekly
# quota opens this left-barred choice, whose first row is Buy more credits.
# Recorded 2026-11-25 on Codex CLI 0.172.0 with an empty Codex home: the
# first-run picker, whose Enter starts a ChatGPT sign-in. Its heading
# wording has changed between releases, so the first option and the footer
# are the proof; the cursor may sit on any numbered row.
# Recorded 2026-11-25 on Codex CLI 0.172.0: a session launched with a
# feature flag the shared background server does not run with, such as
# --disable hooks, opens this picker. It has no footer, so its third option
# is the last row. Enter answers it, and its second option restarts a server
# that other Codex clients share.
# A terminal yes/no confirmation is last (fm_composer_yes_no_prompt).
# shellcheck disable=SC2016 # An awk program: awk expands its own fields.
_FM_COMPOSER_DIALOG_AWK='
  /^[ \t]*Background work is running[ \t\r]*$/ { c_heading = 1 }
  c_heading && /^[ \t]*❯ 1\. Exit and stop tasks[ \t\r]*$/ { c_selected = 1 }

  /^[ \t]*┃[ \t]+You hit your weekly limit\.[ \t\r]*$/ { g_heading = 1 }
  g_heading && /^[ \t]*┃[ \t]+1 \(○\) Buy more credits([ \t]|$)/ { g_selected = 1 }
  g_selected && /^[ \t]*┃[ \t]+2 \(○\) Try Again([ \t]|$)/ { g_retry = 1 }

  /^[ \t]*((>|›)[ \t]+)?1\. Sign in with ChatGPT[ \t\r]*$/ { s_first = 1; s_more = 0; s_cursor = 0 }
  s_first && /^[ \t]*((>|›)[ \t]+)?[2-9]\. [^ \t]/ { s_more = 1 }
  s_first && /^[ \t]*(>|›)[ \t]+[1-9]\. / { s_cursor++ }

  /^[ \t]*Background server has incompatible feature settings[ \t\r]*$/ { b_heading = 1; b_step = 0; b_cursor = 0 }
  b_heading && b_step == 0 && /^[ \t]*((>|›)[ \t]+)?1\. Run without daemon this time[ \t\r]*$/ { b_step = 1 }
  b_heading && b_step == 1 && /^[ \t]*((>|›)[ \t]+)?2\. Restart with these settings( \(recommended\))?[ \t\r]*$/ { b_step = 2 }
  b_heading && b_step == 2 && /^[ \t]*((>|›)[ \t]+)?3\. Cancel[ \t\r]*$/ { b_step = 3 }
  b_heading && /^[ \t]*(>|›)[ \t]+[1-3]\. / { b_cursor++ }

  /[^ \t\r]/ { last = $0 }
  END {
    if (c_selected && last ~ /^[ \t]*Enter to confirm · Esc to cancel[ \t\r]*$/) { printf "%s", "Claude background-task exit picker"; exit 0 }
    if (g_retry && last ~ /^[ \t]*Tab:next answer[ \t]+│[ \t]+Esc:scrollback[ \t]+│[ \t]+Shift\+x:dismiss([ \t]+│[ \t]+Ctrl\+e:expand thinking)?[ \t\r]*$/) { printf "%s", "Grok weekly-limit choice"; exit 0 }
    if (s_first && s_more && s_cursor == 1 && last ~ /^[ \t]*Press [Ee]nter to continue[ \t\r]*$/) { printf "%s", "Codex sign-in picker"; exit 0 }
    if (b_step == 3 && b_cursor == 1 && last ~ /^[ \t]*((>|›)[ \t]+)?3\. Cancel[ \t\r]*$/) { printf "%s", "Codex background-server settings picker"; exit 0 }
    if (fm_yes_no_row(last)) { printf "%s", "yes-no confirmation prompt"; exit 0 }
    exit 1
  }'

# fm_composer_yes_no_prompt: 0 when the last non-blank row of the screen ends
# in a terminal yes/no confirmation: [y/N], (y/n), [yes/no], (yes/no) in any
# letter case, ssh's (yes/no/[fingerprint]), or the single-key
# `Press y|Y for Yes, any other key for No`, each with an optional `?` or `:`
# after it. A harness draws its footer or composer as the last row, so only a
# pane that a plain command line holds can match. Any typed line answers such
# a prompt, and a single-key prompt takes the first character.
# This function is the one owner of that row (the awk function below, which
# the blocking-dialog pass also calls); bin/fm-hung-ladder.sh and
# bin/fm-permission-prompt.sh read it from here.
_FM_COMPOSER_YES_NO_AWK='
  function fm_yes_no_row(last,    row) {
    sub(/[ \t\r]+$/, "", last)
    row = tolower(last)
    if (row ~ /(\[|\()(y|yes)\/(n|no)(\/\[fingerprint\])?(\]|\))[ \t]*[?:]?$/) return 1
    if (row ~ /press y\|y for yes, any other key for no[ \t]*[?:]?$/) return 1
    return 0
  }'
fm_composer_yes_no_prompt() {  # <screen>
  [ -n "${1-}" ] || return 1
  printf '%s\n' "$1" | fm_composer_strip_ansi | LC_ALL=C awk "$_FM_COMPOSER_YES_NO_AWK"'
    /[^ \t\r]/ { last = $0 }
    END { exit !fm_yes_no_row(last) }'
}

# A command substitution drops a shell variable, and every composer read runs
# inside one. The name is therefore written to FM_COMPOSER_DIALOG_SINK when
# that path is set. The classifier verdict is unchanged. When the sink is
# unset the name would be discarded, so the match is skipped.
fm_composer_note_blocking_dialog() {  # <screen>
  local name=
  [ -n "${FM_COMPOSER_DIALOG_SINK:-}" ] || return 1
  if name=$(fm_composer_blocking_dialog "$1"); then
    printf '%s' "$name" > "$FM_COMPOSER_DIALOG_SINK" || return 1
    return 0
  fi
  : > "$FM_COMPOSER_DIALOG_SINK" || return 1
  return 1
}

# fm_composer_blocking_dialog_noted: print the name the latest classify wrote
# to the sink. Returns 1 when the sink is unset or empty.
fm_composer_blocking_dialog_noted() {
  [ -n "${FM_COMPOSER_DIALOG_SINK:-}" ] || return 1
  [ -s "$FM_COMPOSER_DIALOG_SINK" ] || return 1
  cat "$FM_COMPOSER_DIALOG_SINK"
}

# Empty the sink, creating it when the caller has not. Sets
# FM_COMPOSER_DIALOG_OWNED=1 only for a sink this call created, so a caller
# that shares the path can still read the name after the release.
fm_composer_dialog_sink_prepare() {
  FM_COMPOSER_DIALOG_OWNED=0
  if [ -z "${FM_COMPOSER_DIALOG_SINK:-}" ]; then
    FM_COMPOSER_DIALOG_SINK=$(mktemp "${TMPDIR:-/tmp}/fm-composer-dialog.XXXXXX") || return 1
    FM_COMPOSER_DIALOG_OWNED=1
    return 0
  fi
  : > "$FM_COMPOSER_DIALOG_SINK"
}

fm_composer_dialog_sink_release() {
  if [ "${FM_COMPOSER_DIALOG_OWNED:-}" = 1 ]; then
    rm -f "$FM_COMPOSER_DIALOG_SINK"
    FM_COMPOSER_DIALOG_SINK=
    FM_COMPOSER_DIALOG_OWNED=0
  fi
}

# Hermes TUI 0.21.7: profile-prefixed ❯ prompt immediately below the status
# rule; placeholder text is dim, while typed drafts are bright. Identity is
# required, and dialogs, wrapped drafts, non-ready status and unstyled reads
# remain unproven. The hook record, never this row, owns semantic busy state.
_fm_composer_hermes_state() {  # <screen> <styled>
  local screen=$1 styled=$2 stripped
  [ "$styled" = 1 ] || { printf 'unknown'; return; }
  # The busy hint uses xterm orange 178, above the shared dim threshold.
  # Strip only the captured native synthetic cursor chip plus that exact hint;
  # the same words typed in the normal bright input color remain a draft.
  local esc=$'\033' hint
  hint="${esc}[38;5;231m${esc}[48;5;178mC${esc}[38;5;178m${esc}[49mtrl+C to interrupt…${esc}[39m"
  screen=${screen//"$hint"/}
  stripped=$(printf '%s\n' "$screen" | fm_composer_strip_ghost | fm_composer_strip_ansi)
  printf '%s\n' "$stripped" | awk '
    { rows[NR]=$0 }
    END {
      last=NR; while (last>0 && rows[last] ~ /^[[:space:]]*$/) last--
      # Never interpret a palette or arbitrary output as the composer.
      if (last<2 || rows[last] !~ /^[[:space:]]*([a-z0-9][a-z0-9_-]*[[:space:]]+)?❯/) { print "unknown"; exit }
      if (rows[last-1] !~ /^[[:space:]]*─[[:space:]]+.*│.*│/) { print "unknown"; exit }
      text=rows[last]; sub(/^[[:space:]]*([a-z0-9][a-z0-9_-]*[[:space:]]+)?❯[[:space:]]*/, "", text)
      if (text ~ /^[[:space:]]*$/) print "empty"; else print "pending"
    }'
}

fm_composer_classify_screen() {  # <caps> <screen> [cursor_row] [identity]
  local caps=$1 screen=$2 cy=${3:-} identity=${4:-}
  local styled=0 cursor=0 has_identity=0 cortex_proven=0 cortex_ask=0 kv plain muse_row='' muse_last=''
  # Note the dialog before any early return so a pending picker is still named.
  fm_composer_note_blocking_dialog "$screen" || true
  while IFS= read -r kv; do
    case "$kv" in
      styled=1) styled=1 ;;
      cursor=1) cursor=1 ;;
      identity=1) has_identity=1 ;;
      cortex=1) cortex_proven=1 ;;
      cortex=ask) cortex_ask=1 ;;
    esac
  done <<EOF
$caps
EOF
  # A Command Code identity (`commandcode` from the tmux probe, `cmd` from
  # Herdr's native agent detection) reads this one screen with Command Code's
  # placeholder ceiling; see fm_composer_strip_ghost.
  if [ "$has_identity" = 1 ]; then
    case "${identity%%$'\t'*}" in
      commandcode|cmd)
        local FM_COMPOSER_GHOST_LUMA_MAX=160
        ;;
      cortex) cortex_proven=1 ;;
    esac
  fi
  [ "$cursor" = 1 ] || cy=''
  if [ -n "$cy" ]; then
    case "$cy" in *[!0-9]*) printf 'unknown'; return 0 ;; esac
  fi
  if [ "$has_identity" = 1 ] && [ "${identity%%$'\t'*}" = hermes ]; then
    _fm_composer_hermes_state "$screen" "$styled"
    return
  fi
  if [ -n "${FM_COMPOSER_PRELOADED_PLAIN_FILE:-}" ] \
    && [ -f "$FM_COMPOSER_PRELOADED_PLAIN_FILE" ] && [ ! -L "$FM_COMPOSER_PRELOADED_PLAIN_FILE" ] && [ -r "$FM_COMPOSER_PRELOADED_PLAIN_FILE" ]; then
    plain=$(<"$FM_COMPOSER_PRELOADED_PLAIN_FILE")
  else
    plain=$(printf '%s\n' "$screen" | fm_composer_strip_ansi)
  fi
  local _FM_COMPOSER_PLAIN_SCREEN=$plain _FM_COMPOSER_GHOST_SCREEN='' _FM_COMPOSER_GHOST_LOADED=0
  if [ "$styled" = 1 ] && ! fm_composer_kiro_scope && [ "${FM_COMPOSER_GHOST_LUMA_MAX:-128}" = 128 ] \
    && [ -n "${FM_COMPOSER_PRELOADED_GHOST_FILE:-}" ] \
    && [ -f "$FM_COMPOSER_PRELOADED_GHOST_FILE" ] && [ ! -L "$FM_COMPOSER_PRELOADED_GHOST_FILE" ] && [ -r "$FM_COMPOSER_PRELOADED_GHOST_FILE" ]; then
    _FM_COMPOSER_GHOST_SCREEN=$(<"$FM_COMPOSER_PRELOADED_GHOST_FILE")
    _FM_COMPOSER_GHOST_LOADED=1
  fi
  _fm_composer_scan_screen "$plain" "$cy" '' "$cortex_proven"
  # The lazy Cortex identity pass: only a caller that asked for it
  # (cortex=ask), has not yet supplied an identity, and sees a titled rounded
  # glyph box as its selected shape needs the probe; every other read keeps
  # its verdict without one.
  if [ "$cortex_ask" = 1 ] && [ "$has_identity" = 1 ] && [ -z "$identity" ] \
     && [ "$FM_COMPOSER_SCAN_CORTEX_CANDIDATE" = 1 ]; then
    printf 'need-identity'
    return 0
  fi
  # Muse's container (see the shape catalogue): its suggestion has no
  # styling for the ghost stripper, so this one shape is decided here,
  # before the generic bare-row and separator-pair rules misread it.
  # In cursor mode the cursor must sit on the Muse prompt body (the
  # glyph row or a wrap row before the separator); a cursor elsewhere
  # (Muse's blank queue row while a turn runs) keeps the ordinary verdict.
  if _fm_composer_muse_prompt_row "$plain"; then
    muse_row=$FM_COMPOSER_MUSE_PROMPT_ROW
    muse_last=$FM_COMPOSER_MUSE_BODY_LAST
    if [ -z "$cy" ] || { [ "$cy" -ge "$muse_row" ] && [ "$cy" -le "$muse_last" ]; }; then
      _fm_composer_muse_verdict "$screen" "$styled" "$muse_row"
      return 0
    fi
  fi
  if [ -n "$cy" ]; then
    # Cursor mode (tmux): the shape CONTAINING the cursor is the composer.
    if [ "$FM_COMPOSER_SCAN_UNSAFE" = 1 ]; then
      printf 'unknown'; return 0
    fi
    if [ "$FM_COMPOSER_SCAN_BOX_TOP" -ge 0 ]; then
      _fm_composer_classify_rows "$screen" "$styled" "$FM_COMPOSER_SCAN_BOX_AMBIG" \
        "$((FM_COMPOSER_SCAN_BOX_TOP + 1))" "$((FM_COMPOSER_SCAN_BOX_BOTTOM - 1))"
      return 0
    fi
    if [ "$FM_COMPOSER_SCAN_LEFTBAR_START" -ge 0 ] \
       && [ "$cy" -ge "$FM_COMPOSER_SCAN_LEFTBAR_START" ] \
       && [ "$cy" -le "$FM_COMPOSER_SCAN_LEFTBAR_END" ]; then
      _fm_composer_classify_leftbar "$screen" "$styled" \
        "$FM_COMPOSER_SCAN_LEFTBAR_START" "$FM_COMPOSER_SCAN_LEFTBAR_END"
      return 0
    fi
    if [ "$FM_COMPOSER_SCAN_BARE_ROW" -ge 0 ] && [ "$cy" -eq "$FM_COMPOSER_SCAN_BARE_ROW" ]; then
      if [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 1 ] \
         && [ "$cy" -gt "$FM_COMPOSER_SCAN_PI_OPEN" ] \
         && [ "$cy" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; then
        _fm_composer_classify_bare_pi_overlap "$screen" "$styled" "$has_identity" "$identity" "$cy"
      else
        _fm_composer_classify_bare_row "$screen" "$styled" "$cy"
      fi
      return 0
    fi
    # A bare composer's WRAP region: long typed input wraps below the glyph
    # row, and the cursor lands on a continuation row that carries no glyph of
    # its own. When every row from the glyph row down to the cursor is
    # non-blank and non-structural, the cursor is inside that composer's
    # wrapped input - an IDENTIFIED region, so the strict blank-row rule does
    # not apply and a swallowed Enter on a long message still reads pending
    # and earns its retry.
    if [ "$FM_COMPOSER_SCAN_BARE_ROW" -ge 0 ] && [ "$cy" -gt "$FM_COMPOSER_SCAN_BARE_ROW" ] \
       && _fm_composer_wrap_region_ok "$plain" "$FM_COMPOSER_SCAN_BARE_ROW" "$cy"; then
      _fm_composer_classify_bare_wrap "$screen" "$styled" "$FM_COMPOSER_SCAN_BARE_ROW" "$cy"
      return 0
    fi
    if [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 1 ] \
       && [ "$cy" -gt "$FM_COMPOSER_SCAN_PI_OPEN" ] \
       && [ "$cy" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; then
      _fm_composer_pi_verdict "$screen" "$styled" "$has_identity" "$identity"
      return 0
    fi
    if [ "$FM_COMPOSER_SCAN_CURSOR_EDGE" = 1 ]; then
      printf 'unknown'; return 0
    fi
    # STRICT: a blank or otherwise unidentified cursor row has no positive
    # container proof. This replaced the permissive blank-cursor-row rule
    # (captain decision blank-row-injection-posture).
    printf 'unknown'
    return 0
  fi
  # No cursor: the bottom-most shape wins, with the pi-separator staleness
  # rules layered on (a live pi composer pair below the generic candidate
  # proves that candidate stale).
  if ! _fm_composer_select_cursorless "$plain" "$screen" "$styled"; then
    printf 'unknown'
    return 0
  fi
  case "$FM_COMPOSER_SELECTED_KIND" in
    pi)
      _fm_composer_pi_verdict "$screen" "$styled" "$has_identity" "$identity"
      ;;
    box)
      _fm_composer_classify_rows "$screen" "$styled" "$FM_COMPOSER_SELECTED_AMBIG" \
        "$FM_COMPOSER_SELECTED_FIRST" "$FM_COMPOSER_SELECTED_LAST"
      ;;
    bare)
      if [ "$FM_COMPOSER_SELECTED_LAST" -gt "$FM_COMPOSER_SELECTED_FIRST" ]; then
        _fm_composer_classify_bare_wrap "$screen" "$styled" \
          "$FM_COMPOSER_SELECTED_FIRST" "$FM_COMPOSER_SELECTED_LAST"
      elif [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 1 ] \
         && [ "$FM_COMPOSER_SELECTED_FIRST" -gt "$FM_COMPOSER_SCAN_PI_OPEN" ] \
         && [ "$FM_COMPOSER_SELECTED_FIRST" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; then
        _fm_composer_classify_bare_pi_overlap "$screen" "$styled" "$has_identity" "$identity" \
          "$FM_COMPOSER_SELECTED_FIRST"
      else
        _fm_composer_classify_bare_row "$screen" "$styled" "$FM_COMPOSER_SELECTED_FIRST"
      fi
      ;;
    leftbar)
      _fm_composer_classify_leftbar "$screen" "$styled" \
        "$FM_COMPOSER_SELECTED_FIRST" "$FM_COMPOSER_SELECTED_LAST"
      ;;
  esac
}

# fm_composer_submit_retry_core: the ONE verify-and-retry-Enter submit loop
# for the cursor-less backends (cmux, orca, zellij, tern), parameterised by the
# adapter's send-key and composer-state functions. The caller has already
# typed the text ONCE (send_literal) and settled; this loop submits with
# Enter, re-reading the composer verdict, and retries Enter ONLY - never
# retypes, because a swallowed Enter leaves the text in the composer and
# retyping would duplicate it. Proven pending (and pending-unproven) retries
# consume the budget; any other verdict returns immediately, so `unknown`
# stays a loud refusal rather than a blind retry into an unreadable pane.
# tmux and herdr keep richer cores that consume this same shared verdict plus
# fm_composer_queued_enter_verdict; no shape knowledge lives in any loop.
# Droid parks the terminal cursor below its boxed composer. A caller first
# proves this is its task's live agent; this shared shape reader then accepts
# only Droid's timer footer with a trailing integration indicator plus
# Firstmate's task-scoped status row. The timer footer carries its
# integration indicator after an ASCII pipe in the older shape and as a
# trailing `IDE <glyph>` with no pipe in the current shape; both are
# accepted, and a footer without Droid's timer still refuses. The no-pipe
# `IDE` check is end-anchored with `[^[:space:]]+` so a UTF-8 glyph is still
# trailing on byte-oriented awk. A shell prompt or any other row below the box is
# unknown, even when an old Droid frame remains visible above it.
# Droid 1.28.0 draws a borderless composer instead: the autonomy header, one
# `>` prompt row, the `? for help` row (after a turn it starts with the
# `[⏱ …]` turn timer), and Firstmate's status row, with only
# blank rows between them. An empty prompt row reads empty and any text on it
# reads pending; every other row below the header is unknown.
fm_composer_droid_state() {  # <styled viewport> <tmux|orca>
  local plain region bare
  case "$2" in
    tmux|orca) ;;
    *) printf 'unknown'; return 0 ;;
  esac
  plain=$(printf '%s\n' "$1" | fm_composer_strip_ansi)
  bare=$(printf '%s\n' "$plain" | awk '
    /^[[:space:]]*Auto \((Off|Low|Medium|High)\)/ { active=1; prompt=""; help=0; status=0; bad=0; next }
    !active || !NF { next }
    prompt == "" && !help && $0 ~ /^[[:space:]]*>([[:space:]]|$)/ {
      line=$0; sub(/^[[:space:]]*>[[:space:]]*/, "", line); sub(/[[:space:]]+$/, "", line)
      prompt=(line == "" ? "empty" : "pending"); next
    }
    prompt != "" && !help && $0 ~ /^(\[⏱ [^]]+\][[:space:]]+)?\? for help[[:space:]]*$/ { help=1; next }
    help && !status && $0 ~ /^firstmate[[:space:]]*$/ { status=1; next }
    { bad=1 }
    END { if (active && !bad && prompt != "" && help && status) printf "%s", prompt }
  ')
  if [ -n "$bare" ]; then
    printf '%s' "$bare"
    return 0
  fi
  region=$(printf '%s\n' "$plain" | awk '
    /^[[:space:]]*Auto \((Off|Low|Medium|High)\)/ { active=1; box=$0 "\n"; closed=0; valid=0; footer=0; status=0; next }
    active && !closed {
      box=box $0 "\n"
      if ($0 ~ /^[[:space:]]*╰.*╯[[:space:]]*$/) { closed=1; valid=1 }
      next
    }
    active && closed && NF {
      if (!footer && $0 ~ /^\[⏱ [^]]+\]/ && ($0 ~ /[|][[:space:]]*[^[:space:]]/ || $0 ~ /IDE[[:space:]]+[^[:space:]]+[[:space:]]*$/)) { footer=1; next }
      if (footer && !status && $0 ~ /^firstmate[[:space:]]*$/) { status=1; next }
      valid=0
    }
    END { if (valid && footer && status) printf "%s", box }
  ')
  [ -n "$region" ] || { printf 'unknown'; return 0; }
  fm_composer_classify_screen 'styled=0' "$region" ''
}

fm_composer_submit_retry_core() {  # <send-key-fn> <state-fn> <target> <retries> <enter-sleep> [expected-label]
  local send_key_fn=$1 state_fn=$2 target=$3 retries=$4 sleep_s=$5 expected_label=${6:-} i=0 state
  while :; do
    "$send_key_fn" "$target" Enter "$expected_label" || true
    sleep "$sleep_s"
    state=$("$state_fn" "$target" "$expected_label")
    # The first Enter can open a picker. A later Enter would confirm it.
    if fm_composer_blocking_dialog_noted >/dev/null; then
      printf 'unknown'
      return 0
    fi
    case "$state" in
      pending|pending-unproven) ;;
      *) printf '%s' "$state"; return 0 ;;
    esac
    i=$((i + 1))
    [ "$i" -lt "$retries" ] || { printf '%s' "$state"; return 0; }
  done
}

# fm_composer_queued_enter_verdict: the ONE busy-queued-Enter policy.
# After Enter retries are spent, convert a structurally proven pending
# composer given a delivery-busy signal from the adapter:
#   pending + busy  -> empty   (Enter was accepted and queued; do not re-send)
#   pending + idle  -> pending (genuine swallow; caller must not assume delivery)
#   pending + unknown -> pending (unreadable busy is not proof of a queue)
# Every other composer verdict is returned unchanged, so pending-unproven,
# empty, and unknown never receive this conversion.
# Adapters supply their own busy primitive (tmux: fm_pane_is_busy; herdr:
# native agent_status=working, or a rendered busy footer on an idle native
# baseline). This function does not read a pane.
fm_composer_queued_enter_verdict() {  # <composer-state> <busy|idle|unknown>
  local state=$1 busy=${2:-}
  [ "$state" = pending ] || { printf '%s' "$state"; return 0; }
  if [ "$busy" = busy ]; then
    printf 'empty'
  else
    printf 'pending'
  fi
}

_fm_composer_classify_pi_rows() {  # <screen> <styled>
  local screen=$1 styled=$2 row raw content
  row=$((FM_COMPOSER_SCAN_PI_OPEN + 1))
  while [ "$row" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; do
    raw=$(_fm_composer_screen_row "$row" "$screen")
    content=$(_fm_composer_row_content "$raw" "$styled")
    fm_composer_normalize_trim_var content
    if [ -n "$content" ]; then
      printf 'pending'
      return 0
    fi
    row=$((row + 1))
  done
  printf 'empty'
}

# agy is the third owner of the separated shape (verified live, agy 1.4.10 on
# tmux): a `>` prompt row between two full-width rules, with the idle footer
# `? for shortcuts` on the row below the closing rule and the busy row
# `esc to cancel` in that place while a turn runs. agy's native status is not
# trusted here: only its own idle footer, read from this same screen, proves
# the composer empty. Non-placeholder text is pending under any footer;
# otherwise a busy, missing, or unrecognised footer keeps the strict unknown.
# AGY 1.5.22 on Herdr's Solarized theme draws the `>` glyph in Solarized Blue
# (38;2;38;139;210, luminance 116.89) and its mode placeholder in base01
# (38;2;101;123;131), both below the 128 ghost ceiling, so the ghost-stripped
# row loses the glyph itself. The glyph is therefore proven from the plain
# (ANSI-stripped) row, which no styling can erase. Only an exact mode
# placeholder below is exempt from pending; extra or continuation text,
# including muted spans, stays pending in either capture form. The idle
# footer must still prove empty, optionally after one rewind hint.
_fm_composer_agy_is_mode_placeholder() {  # <body-after-glyph>
  case "$1" in
    'Auto mode: edits & safe commands auto-approved (shift+tab to cycle)') return 0 ;;
    'Auto mode: edits & safe commands auto-approved (...') return 0 ;;
    'Auto mode: edits & safe commands auto-approved (...)' ) return 0 ;;
  esac
  return 1
}

_fm_composer_agy_verdict() {  # <screen>
  local screen=$1 row raw plain footer footer_row
  local glyph_seen=0 pending_seen=0 is_first=1 body_plain
  [ "$FM_COMPOSER_SCAN_PI_PAIR_VALID" = 1 ] || { printf 'unknown'; return 0; }
  row=$((FM_COMPOSER_SCAN_PI_OPEN + 1))
  while [ "$row" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; do
    raw=$(_fm_composer_screen_row "$row" "$screen")
    plain=$(_fm_composer_row_content "$raw" 0)
    if [ "$is_first" = 1 ]; then
      is_first=0
      case "$plain" in
        '>'*) glyph_seen=1 ;;
        *) printf 'unknown'; return 0 ;;
      esac
      body_plain=${plain#>}
      fm_composer_normalize_trim_var body_plain
      if _fm_composer_agy_is_mode_placeholder "$body_plain"; then
        :
      elif [ -n "$body_plain" ]; then
        pending_seen=1
      fi
    else
      if [ -n "$plain" ]; then
        pending_seen=1
      fi
    fi
    row=$((row + 1))
  done
  [ "$glyph_seen" = 1 ] || { printf 'unknown'; return 0; }
  if [ "$pending_seen" = 1 ]; then
    printf 'pending'
    return 0
  fi
  footer_row=$((FM_COMPOSER_SCAN_PI_CLOSE + 1))
  raw=$(_fm_composer_screen_row "$footer_row" "$screen")
  footer=$(printf '%s\n' "$raw" | fm_composer_strip_ansi)
  fm_composer_normalize_trim_var footer
  if [ "$footer" = 'press esc again to rewind' ]; then
    footer_row=$((footer_row + 1))
    raw=$(_fm_composer_screen_row "$footer_row" "$screen")
    footer=$(printf '%s\n' "$raw" | fm_composer_strip_ansi)
    fm_composer_normalize_trim_var footer
  fi
  if printf '%s\n' "$footer" | grep -Eq "$FM_DELIVERY_AGY_BUSY_REGEX_DEFAULT"; then
    printf 'unknown'
    return 0
  fi
  case "$footer" in
    '? for shortcuts'*) printf 'empty' ;;
    *) printf 'unknown' ;;
  esac
}

_fm_composer_classify_bare_pi_overlap() {  # <screen> <styled> <has-identity> <identity> <bare-row>
  local screen=$1 styled=$2 has_identity=$3 identity=$4 row=$5 agent
  if [ "$has_identity" != 1 ]; then
    _fm_composer_classify_bare_row "$screen" "$styled" "$row"
    return 0
  fi
  if [ -z "$identity" ]; then
    printf 'need-identity'
    return 0
  fi
  if [ "$identity" = probe-absent ]; then
    _fm_composer_classify_bare_row "$screen" "$styled" "$row"
    return 0
  fi
  agent=${identity%%$'\t'*}
  if [ "$agent" = pi ]; then
    _fm_composer_pi_verdict "$screen" "$styled" "$has_identity" "$identity"
  else
    _fm_composer_classify_bare_row "$screen" "$styled" "$row"
  fi
}

# The pi separated-shape verdict: identity + structure conjunction (herdr's
# rule, now fleet-wide). A missing identity capability keeps the shape
# unknown; an unfetched identity on an identity-capable backend asks the
# adapter to probe (lazily) and re-call. Proven input remains pending for every
# live pi state, while only an idle/done pi proves an empty composer. A blocked
# pi is parked on an interactive prompt waiting for a human keystroke: its menu
# is drawn above the separator pair, so the composer region looks free while the
# keys would answer the prompt instead of composing (issue #2797). Structure
# cannot disprove that, so a blocked pi defers rather than claiming empty.
_fm_composer_pi_verdict() {  # <screen> <styled> <has_identity> <identity>
  local screen=$1 styled=$2 has_identity=$3 identity=$4 agent agent_status state
  if [ "$has_identity" != 1 ]; then
    printf 'unknown'
    return 0
  fi
  if [ -z "$identity" ]; then
    printf 'need-identity'
    return 0
  fi
  if [ "$identity" = probe-absent ]; then
    printf 'unknown'
    return 0
  fi
  agent=${identity%%$'\t'*}
  agent_status=${identity#*$'\t'}
  if [ "$agent" = agy ]; then
    _fm_composer_agy_verdict "$screen"
    return 0
  fi
  # polytoken is the second verified owner of the separated shape (verified
  # live, 0.8.19: a full-width separator pair over one blank or pending
  # content row with a footer below), so its identity passes the same
  # conjunction: an idle polytoken proves an empty composer, and a working
  # polytoken keeps the strict unknown - its composer really is empty
  # mid-turn (Enter queues, verified live), but the unknown keeps the
  # busy-queue conversion honest through the submit cores.
  if { [ "$agent" != pi ] && [ "$agent" != polytoken ]; } \
    || [ "$FM_COMPOSER_SCAN_PI_PAIR_VALID" != 1 ]; then
    printf 'unknown'
    return 0
  fi
  state=$(_fm_composer_classify_pi_rows "$screen" "$styled")
  if [ "$state" = pending ]; then
    printf 'pending'
    return 0
  fi
  case "$agent_status" in
    idle|done) printf 'empty' ;;
    *) printf 'unknown' ;;
  esac
}
