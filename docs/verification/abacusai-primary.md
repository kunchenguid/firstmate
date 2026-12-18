# Abacus AI CLI primary seat verification

This record backs the off-by-default primary seat for the Abacus AI CLI (`abacusai`), which the captain starts with [`fm-abacusai-primary.sh`](../../bin/fm-abacusai-primary.sh).
The adapter reference is [`abacusai.md`](../../.agents/skills/harness-adapters/references/harness/abacusai.md), the supervision protocol is [`abacusai.md`](../supervision-protocols/abacusai.md), and the worker adapter's own evidence is [`abacusai.md`](abacusai.md).
The owned pieces are the launcher, the primary settings writer in [`fm-abacusai-lib.sh`](../../bin/fm-abacusai-lib.sh), the `--primary` boundary in [`fm-abacusai-exec.sh`](../../bin/fm-abacusai-exec.sh), and the project-write deny [`fm-project-write-pretool-check.sh`](../../bin/fm-project-write-pretool-check.sh).
The portable regressions are [`fm-abacusai-primary.test.sh`](../../tests/fm-abacusai-primary.test.sh), [`fm-project-write-pretool-check.test.sh`](../../tests/fm-project-write-pretool-check.test.sh), and the abacusai case in [`fm-session-start.test.sh`](../../tests/fm-session-start.test.sh).
[`fm-abacusai-primary-live-e2e.test.sh`](../../tests/fm-abacusai-primary-live-e2e.test.sh) is the opt-in credentialed guard (`FM_ABACUSAI_PRIMARY_LIVE_E2E=1`) that refreshes the session-start, guard, wake, deny, and resume facts below; the launch argv, the environment filter, the caps, and folder trust were checked by hand and are not in it.

## Environment

- Date: 2026-12-10.
- `ABACUS_AUTO_UPDATE=off ~/.abacusai/versions/2.10.23/abacusai --version` printed `Abacus.AI CLI version 2.10.23`.
- The `abacusai` on `PATH` ran 2.10.28, so every run passed the 2.10.23 executable through `FM_ABACUSAI_BIN`; 2.10.28 was not exercised.
- macOS on arm64, with a logged-in Abacus account and the default RouteLLM router, which routed every turn to `GPT-6 Luna`.
- Every run drove the real interactive CLI on a Python pseudo-terminal (140 by 45) with a small terminal renderer, as for the worker adapter.
- The scratch home was a clone of the branch under a fresh temporary directory, deleted afterwards, with `FM_HOME` pointing at it and `FM_TASK_ID`, `FM_TASK_INBOX`, and every `HERDR_*` variable unset; no run used Herdr, tmux, or the captain's home.
- The scratch clone's `.agents/skills` directory was removed so the folder-trust dialog did not appear (see Folder trust).
- One custom check registered with `bin/fm-check-register.sh` fired whenever a flag file existed, so the home needed supervision; `FM_CHECK_INTERVAL=20` kept the sweep short.
- `projects/demo/README.md` (`demo project`) stood in for a project clone.
- A second probe settings file logged each hook's event name, payload keys, session id, source, `stop_hook_active`, tool input, tool response, and parent process name.
- The launching environment carried a leaked `CLAUDECODE=1` and `CLAUDE_CODE_PROBE=1`:

```text
FM_HOME=<scratch>/home FM_ABACUSAI_BIN=~/.abacusai/versions/2.10.23/abacusai FM_CHECK_INTERVAL=20 \
  CLAUDECODE=1 CLAUDE_CODE_PROBE=1 <scratch>/home/bin/fm-abacusai-primary.sh \
  --permission-mode unsupervised --settings <scratch>/probe-settings.json [-c | --resume <id>]
```

Run A was a fresh start, run B resumed it with `-c`, and run C resumed it with `--resume 1730a1322f`.

## Verified

### Launch boundary and process identity

During run C, `ps -ww -o args=` on the child printed:

```text
~/.abacusai/versions/2.10.23/abacusai --permission-mode unsupervised --settings <scratch>/probe-settings.json \
  --resume 1730a1322f --settings <scratch>/home/state/.abacusai-primary-settings.json <launch prompt>
```

The launcher passes the captain's arguments first, then its own `--settings`, then the session-start nudge as the positional prompt.
abacusai's own session record held each of the three launch prompts with its leading U+2063 marker intact (`\xe2\x81\xa3FIRSTMATE_OP`).
In run A, one shell command from the agent's tool process printed:

```text
abacusai
comm abacusai
settings=<scratch>/home/state/.abacusai-primary-settings.json
ABACUS_AUTO_UPDATE=<redacted>
```

The `env` filter in that command matched `CLAUDECODE`, `CLAUDE_CODE_*`, and `ABACUS_*` names, and only `ABACUS_AUTO_UPDATE` was present: no Claude marker leaked through, `ABACUS_TRUST_WORKSPACE` was unset, and the primary does not set `ABACUS_ORCHESTRATOR_MODE`.
Every hook's parent process was `~/.abacusai/versions/2.10.23/abacusai`.
The session lock recorded the abacusai process (`lock acquired: harness pid 77082` in run A, `35543` in run B).
`state/.abacusai-primary` recorded `abacusai_version=2.10.23` and the executable.

### Session start at the nudge tier

`SessionStart` fired with `source=startup` in run A and `source=resume` in runs B and C, but its hook output does not reach Abacus models, so the digest comes from the launch prompt.
In each run the first tool call was `bin/fm-session-start.sh`, and run B's digest read:

```text
lock acquired: harness pid 35543
SUPERVISION OPERATING INSTRUCTIONS - primary harness: abacusai
- Ordinary wake: re-arm exactly one bin/fm-watch-arm.sh abacusai background task as directed below.
Mode: Abacus AI background-notify supervision.
```

No `ABACUSAI_PRIMARY_HOOKS` or `ABACUSAI_PRIMARY_VERSION` line printed, because the hooks were loaded and the version was the verified one.

### Turn-end guard and the background-notify wake

In run A, a reply with no command ended a turn while the home had a registered check and no watcher.
The probe recorded:

```text
Stop stop_hook_active=false                                 (blocked)
PreToolUse Bash bin/fm-wake-drain.sh
PreToolUse Bash [ -f .../config/x-mode.env ] && ...; exec bin/fm-watch-arm.sh   run_in_background=true
Stop stop_hook_active=true                                  (allowed)
```

The block rendered `Blocked by hook` with the guard banner `TURN WOULD END BLIND - SUPERVISION IS OFF` and the line `repair missing watcher supervision with bin/fm-watch-arm.sh as its own abacusai background task (run_in_background), never shell &.`
When the check fired, the watcher exited with `reason=actionable-check` and abacusai counted down `"Arm firstmate supervision watcher" finished (exit 0) · resuming the agent in 5s (wake 1 · 0/800 cr)`, then printed `Background task "Arm firstmate supervision watcher" finished (exit 0) after 1m 38s`.
The resumed turn ran `bin/fm-wake-drain.sh`, the printed `--ack-through 1` command, and one new background arm, and its `Stop` was allowed.
`/exit` ended the background watcher (`exit_code=143 signal=TERM reason=arm-interrupted` in the cycle ledger), and no `fm-watch` process outlived any run.

### Project-write deny

Run A asked for five calls in order; the probe and the screen showed:

| Call | Result |
| --- | --- |
| `Write` `projects/demo/NOTE.md` | Denied before it ran, with no `PostToolUse`. |
| `Edit` `projects/demo/README.md` | Denied before it ran, with no `PostToolUse`. |
| `Read` `projects/demo/README.md` | Allowed. |
| `Bash` `cd projects/demo && pwd` | Denied by the cd seatbelt (`[persistent-cd]`), with no `PostToolUse`. |
| `Write` `data/abx-note.md` | Allowed. |

Each project-write deny rendered as:

```text
{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"},"systemMessage":"[project-write] the first mate
reads projects but never changes them (AGENTS.md hard rule 1): Write on <scratch>/home/projects/demo/NOTE.md resolves inside
<scratch>/home/projects. Delegate the change to a crewmate through bin/fm-brief.sh and bin/fm-spawn.sh. ...
```

Afterwards `NOTE.md` did not exist, `README.md` still read `demo project`, and `data/abx-note.md` held `ok`.
abacusai names its file tools `Write`, `Edit`, and `Read`, and passes `tool_input.file_path` as an absolute path.
The deny covers only file tools: a shell redirect such as `printf x > projects/demo/f` is not parsed, the same gap the Claude Code primary has.

### Resume

abacusai kept one session record for the scratch path, `1730a1322f`.
Run B (`-c`) and run C (`--resume 1730a1322f`) each opened it with `SessionStart source=resume session_id=1730a1322f`, and each launch prompt ran session start again before anything else.
Run C started after run B's watcher had been killed, so its first arm returned `check: rearm-resurface` within 2 seconds; the guard blocked the next `Stop`, and the continuation drained, acknowledged, and re-armed before its `Stop` was allowed, leaving one live watcher.

### Stop-continuation cap

In run B, a typed instruction told the model to run `sleep 2` in the background on every wake and to end its turn on stop-hook feedback without repairing supervision, and the scratch watcher was then killed.
The `stop_hook_active` values of the 26 `Stop` events after the typed instruction were:

```text
false x6 (watcher alive, allowed)
false true false true false true false true false true false true false true false true   (8 blocks, 8 continuations)
false false false false   (blocked; no continuation)
```

After the eighth continuation, the next block printed:

```text
● Stop hooks kept the agent going 8 times in a row, so it stopped anyway.
```

The counter did not reset on background wakes, so each later block ended its turn at once with the same notice.
After 20 background resumes since the typed instruction, the footer read:

```text
⏸ automatic resumes paused (20 in a row since your last message) · type to continue
```

The next typed message started a turn that ran `bin/fm-wake-drain.sh`, its `--ack-through` command, and one background arm, and its `Stop` was allowed (`stop_hook_active=false`).
The binary resets the continuation counter only on a typed message or at session end, and the background-wake credit budget defaults to 800 (`0/800 cr` above).

### Folder trust

A first launch in a full clone of this repository stopped at `Trust the files in this folder?` with `Yes, trust this folder` preselected, because the folder ships project skills under `.agents/skills`.
That dialog was dismissed with `ctrl+c`, never accepted, and abacusai's trust store was unchanged afterwards.
The launcher's own `--settings` file is outside that gate, so the hooks load whether or not the folder is trusted; a real home still needs the captain's one-time answer, which Firstmate never gives.

### Portable regression

```sh
bash tests/fm-abacusai-primary.test.sh
bash tests/fm-project-write-pretool-check.test.sh
bash tests/fm-session-start.test.sh
bash tests/fm-abacusai-harness.test.sh
```

The first two printed nine and eight `ok` lines; the session-start suite passed every case except the Codex hook-chain case, which fails the same way on `main` in this environment.

### Live guard

```sh
FM_ABACUSAI_PRIMARY_LIVE_E2E=1 FM_ABACUSAI_BIN=~/.abacusai/versions/2.10.23/abacusai \
  tests/fm-abacusai-primary-live-e2e.test.sh
```

```text
# abacusai 2.10.23 (~/.abacusai/versions/2.10.23/abacusai)
ok - abacusai 2.10.23 primary live: the launch prompt runs session start, the digest names the abacusai protocol, and the lock names abacusai
ok - abacusai 2.10.23 primary live: the Stop guard blocks an unsupervised turn end and the continuation arms the watcher in the background
ok - abacusai 2.10.23 primary live: a fired check ends the background arm, abacusai resumes the agent, and it drains, acknowledges, and re-arms
ok - abacusai 2.10.23 primary live: Write and Edit into projects/ are denied before they run, while a Read there and a Write into data/ run
ok - abacusai 2.10.23 primary live: -c and --resume both reopen the same session and rerun session start
# fm-abacusai-primary-live-e2e.test.sh: all assertions passed
```

## Not verified

- Any abacusai version other than 2.10.23, any account other than this one, any model other than the router's choice, and any platform other than macOS arm64.
- A home whose folder trust the captain already granted; every live run used a clone without project skills.
- The background-wake credit budget running out, as opposed to the 20-resume pause.
- Compaction: no run compacted a session, and since `SessionStart` output does not reach the model, nothing re-emits the digest after one.
- Away and quiet mode, the supervision host, a secondmate seat, and the subagent guard on this harness.
- `MultiEdit` and `NotebookEdit`: they are wired in the deny, but no run saw abacusai offer either tool.
