---
name: handover
description: >-
  Hand this home's helm from the session that holds it to one named waiting session, when the captain invokes /handover.
  The session that gave the helm up stays open and read-only.
  Handing it back is the same command the other way.
  Load it when the captain says /handover, on Claude and Grok alike.
user-invocable: true
metadata:
  internal: true
---

# handover

`/handover` moves the one helm of this home between two live sessions without closing either one.
`bin/fm-lock.sh` owns the single-holder rule, the refusal text, and what an interruption leaves behind.
Read that script's header rather than restating it.

Use the same explicit operational `FM_HOME` as the running primary.
If `FM_HOME` is unset, stop and report that it must be set before handover.

## Set up the acting session

From the running primary, create a separate Herdr workspace in the same home.

```bash
herdr workspace create --cwd "$FM_HOME" --label acting-fm
```

In the new workspace, launch the chosen harness with that same `FM_HOME` exported.
If the running primary sets `FM_STATE_OVERRIDE`, export the same absolute directory in the acting workspace before launching its harness.
For example, for Grok 4.7, run `grok --trust` and select Grok 4.7 in that session.
Give the acting session `/handover attend acting`, then use `/handover --to acting` from the running primary.

Run the `bin/fm-lock.sh` and `bin/fm-session-start.sh` that belong to the code this session is running, every time with `FM_HOME` set:

```
FM_HOME="$FM_HOME" bin/fm-lock.sh attend NAME
FM_HOME="$FM_HOME" bin/fm-lock.sh handover --to NAME
FM_HOME="$FM_HOME" bin/fm-session-start.sh
```

Attendance and handover print the home and the effective lock file path before the result.
Both paths must identify the same home and lock in both sessions.
If either points elsewhere, stop and correct the workspace environment before transferring.

## Forms

- `/handover --to NAME` when this session holds the helm and NAME is already waiting.
  Run `FM_HOME="$FM_HOME" bin/fm-lock.sh handover --to NAME`.
- `/handover attend NAME` when this session does not hold the helm and is the one that should receive it.
  Run `FM_HOME="$FM_HOME" bin/fm-lock.sh attend NAME` and wait until it returns.
- `/handover` with no form tells the captain the two forms and changes nothing.

NAME is the waiting session's name, such as `acting` or `primary`.
The waiting session registers first.
The holding session hands over second.

## After it returns

On `handed helm to`, do not arm supervision again.
Stay open and read-only under the session-start lock rule.
The turn-end guard of a session that does not hold the helm stays quiet.
Do not repair supervision from that session.
Tell the captain which session now takes the helm, and that a waiting session runs `bin/fm-session-start.sh` once its attend command says the helm is its.

On `helm is yours`, run `FM_HOME="$FM_HOME" bin/fm-session-start.sh` once, then resume ordinary supervision.
Do not run that start before the attend command says so.

A non-zero exit leaves the helm where it was.
Report the script's message and do not stop supervision yourself, delete the lock, or start a second supervision cycle.

Handing the helm back is the same pair of commands in the other direction.
The session that wants the helm runs `attend`.
The session that holds it runs `handover --to` with that name.
