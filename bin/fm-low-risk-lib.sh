#!/usr/bin/env bash
# fm-low-risk-lib.sh - the conservative classifier behind a project's opt-in
# low-risk merge classes (bin/fm-project-mode.sh --low-risk, docs/configuration.md).
# Sourced, never run. bin/fm-pr-merge.sh --low-risk calls it on the pull
# request's complete changed-file list at the verified head.
#
# A pull request is low-risk only when ONE class covers EVERY changed path; any
# path, status, or read it cannot place with certainty makes the whole pull
# request not low-risk. The classes:
#
#   docs-only   a prose file by extension (.md, .markdown, .rst, .adoc),
#               except agent, bot, and skill instruction files, which steer
#               agents and automation rather than inform readers: any path
#               with a component that starts with a dot (.agents/, .claude/,
#               .github/, .greptile/, .cursor/, and every other dot-directory
#               or dot-file), anything under skills/, and any file named
#               AGENTS.md, CLAUDE.md, GEMINI.md, SKILL.md, or *_BOT.md.
#   test-only   a file with a code extension (FM_LOW_RISK_CODE_EXTS below)
#               that is named *_test.*, *.test.*, *_spec.*, *.spec.*, or
#               test_*.py, or that sits under a directory named test, tests,
#               or __tests__. Under a directory named spec or specs only a
#               code file named *_spec.* or *.spec.* qualifies, since those
#               directories also hold API, schema, and design specs; a
#               non-code file (openapi.spec.yaml, user.spec.json) never does.
#               A path with a component that starts with a dot (.github/,
#               .buildkite/, .husky/, and every other dot-directory or dot-file)
#               never qualifies, since its files can change CI or hooks rather
#               than tests.
#   check-only  a lint or guard configuration data file named exactly one of the
#               basenames in FM_LOW_RISK_CHECK_FILES below. Executable
#               configurations (eslint.config.js and the like) and lint or
#               guard scripts are code and never qualify.
#
# Changed-file statuses: added, modified, and removed qualify on their path;
# renamed qualifies only when the old and the new path both fall in the class;
# every other status (copied, changed, unchanged, or anything new) does not.
# A path holding a control character, or a list shorter than the forge's
# changed-file count, is never low-risk.

FM_LOW_RISK_CHECK_FILES=" .shellcheckrc .editorconfig .eslintrc .eslintrc.json .eslintrc.yml .eslintrc.yaml .eslintignore .prettierrc .prettierrc.json .prettierrc.yml .prettierrc.yaml .prettierignore .stylelintrc .stylelintrc.json .stylelintrc.yml .stylelintrc.yaml .markdownlint.json .markdownlint.yml .markdownlint.yaml .markdownlint-cli2.yaml .markdownlintignore .yamllint .yamllint.yml .yamllint.yaml .rubocop.yml .rubocop_todo.yml .golangci.yml .golangci.yaml .hadolint.yaml .hadolint.yml .codespellrc .flake8 .pylintrc ruff.toml .ruff.toml .swiftlint.yml rustfmt.toml .rustfmt.toml clippy.toml .clang-format .clang-tidy .vale.ini biome.json biome.jsonc "

FM_LOW_RISK_CODE_EXTS=" sh bash bats py rb js jsx mjs cjs ts tsx go rs java kt kts scala swift c h cc cpp hpp cs php ex exs erl clj lua pl r dart groovy "

# fm_low_risk_path_class <class> <path>: 0 when <path> falls in <class>.
fm_low_risk_path_class() {
  local class=$1 path=$2 base
  base=${path##*/}
  case "$class" in
    docs-only)
      case "/$path" in
        */.*|*/skills/*) return 1 ;;
      esac
      case "$base" in
        AGENTS.md|CLAUDE.md|GEMINI.md|SKILL.md|*_BOT.md) return 1 ;;
        *.md|*.markdown|*.rst|*.adoc) return 0 ;;
      esac
      return 1
      ;;
    test-only)
      case "/$path" in
        */.*) return 1 ;;
      esac
      case "$base" in
        *.*) case "$FM_LOW_RISK_CODE_EXTS" in *" ${base##*.} "*) ;; *) return 1 ;; esac ;;
        *) return 1 ;;
      esac
      case "/$path" in
        */spec/*|*/specs/*)
          case "$base" in
            *_spec.*|*.spec.*) return 0 ;;
          esac
          return 1
          ;;
      esac
      case "$base" in
        *_test.*|*.test.*|*_spec.*|*.spec.*|test_*.py) return 0 ;;
      esac
      case "/$path" in
        */test/*|*/tests/*|*/__tests__/*) return 0 ;;
      esac
      return 1
      ;;
    check-only)
      case "$FM_LOW_RISK_CHECK_FILES" in
        *" $base "*) return 0 ;;
      esac
      return 1
      ;;
  esac
  return 1
}

# fm_low_risk_classify <files-document> <class>...: print the first of the given
# classes that covers the whole pull request, and return 0; return 1 with the
# reason on stderr when none does. <files-document> is the JSON
# fm_pr_github_files_at_head prints.
fm_low_risk_classify() {
  local doc=$1 rows class status path previous ok
  shift
  [ "$#" -gt 0 ] || { echo "no low-risk class is opted in" >&2; return 1; }
  rows=$(printf '%s' "$doc" | jq -r '
    if (.files | length) != .changed_files then "short"
    elif (.files | length) == 0 then "empty"
    elif any(.files[]; ((.filename // "") + (.previous_filename // "")) | test("[[:cntrl:]]")) then "control"
    else .files[] | [.status // "", .filename // "", .previous_filename // ""] | @tsv
    end' 2>/dev/null) || { echo "the changed-file list could not be read" >&2; return 1; }
  case "$rows" in
    short) echo "the forge listed fewer changed files than the pull request reports" >&2; return 1 ;;
    empty) echo "the pull request changes no files" >&2; return 1 ;;
    control) echo "a changed path holds a control character" >&2; return 1 ;;
  esac
  for class in "$@"; do
    ok=true
    while IFS=$'\t' read -r status path previous; do
      case "$status" in
        added|modified|removed) fm_low_risk_path_class "$class" "$path" || ok=false ;;
        renamed)
          if ! fm_low_risk_path_class "$class" "$path" || [ -z "$previous" ] \
            || ! fm_low_risk_path_class "$class" "$previous"; then
            ok=false
          fi
          ;;
        *) ok=false ;;
      esac
      [ "$ok" = true ] || break
    done <<EOF
$rows
EOF
    if [ "$ok" = true ]; then
      printf '%s\n' "$class"
      return 0
    fi
  done
  echo "the diff is not entirely inside an opted-in low-risk class ($*)" >&2
  return 1
}
