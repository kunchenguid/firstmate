#!/usr/bin/env bash
# fm-worker-skills-lib.sh - the one owner of which Firstmate agent skills a
# ship or scout worker session does not list.
#
# A Claude worker launched on firstmate's own repository starts in a checkout
# whose .claude/skills (a link to .agents/skills) holds every Firstmate skill,
# so without this its skill listing carries the supervisor's whole trigger
# index on every request. A worker on any other project never sees these
# skills, because Claude Code reads project skills only from the session's
# own project root (an --add-dir of .agents/skills is not a skill source).
#
# FM_SUPERVISOR_ONLY_SKILLS names the skills whose own description and
# AGENTS.md trigger fire only for the primary firstmate or a secondmate:
# captain commands, wake handling, fleet supervision, dispatch, landing,
# recovery, and home administration. A skill stays visible to workers when a
# worker brief loads it or its trigger covers a firstmate-repo code change:
# firstmate-coding-guidelines, diagnostic-reasoning, captain-hold-lifecycle
# (the scout completion gate), harness-adapters (adapter verification), and
# operational-home-layout (changing home paths). A new skill is listed for
# workers until it is added here. Hiding a skill only removes it from the
# listing and the Skill tool; its files stay readable.
#
# fm_worker_skill_overrides_json prints the Claude Code settings member
# `"skillOverrides":{...}` setting each listed skill to "off", which removes
# it from both the model's listing and the slash-command set (Claude Code
# settings reference, "skillOverrides"). bin/fm-spawn.sh adds it to a Claude
# ship or scout launch's inline --settings only when the task's project shares
# firstmate's lineage (fm_role_self_repo), because the override is keyed by
# bare skill name and would otherwise hide a project's own skill of the same
# name. The primary firstmate and secondmates never receive it.

FM_SUPERVISOR_ONLY_SKILLS=(
  afk
  agent-skill-trigger-index
  ahoy
  ask-user-authority
  away-quiet-supervision
  bearings
  bootstrap-diagnostics
  firstmate-codexapp
  firstmate-orca
  firstmate-self-repo
  fmx-respond
  lavish-url
  process-event-sources
  project-management
  quiet
  quota-array-dispatch
  scout-completion
  secondmate-provisioning
  session-start-recovery
  ship-landing
  stow
  stuck-crewmate-recovery
  updatefirstmate
  validation-supervision
)

# fm_worker_skill_overrides_json - print `"skillOverrides":{"<name>":"off",...}`
# for every supervisor-only skill, with no surrounding braces or newline.
fm_worker_skill_overrides_json() {
  local name out=''
  for name in "${FM_SUPERVISOR_ONLY_SKILLS[@]}"; do
    out="$out${out:+,}\"$name\":\"off\""
  done
  printf '"skillOverrides":{%s}' "$out"
}
