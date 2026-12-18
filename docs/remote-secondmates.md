# Remote second mates

This page covers how to set up, provision, run, and retire a second mate whose Firstmate home lives on another host.
It is for operators who run a remote second mate and for anyone checking its transport and safety behavior.

Remote second mates place a whole persistent Firstmate home on another SSH-reachable host.
The primary still owns routing and supervision, while the remote home owns its own projects, backlog, and workers.
Firstmate does not support placing an individual worker remotely or failing a remote route over to a local replacement.

## Find a topic

| Task | Start here |
| --- | --- |
| Prepare the primary and the remote host | [Prerequisites](#prerequisites) and [non-interactive tool contract](#non-interactive-tool-contract) |
| Check whether a host is ready, or repair it | [Readiness, repair, and the human steps](#readiness-repair-and-the-human-steps) |
| Create the route and the remote home | [Provision a route](#provision-a-route) |
| Launch, recover, message, and read a remote second mate | [Normal operation](#normal-operation) |
| Move queued work to the remote home | [Backlog handoff](#backlog-handoff) |
| Push configuration, relaunch, update, or retire | [Sync, update, and retirement](#sync-update-and-retirement) |
| Run the tests or a real-host smoke test | [Verification](#verification) |

## Where the remote agent runs

The remote second-mate agent itself runs on one of two session-provider backends, selected per launch.
[Launch selection and placement](#launch-or-recover) define the backend contract.
Provisioning checks any available supported backend; launch checks the selected one.
By default a Herdr route uses the shared `fm-remote` session; for isolated validation the host controller also accepts an explicit owned lab session, and its [`header`](../bin/fm-remote-secondmate-control.sh) owns the input and allowed names.
A route recorded under an `fm-lab-*` session resolves its predecessor and relaunches on that same recorded session instead of the default; such an endpoint answers only on the session it was recorded under, so the [relaunch contract](#relaunch-a-live-remote-second-mate) carries it into both host calls.
Every path that provisions or launches one refuses a host that is not ready for it.

- The code root's Herdr remote session is reserved for remote fleet work and must not be used for personal work; [launch placement](#launch-or-recover) identifies that session.
- The user's interactive Herdr session remains `default` and is not a remote-secondmate prerequisite.
- Herdr's remote-session server belongs to the host's own GUI login session rather than to the SSH connection.
  As a result, the agent's endpoint survives every disconnection the primary's supervision depends on.
- A remote Rex endpoint requires a persistent rex server started with `rex server start`, which is a detached daemon no SSH session owns.
  An ephemeral `rex server run --exit-empty` server exits when its last session or control connection disappears, so it can never satisfy remote readiness.
- [Rex's server-stop limits](rex-backend.md#active-limits) explain session restoration and agent recovery.
- Local second mates are unaffected and keep their ordinary backend and session selection.
  So do the workers a remote second mate supervises inside its own home.

## Prerequisites

### SSH access from the primary

1. Configure an SSH alias in the primary account's normal OpenSSH configuration.
2. Use ordinary public-key authentication, strict host-key verification, and a dedicated remote account where practical.
3. Do not enable agent forwarding for Firstmate.

`fm-on.sh` adds its own protections:

- On every call, it also disables agent forwarding, forwarding setup, and configured `SendEnv` patterns.
- It arms a bounded SSH connect timeout and dead-peer detection, so an unreachable or vanished host fails within a bounded window instead of hanging indefinitely.

Its [script header](../bin/fm-on.sh) owns the connect timeout and keepalive defaults and environment overrides.

### Remote clone and entrypoint

1. Clone Firstmate on the remote host at an absolute code-root path.
2. Expose that clone's fixed entrypoint on the account's non-interactive SSH `PATH`, for example:

```sh
mkdir -p ~/.local/bin
ln -s /absolute/path/to/firstmate/bin/fm-remote-entrypoint.sh ~/.local/bin/fm-remote-entrypoint.sh
```

The entrypoint accepts encoded argv for genuine executable `bin/fm-*.sh` files only.
It never accepts a shell command string.

### Doctor bootstrap over plain SSH

The readiness-owning doctor runs over this plain SSH bootstrap.
That lets read-only mode report worker gaps and lets `--fix` install or repair the worker.
The entrypoint authorizes that bootstrap in one of two ways:

- With normal git tracking when git resolves.
- With its pinned doctor digest when doctor must report that git itself is missing.

### The remote job worker

After setup, every other command goes through Firstmate's account-owned remote job worker.
Each such command takes these steps:

1. It verifies the worker.
2. It stages the encoded argv and stdin bytes.
3. It waits for its result.
4. It relays stdout, stderr, and the exit status separately.

On macOS the worker is `dev.firstmate.remote-job`, an Aqua-scoped LaunchAgent at `~/Library/LaunchAgents/dev.firstmate.remote-job.plist` with logs under `~/Library/Logs/`.
After that bootstrap, every non-doctor `fm-on.sh` target runs through that worker in the remote account's GUI session.
It never runs in the SSH process or a Herdr pane.
Linux uses the same queue and worker protocol without the Aqua-session requirement.
Linux ownership records use the clock-stable `/proc` starttime when it is available, because `ps` start times can drift on hosts such as WSL2 and would otherwise make a healthy worker look dead.
A pre-update worker whose lock still records bare `ps` lstart still verifies against that legacy rendering, so ensure does not treat the live owner as dead and pile another supervisor beside it; when the configured code root's identity is stale, the ordinary code-identity path stops that one worker and replaces it once.
[`bin/fm-remote-job-lib.sh`](../bin/fm-remote-job-lib.sh) owns the start identity format and the legacy comparison.
The [`fm-remote-job-worker.sh` header](../bin/fm-remote-job-worker.sh) owns dispatch cadence and the quiet-scan latency for work arriving after its post-activity burst.
Active-command and result waits use a separate sampling interval; the [`fm-remote-job-lib.sh` header](../bin/fm-remote-job-lib.sh) owns its defaults, overrides, and completion, cancellation, and timeout latency contract.

On macOS, worker repair serializes the replacement decision and LaunchAgent reload with other callers, including its bounded startup wait.
A live process tracked by launchd gets time to publish readiness even if the caller that started it disconnected before publication.
Reload waits for launchd to finish removing the old service before bootstrap, with at most 100 sleeps of 0.1 seconds plus command and scheduling time; a timeout fails the repair instead of bootstrapping during removal.
A verified lock owner running stale code or no longer tracked by launchd is stopped identity-safely before launchd starts the current worker.
If readiness remains stale while a verified current, launchd-tracked lock owner is alive, the command fails with `remote-job: ready heartbeat stale while verified worker lock owner is alive` rather than reloading that worker merely for the stale heartbeat.
The repair invariant is implemented in [`fm_remote_job_repair_launchagent`](../bin/fm-remote-job-lib.sh); heartbeat ownership and cadence are documented in the worker header above.

The independent heartbeat and live-owner check build on [Diabl0570's contribution](https://github.com/kunchenguid/firstmate/pull/6217), alongside [gearhead924's supervisor-multiplication work](https://github.com/kunchenguid/firstmate/pull/5851), addressing [remote reply reliability](https://github.com/kunchenguid/firstmate/issues/2921).

### Job lanes and preemption

The worker serves one lane per staged home:

- Jobs for the same home follow the staging-order contract owned by [`bin/fm-remote-job-lib.sh`](../bin/fm-remote-job-lib.sh).
- Different homes' lanes run concurrently, so one home's long job never delays another home's commands.

Within a home's lane, the worker preempts a running reply long-poll on its next queue check when any command other than another reply long-poll is queued for that home.
As a result, interactive commands and startup checks are never serialized behind a poll window.

`bin/fm-remote-job-lib.sh` owns that preemption contract.
It distinguishes preemption from a wait window that closes with no data:

- Only a genuinely quiet window proves channel freshness.
- Either outcome can re-arm without losing data.
- The parent's reply listener polls again under the same claim after either one, so a same-home command such as the per-cycle liveness probe never tears the listener down; [`bin/fm-procevent-remote-reply.sh`](../bin/fm-procevent-remote-reply.sh) owns that mapping.

### Cancelled and orphaned jobs

A caller cancels its job instead of abandoning it when, before the job completes, the caller disconnects or its caller-side wait expires:

- Cancelled queued work is skipped.
- Cancelled running work is stopped.
- The finalized record is cleaned up.

As a result, retries never convoy behind abandoned work.

A worker stops itself once its configured code root stops being a Firstmate checkout, so a worker started from a worktree cannot outlive that worktree.
`bin/fm-remote-job-reap-orphans.sh` clears any worker already left behind that way.
It never touches a worker whose checkout still exists.

### What the remote account must provide

- The remote account must provide the required toolchain, the selected worker runtime, the selected session backend, and credentials that work on that host.
- A [worker account pin](configuration.md#worker-account-pin-configclaude-account-configpi-account) for the second mate or its workers lives in the remote home's own configuration on that host.
- The origin URL named for each project must be reachable from the remote account, because projects are cloned on that host rather than copied from the primary.

## Non-interactive tool contract

Remote job execution never runs a login or interactive shell.
So `~/.profile`, `~/.bashrc`, and `~/.zshrc` never contribute to the job worker's runtime `PATH`.
The [`bin/fm-remote-job-lib.sh` header](../bin/fm-remote-job-lib.sh) owns the child environment contract and worker `PATH`.
It builds the `PATH` by filesystem discovery rather than by evaluating shell startup files.

### Worker PATH order

The authorized child sees these directories, in this order:

1. `<remote-root>/bin`.
2. A genuine account `~/.local/bin`.
3. The nvm default version bin.
4. asdf shims and install bins.
5. mise shims and install bins.
6. Nix directories.
7. Homebrew directories.
8. The system tail `/usr/bin:/bin:/usr/sbin:/sbin`.

The Nix and package-manager order after version-manager discovery is:

1. `~/.nix-profile/bin`
2. `/etc/profiles/per-user/<account>/bin`
3. `/run/current-system/sw/bin`
4. `/opt/homebrew/bin`
5. `/usr/local/bin`

Exact repeated entries are omitted.

### nvm version selection

Nvm selection follows the filesystem `alias/default` chain and chooses the highest matching installed semantic version.
When the alias is absent or has no installed match, it falls back to the highest installed semantic version.
An nvm `system` default adds no nvm version bin, so the later system directories provide Node.

### Symlinked directories

For the three Nix locations:

- A final `bin` symlink is resolved to its physical directory.
- A path reached through symlinked ancestors remains in its documented position.

Other final-component symlink directories, including `~/.local/bin`, are excluded.

### Stale Herdr clients

Because `~/.local/bin` precedes the package-manager directories, a stale self-updated `herdr` there shadows the one the account's login shell may resolve.
The Herdr adapter steps around a client the running server refuses, and `fm-remote-doctor.sh` names which client it selected ([`herdr-backend.md`](herdr-backend.md#client-selection)).

### How the entrypoint resolves git

The entrypoint resolves `git` only from the operator portion of the `PATH` (every discovered directory except `<remote-root>/bin`).
It does this before prepending `<remote-root>/bin` for the authorized child.
This has two consequences:

- A checkout-local `bin/git` cannot authorize an untracked command.
- A host with no operator `git` receives an install-or-wrapper diagnostic before command execution.

### Wrappers for version-managed tools

The filesystem discovery normally finds tools installed by nvm, asdf, or mise without starting their shell hooks.
When a required tool remains discoverable only through one of those managers, `fm-remote-doctor.sh --fix` may create a Firstmate-owned wrapper in `~/.local/bin` that executes its selected absolute target.
It never overwrites a wrapper or other file it does not own, and it never installs a package.
An operator can use the same wrapper shape when a tool needs a manual selection:

```sh
mkdir -p ~/.local/bin
cat > ~/.local/bin/tasks-axi <<'SH'
#!/usr/bin/env bash
tool_bin="$HOME/.nvm/versions/node/<selected-version>/bin"
PATH="$tool_bin:$PATH"
exec "$tool_bin/tasks-axi" "$@"
SH
chmod +x ~/.local/bin/tasks-axi
```

- Replace the placeholder with the remote account's selected nvm version.
- For asdf or mise, use the same shape with the selected version's absolute `bin` directory, one wrapper per tool the remote home actually needs.
- The wrapper must execute that absolute target rather than resolving its own name again through `~/.local/bin`.

## Readiness, repair, and the human steps

`bin/fm-remote-doctor.sh` is the single owner of what "ready for a remote second mate" means.

### Check a host

Check any host against it directly:

```sh
bin/fm-on.sh <secondmate-id|ssh-alias> fm-remote-doctor.sh
bin/fm-on.sh <secondmate-id|ssh-alias> fm-remote-doctor.sh --backend rex
```

`--backend` names the session backend to verify: `herdr`, `rex`, or `any`.
The default `any` resolves herdr when its CLI is present and rex otherwise, so a host offering both is verified for the default backend.
The launch path passes the launch's own selection, so the gate a launch passes is the gate for the backend it will use.

That run is read-only.
It takes these steps:

1. It prints the exact `PATH` its own entrypoint launch produced.
2. It executes its required-tool probe through the installed worker when one is available.
3. It reports where each required and optional tool resolved.
4. It then reports one line per readiness check.

Each gap carries one of two tags:

| Tag | Meaning |
| --- | --- |
| `fixable:` | `--fix` can close the gap. |
| `human:` | Only a person at that machine can close the gap. |

Every gap is followed by an `action:` line naming the exact step.
Any remaining gap exits non-zero.
A `note:` line, such as a Herdr server that herdr's saved SSH machines would refuse, also carries an `action:` line but is not a gap and never fails readiness.
The script's own header owns the full line protocol.

### Repair with --fix

`--fix` repairs only the automatable gaps; observe the Herdr concurrency restriction below before rerunning it:

```sh
bin/fm-on.sh <secondmate-id|ssh-alias> fm-remote-doctor.sh --fix
```

Over the plain SSH doctor bootstrap, it writes and reloads the applicable Firstmate-owned launch agents on macOS:

- `dev.firstmate.remote-job`.
- The code root's Herdr agent, resolved as described below.

Both are scoped with `LimitLoadToSessionType=Aqua` and bootstrapped in `gui/<uid>`.
The Herdr agent applies only to the herdr backend; a rex-verified host needs only the remote-job worker there.
The primary Firstmate code root keeps the `fm-remote` session and `dev.firstmate.herdr.fm-remote` launch-agent label.
The doctor records that root as the service owner, and a different code root on the same account receives a separate, root-derived Herdr session and launch-agent label.
[`bin/fm-remote-herdr-identity-lib.sh`](../bin/fm-remote-herdr-identity-lib.sh) owns that resolution, so readiness, launch, relaunch, and endpoint validation all name the same session for a code root.
A legacy service without an owner record is adopted only when its existing launch-agent guard proves the current root owns it; otherwise the doctor leaves it alone and reports the ownership gap.
An operator's `--fix` refuses to rewrite, reload, or restart a Herdr service owned by another code root, one whose owner cannot be proven, or one whose pane list shows live panes or cannot be read; it reports the service and its owner instead.
Readiness runs its unattended repair as `--fix --automatic`, which never stops, boots out, replaces, reloads, or takes over a running Herdr server or a loaded Herdr launch agent, because launchd can restart that server and a mate can create a pane in it at any moment.
It can record ownership, install and bootstrap an unloaded agent for a stopped server, or start a stopped server through an already matching loaded agent; destructive Herdr repairs remain operator actions.
A reload never force-restarts the freshly bootstrapped server.
The operator's explicit `--fix` keeps a residual risk that automatic readiness does not: its empty-pane proof is taken before it boots out, reloads, or authorizes the guard to take the session over, and nothing stops a mate from creating a pane in that window, so a pane created concurrently during its repair is closed.
Run an explicit `fm-remote-doctor.sh --fix` only when no mate is being launched, relaunched, or recovered on that account.
Under `--backend rex --fix`, the doctor starts the account's persistent Rex server only when none answers.
It never stops or restarts an answering Rex server, because a stop ends every process in that server's sessions, including unrelated work and sibling agents, and a restore brings back only shells.
An answering exit-empty server is reported as a human gap: at a time when nothing runs there, an operator runs `rex server stop` and then `rex server start` on that account, and rex stays not ready until then.
Because Rex starts a missing server as exit-empty, nothing else Firstmate runs for a remote second mate starts one: while no server answers, the remote endpoint state reads `unreadable`, and recovery waits for this repair to start the persistent server.

### How the Herdr launch agent starts its server

The Herdr agent runs [`bin/fm-remote-herdr-guard.sh`](../bin/fm-remote-herdr-guard.sh) through a shell in login mode with separate `-l` and `-c` arguments.
It resolves that shell in this order, so the server inherits the account's own environment:

1. The remote account's executable labeled Directory Services `UserShell`.
2. An executable `$SHELL`.
3. `/bin/sh`.

The `gui/<uid>` domain, not the login shell, is what gives that server and every pane it spawns the Aqua audit session and login-keychain access.
A server born in any other session cannot read the login keychain.
Every claude pane under such a server falls back to a stale plaintext credentials file and reports "Login expired".

### How the guard converges on one server

Herdr's own SSH remote attach starts a server born in another session when it finds none.
At boot, that server can win the configured session's socket, because sshd accepts connections before the login session exists.
The [guard's header](../bin/fm-remote-herdr-guard.sh) owns the startup decision table and one-shot operator authorization mechanism; the [repair safety rules above](#repair-with---fix) explain when takeover is allowed and its concurrency risk.
`KeepAlive={SuccessfulExit=false}` lets a successful guard exit rest instead of respawning against a held socket.
[`bin/fm-remote-herdr-owner-lib.sh`](../bin/fm-remote-herdr-owner-lib.sh) owns the birth markers it reads.

### Other repairs and limits

`--fix` also takes these actions:

- It starts the same workers directly on Linux.
- It recreates the `~/.local/bin/fm-remote-entrypoint.sh` symlink when it is absent.
  An existing link to another Firstmate checkout's entrypoint is accepted as is, because every call names its code root, so a second code root on the account never repoints the first one's link.
- It creates only Firstmate-owned required-tool wrappers that it can prove resolve to a version-manager target.
  It stops after one harness satisfies the at-least-one requirement, which is the harness line of the [required remote tools](#required-remote-tools).

Its limits:

- It never installs packages or overwrites a non-Firstmate file at a reserved wrapper path.
- Each dedicated Herdr launch agent owns only its code root's remote-secondmate server.
  It does not inspect, rewrite, start, stop, or require the user's interactive `default` session or its `dev.firstmate.herdr` launch agent.
- It re-derives every check from the host afterwards, so what it prints is the state after the repair rather than the intent of one.

### Steps only a person can take

These steps are never automated and are always reported rather than silently attempted, because SSH cannot create a GUI session from nothing:

- The first console login on that Mac, and automatic login in System Settings > Users & Groups when the machine runs headless and must come back on its own after a reboot.
- FileVault, which holds a reboot at pre-boot authentication before any login session exists.
- Installing any missing required tool that no safe wrapper can resolve.
- Each worker runtime's own `/login`, and any keychain password prompt that login needs.

Firstmate never writes an auto-login password, never changes FileVault, and never stores an account password.
A file at `~/.local/bin/fm-remote-entrypoint.sh` that is not Firstmate's own symlink is reported for the operator to inspect and is never overwritten.

### Required remote tools

| Requirement | Tools |
| --- | --- |
| Always required | `git`, `jq`, the selected backend's CLI (`herdr` or `rex`), compatible `tasks-axi`, and `treehouse` |
| At least one of | `claude`, `codex`, `opencode`, `pi`, `pi-signed`, `grok`, `kimi`, or `omp` |
| Additionally required on macOS | `lsof`, so the doctor and guard can prove which process owns the session socket |

## Provision a route

1. Create and fill the normal secondmate charter first.
2. Then run:

```sh
bin/fm-remote-home-seed.sh <id> <ssh-alias> <remote-root> <remote-home> {<project>[=<origin-url>]...|--no-projects}
```

| Argument | Meaning |
| --- | --- |
| `<remote-root>` | The remote Firstmate code clone that supplies tracked scripts. |
| `<remote-home>` | A separate absolute path for the persistent secondmate home that must not overlap the code root. |

### Project origins

Name each project's origin as `<project>=<origin-url>`.
Resolve the concrete origin from any of these sources rather than imposing one URL template:

- The captain.
- The project registry.
- An existing clone anywhere.
- The forge.
- An explicit paste.

Seeding a project this machine has never cloned needs no clone under `projects/`, no `no-mistakes` initialization here, and no fleet sync first.
A bare `<project>` is still accepted when this machine happens to have `projects/<project>`.
That clone's configured origin is then read instead of being retyped.

### Origin validation

[`bin/fm-project-origin-lib.sh`](../bin/fm-project-origin-lib.sh) owns which URLs are accepted.
It decides on structure and safety alone, so no forge, domain, or host is privileged and a self-hosted server works exactly as a hosted one does.
The primary validates every resolved origin before transport, and the receiving host validates it again before cloning.

### Delivery mode

The project's registered delivery mode still comes from this machine's `data/projects.md`.
So each of these projects is refused rather than provisioned:

- An unregistered project.
- A `local-only` project.
- A project whose registry entry does not resolve to a delivery posture at all.

### What the seed does

The seed takes these steps:

1. It records `host:`, `root:`, and `home:` in `data/secondmates.md`.
2. It gates the host on readiness.
3. It sends a bounded manifest.
4. It lets the remote host clone its own Firstmate home and project origins.

It does not copy project trees or the primary process environment.
In the primary home, its durable registration effects are limited to that route and the charter brief under `data/<id>`.
Launch records are created only when the secondmate is launched.

### The seed's readiness gate

The seed uses [`bin/fm-remote-readiness-lib.sh`](../bin/fm-remote-readiness-lib.sh)'s check, automatic repair, and read-only recheck gate.
The [repair safety rules](#repair-with---fix) distinguish unattended repairs from gaps requiring an operator; older doctors that cannot accept safe automatic repair are left not ready rather than retried with unrestricted `--fix`.
When a host stays red, the seed prints the doctor's remaining gaps and their operator steps, restores the registry, and creates nothing on the remote host.

### Failure and rollback

A known provisioning failure rolls back the new route.
A new remote home is published only after its checkout is complete, so removing the public path during cloning cannot interrupt the clone.
If a competing home appears before publication, provisioning fails and leaves that home intact.
SSH exit 255 preserves the route, because remote completion is unknown and must be reconciled on the same host.

### The parent record

Seeding also writes a durable `.fm-secondmate-parent` record next to the home's `.fm-secondmate-home` identity marker.
That record names this home's route to its parent as `local` or `remote`.
The promised-public-reply subsystem is same-filesystem by construction, so a remote route can never carry a delegated public-reply promise.
`bin/fm-teardown.sh`'s cleanup gate reads this record to treat a remote parent as out of scope rather than an unresolved binding.

### Local and remote routes together

Local secondmates keep the existing route form and need no migration.
A fleet may contain local and remote routes together.
Use `bin/fm-home-seed.sh validate` to validate either form.

## Normal operation

### Launch or recover

Launch or recover the remote second mate with the same command used for a local route:

```sh
bin/fm-spawn.sh <id> --secondmate
```

The primary then takes these steps:

1. It resolves the verified secondmate harness and optional model and effort.
2. It runs the same readiness gate the seed runs, gated on the selected backend.
3. It transfers the inherited-material allowlist.
4. It asks the remote host to launch on that backend.

A new route defaults to Herdr; pass `--backend rex` to select Rex.
Without an explicit backend, a later launch or liveness recovery preserves the parent's recorded `remote_backend`; legacy records without that field use Herdr.
An existing endpoint on a different backend is refused rather than migrated.
Placement is per backend:

- Herdr: all remote secondmates of one code root on a host share that root's remote session, `fm-remote` for the account's primary root, and retain separate `2ndmate-<id>` workspaces inside it.
- Rex: each remote secondmate home gets its own `2ndmate-<id>-<hash>` session on the host's persistent personal rex server, the same placement rule a local secondmate home uses.

### Refused and unsupported launches

- An explicit request for any backend other than herdr or rex is refused rather than honored, and the remote host refuses one too.
- An existing remote endpoint recorded outside its backend's contract - a Herdr session other than the one its caller expects (its code root's remote session, `fm-remote` for the account's primary root, or the owned `fm-lab-*` session its route records), or a Rex route whose recorded server is not a local `unix://` endpoint - is classified as unverified and left untouched.
  Launch, liveness recovery, and control refuse it until an operator explicitly migrates it, instead of attempting a live cutover; only the calls that carry the recorded session, the [relaunch contract](#relaunch-a-live-remote-second-mate) and retirement, reach a lab route.
- A Rex launch reply is judged on its own route metadata whatever endpoint the host already records: a server other than a host-local `unix://` endpoint, or a target whose session half is not the reported session, fails as a route refusal at admission, before the launch can be treated as one whose completion is unknown, and the recorded route is preserved.
- A launch after a host has drifted out of readiness fails with the doctor's own gap text instead of leaving a half-created endpoint.
- Raw launch commands are not accepted for remote secondmates.
- Backends that already refuse secondmate launch, currently Orca, cmux, and paseo, remain unsupported on the remote host.

### Liveness recovery

Startup liveness recovery uses this same command when the shared recovery owner authorizes replacement.
So recovery passes the same readiness gate rather than a weaker one.

The watcher's liveness tick uses the same [`bin/fm-secondmate-liveness-lib.sh`](../bin/fm-secondmate-liveness-lib.sh), whose header owns generation-bound authorization, read-only remote probes, and refusal to replace an uncertain remote locally.

### Inventory reconcile for markerless routes

A persistent remote route's parent metadata intentionally has no local spawn-generation marker.
It identifies the route by its recorded host instead.
The Bearings inventory-reconcile hook therefore handles these markerless routes as follows:

- It accepts them.
- It revalidates the sampled host at delivery.
- It refuses a route that changed hosts.

[`fm-secondmate-reconcile.sh`](../bin/fm-secondmate-reconcile.sh) owns the exact cooldown, identity, and reporting contract.

### Send a routed request

Send routed requests normally:

```sh
FM_HOME=<primary-home> bin/fm-send.sh fm-<id> '<request>'
```

The [`fm-send.sh` header](../bin/fm-send.sh) owns the exact delivery-status contract.
A routed request is delivered as a durable record in the remote home's steering inbox plus a best-effort doorbell, a constant line rung into the terminal.
It is never delivered by typing the payload into the pane.
Exit 0 means the record durably exists.

### Retries and safe resends

Every remote transport attempt is bounded by `FM_SEND_REMOTE_BUDGET`.
The `fm-send.sh` header owns the setting's default and validation contract.

| Outcome | Retry behavior |
| --- | --- |
| Unconfirmed SSH transport (exit 255) | Retried identically once. |
| Budget expiry | Not retried, because completion is unknown. |

Either outcome preserves this ordinary reply-bearing request's pending-reply expectation for the record that may have landed.

If delivery remains unconfirmed, only the exact `FM_PENDING_REPLY_EXISTING_CORR=<id>` resend command printed by `fm-send` is safe to run later.
That command preserves the request body and lets the remote enqueue deduplicate onto the same record.
A plain rerun mints a different correlation and is not idempotent.
When deduplication finds that the worker already moved the matching record into `handled/`, the resend exits successfully without ringing the doorbell again.

### Swallowed doorbells

The remote host runs no doorbell re-ring ladder of its own.
A swallowed doorbell for an ordinary reply-bearing request surfaces through the parent's pending-reply recovery and escalation.
Its recovery request rings the doorbell again when it is enqueued.
A fire-and-forget record, such as a reconcile ask, gets its single retry ring only on the local plane, and only when `config/wait-no-turns` is present: the remote steer leg owes no re-ring, so a swallowed remote doorbell for one waits for the next ring into that inbox, and a remote-side retry is known follow-up scope.

### Remote reads

`fm-peek.sh` and `fm-crew-state.sh` route remote-secondmate reads to the endpoint's host instead of consulting local worktree or backend state.
An unreachable or unreadable remote read is unknown, not evidence that the endpoint is dead.

### Replies and the parent channel

Marked requests keep the existing correlation contract.
The remote charter appends replies to `state/parent-replies.status` in the remote home.
The remote home's own outcome publishers append there too, through the channel contract in `bin/fm-parent-channel-lib.sh` ([secondmate-parent-channel.md](secondmate-parent-channel.md)).
The remote charter also names its steering inbox as `state/parent-route/<id>.inbox` in the remote home.
That inbox is the record surface the routed transport writes to, so a steer never lands on a parent-home path the remote host cannot reach.

### How remote lines are mirrored

A process-event source takes these steps:

- It performs a non-destructive, cursor-anchored delta read.
- It fetches the documents a line explicitly offers through the confined reader.
- It mirrors content-bearing lines into the primary status channel.
- It does not carry blank separators.

A failed remote delta read or non-schema remote output is discarded before capture, so it emits no result, leaves the cursor unchanged, and keeps the source registered for retry and liveness recovery.
The listener holds its claim across an empty wait and across a delta it re-arms, so a line appended during either is collected without waiting for the next supervision cycle.
The [`fm-remote-delta-read.sh` header](../bin/fm-remote-delta-read.sh) owns snapshot sampling and its line-visibility and wait-window latency contract.
It stops when that registration is retired, the registered command changes, or the home's owner lease lapses.
`bin/fm-procevent.sh` owns the generic relisten rule, and `bin/fm-procevent-remote-reply.sh` owns this adapter's answer.

Only a structured `report=data/....md` pointer offers a document.
A bare path inside prose is a mention.
So writing about a document, including one the mate has not created yet, never asks this channel to fetch it.

The adapter cleans up ingest staging, in-flight document-fetch, and source-read temporary files after normal handling, continuity breaks, payload validation failures, and SIGTERM during a fetch or source read.
The focused cleanup regression is in [`tests/fm-remote-reply.test.sh`](../tests/fm-remote-reply.test.sh).

### Replay identity

Each normalized source line, before its delivered `report=` pointers are rewritten, is the replay identity.
Once committed, that identity prevents an ingestion retry or whole-log recapture from appending a second spelling when document availability changes.
Its record survives reply-adapter retirement alongside the parent status stream.

For lines mirrored before this source-line record existed, exact mirrored bytes remain the compatibility fallback.
The first whole-log recapture after upgrading can therefore append one duplicate, in the original source spelling, for a legacy line whose bare `data/*.md` mention was previously fetched and rewritten.
If that line was a since-resolved decision, the duplicate can read as reopening it.
Recording that source line prevents another duplicate on later recaptures.

### Status, decisions, and correlation

The channel carries the mate's status and decision model.
An uncorrelated progress line and a newly raised `needs-decision` travel the same path as a correlated answer, and reach the parent's open-decision fold identically.
Correlation is a per-line property that settles a pending request.
It is never a gate on the stream, so no single line can stop or wedge the relay or hold the cursor back.

### Transport normalization

| Bytes | Result |
| --- | --- |
| NUL, every other C0 control except tab and newline, and DEL | Transport normalization rewrites them to `?`. |
| Printable ASCII and all high bytes, including UTF-8 | They pass through unchanged. |

### When an offered document cannot be fetched

If the confined remote reader cannot deliver an offered document, the channel fails open instead of stalling the stream:

- The mate's line is mirrored with its original pointer.
- The cursor still advances.
- The adapter appends one unkeyed note carrying the reader's own reason.

That note never enters the open-decision fold, because the reader cannot tell a report that is still being written from one that will never exist.
A decision raised on that ambiguity could stand open describing a transfer that later succeeded.

A refused document is not re-attempted automatically.
It stays on the remote, and a later structured offer of the same path fetches it.
An SSH exit status of 255 while fetching a referenced document leaves the delta uncommitted for the process-event runner's normal retry, because remote completion is unknown.

### Reply settlement

The process-event runner applies each captured delta through this adapter as soon as it is captured.
So a mirrored reply reaches the primary status channel without depending on the wake handler running the adapter itself.
A mirrored line that carries a correlation token settles the pending-reply record only when the mate it came from is the task that request was sent to.
Another mate echoing the token leaves it open.
A settled record also closes that request's own open escalation decision.

A remote reply reaches the primary only through this asynchronous mirror.
Because of that, the primary treats a missing correlated report as a missed report only once the mirror has been read through the end of the remote log after that turn ended.
A remote mate that did answer is therefore never asked to repost while its answer is still in flight.
A genuinely missing answer still gets exactly one repost once the mirror is known to be current.

The [process-to-event operating contract](configuration.md#process-to-event-sources-stateprocevent) owns automatic application, one-announcement replay deduplication, and the unhandled fallback path.

### Source log continuity

The source log is never truncated or consumed.
A shortened or changed prefix stops the relay and surfaces a continuity failure instead of silently resetting the cursor.

The failure appends one `blocked` line to the parent status stream, which opens a decision.
The line records the reason, the reader position (the cursor offset and the first 12 characters of the prefix hash), and the retirement count (how many times the route has been retired).
Reading the same break again, with the cursor where it was and the count unchanged, appends nothing.
A later break at a different reader position, or after another retirement, appends a new `blocked` line and opens the decision again.
A line written before that position was recorded does not match, so the next break appends the new line once.

### SSH exit 255 and unavailable homes

An SSH exit status of 255 always means transport failure or unknown remote completion.
The underlying `fm-on` transport never retries automatically, but `fm-send` retries its correlation-preserving steering-inbox leg exactly once.
Semantic callers preserve the route or pending request:

- An operation that is not idempotent requires same-host reconciliation rather than a blind resend.
- An unconfirmed steer may be retried only through the correlation-preserving command described above.

An unavailable remote home is projected as unknown and is never replaced by a local second mate.

## Backlog handoff

Move already-judged queued work with the normal command:

```sh
bin/fm-backlog-handoff.sh <id> <item-key>...
```

For a remote route, the handoff takes these steps:

1. `tasks-axi mv` first moves the dependency-closed set atomically from the primary backlog into `data/handoff/<id>.outbox.md`.
2. The outbox is then copied to the remote handoff scratch directory.
3. `fm-backlog-receive.sh` atomically ingests every destination-absent key (a key the remote backlog does not already hold) under the remote backlog's own lock.

The [`bin/fm-backlog-handoff.sh`](../bin/fm-backlog-handoff.sh) header owns remote outbox release after receipt and stable wake-correlation retry behavior.
Bootstrap retries pending outboxes and wakes, and emits `SECONDMATE_HANDOFF:` only when an outbox remains.
There is no two-phase journal and no additional tasks-axi release requirement.

## Sync, update, and retirement

### Inherited-material transfer

Locked startup convergence and `bin/fm-config-push.sh` transfer only the declared inherited-material allowlist.
The receiver accepts only the items its own remote Firstmate code root declares, so a remote secondmate must run code at least as new as its primary before the primary pushes newly declared inherited material it actually has: an older receiver refuses a present `config/t3code-instances`, and the remaining items of that push are skipped.
When the primary does not have a newly declared item, the older receiver's refusal of its `absent` record counts as `unchanged` and the push continues, so a home that never configures `config/t3code-instances` converges as before.
That item still costs one extra `absent` call on every inheritance push to a remote secondmate, on every home, including one that never selects `config/backend=t3code`: the remote job worker runs one home's commands one after another, and the lifecycle test legs that push inheritance measure about 5-12% slower; an older remote code root tolerates the call as above.
Lost or restored sender counters recover automatically before inherited material is sent, without relaxing the receiver's rejection of delayed older writes or same-generation conflicting payloads.
Malformed or unreadable generation state stops the push before inherited payloads change.
Counter recovery requires a receiver that supports the generation query, so synchronize an older receiver's code before relying on recovery.
The [`fm-remote-inherit-push.sh`](../bin/fm-remote-inherit-push.sh) header owns generation negotiation, transaction locking, and the compatibility fallback that keeps ordinary pushes to older receivers working.
The synthetic transport regression is [`fm-remote-inherit-generation.test.sh`](../tests/fm-remote-inherit-generation.test.sh).
The [`secondmate-provisioning` skill](../.agents/skills/secondmate-provisioning/SKILL.md#charter-and-seed) owns the placement-specific re-read contract, including changed transfers, unchanged retries, and partial or unknown completion.

### Relaunch a live remote second mate

A live remote second mate is restarted with `relaunch`, which runs the ordinary [control plane](agent-control.md) on that host.
The endpoint record there was written by a host-local launch and carries no remote placement.
So the transaction, its checkpoint, and its postconditions are the local ones.

The primary passes `<harness> <model|default|-> <effort|default|->` explicitly, using `default` when an axis has no parent pin.
It passes them explicitly because `config/secondmate-harness` is not inherited into a second mate's home, and the file on that host belongs to a different home.
Letting the far side re-resolve it would silently move the mate onto another runtime.
SSH exit 255 leaves completion unknown and the route preserved, exactly as every other verb here.
Move a live remote second mate onto a newly pinned harness, model, or effort with [`bin/fm-remote-secondmate-relaunch.sh`](../bin/fm-remote-secondmate-relaunch.sh) rather than calling `relaunch` through `fm-on.sh` directly: the wrapper reads the confirmed identity back from the host's endpoint record and republishes the registering parent's route metadata to match.
The [fleet seat contract](configuration.md#fleet-seat-pools-configfleet-seats) owns the parent-accounting prerequisite, including nested remote routes.
[`bin/fm-secondmate-restart.sh`](../bin/fm-secondmate-restart.sh)'s header owns persistence-gated restart and the re-read fallback when the original incarnation cannot safely be replaced.
A remote mate provisioned before `remote_spawn_gen` was recorded stays nudge-only during updates until one manual relaunch through `bin/fm-remote-secondmate-relaunch.sh` writes that generation into the primary's record.
A relaunch replaces the generation the host's own record names, so a replacement that reached the host but was cancelled before it confirmed a startup still becomes the predecessor, while a launch that never reached the host leaves the older generation in place.
The wrapper's header and [`bin/fm-remote-secondmate-control.sh`](../bin/fm-remote-secondmate-control.sh)'s header own the operation token and host outcome mechanics.

### Firstmate code convergence

Session start and every remote launch converge the persistent remote home on the primary's own default-branch commit rather than on the Firstmate copy that host keeps.
The [`secondmate-provisioning` skill](../.agents/skills/secondmate-provisioning/SKILL.md) owns the guarded convergence contract, including the distinct `/updatefirstmate` behavior, and [`bin/fm-remote-secondmate-control.sh`](../bin/fm-remote-secondmate-control.sh) owns the commit-import mechanics.
Neither session start nor launch moves the host's own Firstmate copy.
An unsafe or unavailable target is reported and left untouched.
A completed sync reports which watched instruction paths its advance changed.
The primary needs that fact because it cannot diff a checkout it cannot read.
It uses the fact to decide whether the running remote agent must be replaced to actually reload.

### Retire a remote second mate

Retire a remote second mate with the normal guarded command:

```sh
bin/fm-teardown.sh <id>
```

Retirement is executed on the configured host.
It refuses while any of these holds:

- The remote home has child work.
- The primary has an unfinished backlog outbox.
- A routed reply remains unresolved.

Herdr retirement closes only the retiring secondmate's panes or `2ndmate-<id>` workspace in that route's recorded session - its code root's remote session (`fm-remote` for the account's primary root), or the owned `fm-lab-*` session it was recorded under - never the shared session or a sibling's workspace or panes.
Retirement carries the recorded lab session into the host call, and both a pending retry and a completed replay must name the session the route was recorded under; evidence written for another session refuses instead of reconciling.
Rex retirement follows the [recorded-block and empty-session cleanup contract](rex-backend.md#cleanup-and-the-absence-proof), never stopping the shared server.
SSH exit 255 preserves both the route and local records because completion is unknown.
The [fleet seat contract](configuration.md#fleet-seat-pools-configfleet-seats) owns counted-generation retention during retirement.
If accounting fails after host retirement, the primary retains its route and local records for reconciliation; the remote home may already be removed.
A retry for the same generation replays the host's retained destruction result, including a lost-slot exit, without touching a successor at the reused home path.
A retry that finds the home still present without a parent-route record proving it belongs to that generation refuses instead of removing it.
Before the host removes anything it publishes a durable pending record for that exact generation and route; a record that cannot be published refuses the retirement, so no home is deleted behind evidence that could never be produced.
Both seed commands refuse that id while the owning home still holds its retirement evidence, so a retry never races a fresh route or home at the reused id.
A retirement interrupted after the home is gone republishes its evidence from that pending record on the same generation's retry, after proving the recorded endpoint absent again.
The primary retains matching evidence before local cleanup so cleanup or accounting failures can resume without another host retirement.
`--force` remains the explicit discard path and requires the same captain authority as local secondmate discard.

No generic remote delete or write surface exists:

- Remote file transfers are confined to inherited allowlist files and backlog handoff scratch files; lifecycle commands own their operational records.
- Remote home removal is reachable only through guarded secondmate retirement.

## Verification

### Portable tests

The portable tests use these pieces:

- The real entrypoint protocol.
- Real git repositories.
- A deterministic SSH boundary.
- Stateful host-local Herdr and Rex CLI fixtures.
- A controlled account fixture for the readiness gate.

[`fm-remote-job-launchagent.test.sh`](../tests/fm-remote-job-launchagent.test.sh) exercises the real worker with stubbed asynchronous `launchctl`, covering slow claim sweeps, missing readiness recovery during a sweep, stale readiness without reload, concurrent repair, untracked owners, interrupted repairs, and asynchronous service removal before bootstrap.
The lifecycle test covers seeding a registered project that this machine has never cloned.
It asserts that the local project tree is unchanged afterwards.
It carries Bitbucket, self-hosted, and scp-like origins through to the remote clone.
The portable tests run with these commands:

```sh
bin/fm-test-run.sh tests/fm-on.test.sh
bin/fm-test-run.sh tests/fm-send-remote-delivery.test.sh
bin/fm-test-run.sh tests/fm-secondmate-reconcile.test.sh
bin/fm-test-run.sh tests/fm-peek-remote.test.sh
bin/fm-test-run.sh tests/fm-crew-state.test.sh
bin/fm-test-run.sh tests/fm-remote-job.test.sh
bin/fm-test-run.sh tests/fm-remote-job-claim-reap.test.sh
bin/fm-test-run.sh tests/fm-remote-job-claim-retention.test.sh
bin/fm-test-run.sh tests/fm-remote-job-launchagent.test.sh
bin/fm-test-run.sh tests/fm-remote-transport-lanes.test.sh
bin/fm-test-run.sh tests/fm-remote-doctor.test.sh
bin/fm-test-run.sh tests/fm-remote-herdr-guard.test.sh
bin/fm-test-run.sh tests/fm-remote-herdr-identity.test.sh
bin/fm-test-run.sh tests/fm-project-origin.test.sh
bin/fm-test-run.sh tests/fm-secondmate-sync.test.sh
bin/fm-test-run.sh tests/fm-remote-reply.test.sh
bin/fm-test-run.sh tests/fm-remote-backlog-handoff.test.sh
bin/fm-test-run.sh tests/fm-remote-secondmate-lifecycle-e2e.test.sh
bin/fm-test-run.sh tests/fm-remote-secondmate-omp.test.sh
bin/fm-test-run.sh tests/fm-remote-secondmate-trace-context.test.sh
bin/fm-test-run.sh tests/fm-remote-generation.test.sh
bin/fm-test-run.sh tests/fm-remote-seat-adoption.test.sh
bin/fm-test-run.sh tests/fm-teardown-remote-finalization.test.sh
```

### What the portable tests cannot prove

The doctor performs these account-level checks, and they are only ever exercised against fixtures here:

- A real Aqua login session.
- A real `launchctl` domain.
- A real herdr server.

So the readiness gate's behavior on a genuine Mac remains an operator-run smoke test.
The audit-session facts the guard relies on are recorded with their commands in [runtime backend verification](verification/runtime-backends.md#fm-remote-server-birth-and-login-keychain-access).

### Read-only post-deploy turnover check

After the updated worker has started through an independently authorized deployment, observe it on the remote Mac under normal traffic for at least two hours.
Use a console shell or plain SSH as the worker account, not `fm-on.sh` or the remote entrypoint: those paths can repair the worker and invalidate a read-only observation.
Do not run doctor `--fix`, signal a process, change the queue or readiness timestamps, or invoke any mutating `launchctl` verb during this check.
Run this Bash sampling loop on that Mac; it only reads service and process records and the existing state files:

```bash
label=dev.firstmate.remote-job
state="$HOME/.firstmate/remote-job"
for ((sample=0; sample<=120; sample++)); do
  date -u '+%Y-%m-%dT%H:%M:%SZ'
  service=$(launchctl print "gui/$(id -u)/$label") || break
  printf '%s\n' "$service" | awk '
    $1 == "pid" || $1 == "runs" || ($1 == "last" && $2 == "exit")
  '
  pid=$(printf '%s\n' "$service" | awk '$1 == "pid" && $2 == "=" {print $3; exit}')
  case "$pid" in ''|*[!0-9]*) printf 'No tracked worker PID\n'; break ;; esac
  ps -p "$pid" -o pid= -o lstart= -o command=
  printf 'lock PID: '; cat "$state/worker.lock/pid"
  printf 'ready PID: '; cat "$state/worker.ready"
  mtime=$(stat -f %m "$state/worker.ready") || break
  printf 'ready age: %ss\n' "$(( $(date +%s) - mtime ))"
  [ "$sample" -eq 120 ] || sleep 60
done
```

Confirm the timestamps span at least two hours, every sample has the same tracked PID and process start time, and both recorded PIDs match that tracked worker.
Confirm launchd's `runs` count does not increase and readiness stays within the freshness bound implemented by [`fm_remote_job_probe`](../bin/fm-remote-job-lib.sh).
A PID/start-time change or increased run count is turnover; a missing service, failed read, stale heartbeat, host reboot, or missing run counter prevents a clean no-turnover verdict.
Minute samples alone cannot prove that readiness never stalled between samples, so retain the existing service logs and any stale-ready diagnostics alongside the observations.
Keep dated output, the deployed commit, and the result in deployment or PR evidence rather than claiming a measured result from the portable fixtures.

### Real-host smoke test

For a real-host smoke test:

1. Provision a disposable remote account and project.
2. Run the doctor and its repair against that account.
3. Launch the second mate.
4. Send one marked request.
5. Verify its correlated reply and structured fleet projection.
6. Simulate an unreachable host to confirm unknown-without-failover behavior.
7. Retire only after the remote queue is empty.

The deterministic suite is automated.
Real-host validation is still an operator-run smoke test and is not claimed by the repository tests.
