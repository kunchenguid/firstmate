<h1 align="center">firstmate</h1>
<p align="center">
  <a
    href="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-blue?style=flat-square"
    ><img
      alt="Platform"
      src="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-blue?style=flat-square"
  /></a>
  <a href="https://x.com/kunchenguid"
    ><img
      alt="X"
      src="https://img.shields.io/badge/X-@kunchenguid-black?style=flat-square"
  /></a>
  <a href="https://discord.gg/Wsy2NpnZDu"
    ><img
      alt="Discord"
      src="https://img.shields.io/discord/1439901831038763092?style=flat-square&label=discord"
  /></a>
</p>

<h3 align="center">Talk to one agent. Ship with a crew.</h3>

<p align="center"><strong>English</strong> · <a href="README.ar.md">العربية</a> · <a href="README.de.md">Deutsch</a> · <a href="README.es.md">Español</a> · <a href="README.fr.md">Français</a> · <a href="README.ja.md">日本語</a><br /><a href="README.ko.md">한국어</a> · <a href="README.pt-BR.md">Português (Brasil)</a> · <a href="README.ru.md">Русский</a> · <a href="README.vi.md">Tiếng Việt</a> · <a href="README.zh-CN.md">简体中文</a> · <a href="README.zh-Hant.md">繁體中文</a></p>

<p align="center">
  <img alt="firstmate - talk to one agent, ship with a crew" src="assets/banner.png" width="100%" />
</p>

Tell one agent what you want done.
It runs a crew of agents for you, each in its own clean git worktree, and brings back pull requests ready for your review.

Works with Claude Code, Grok, Pi, Oh My Pi, Codex, OpenCode, Cursor and Antigravity, on macOS and Linux.

## Start

```sh
git clone https://github.com/kunchenguid/firstmate && cd firstmate && claude
```

You need git, the GitHub CLI signed in (`gh auth login`) and one of the agents above.
The first mate checks for everything else and offers to install it, after you approve.

Start a different agent in the same folder: `grok --trust`, `pi` or `omp`.
Pi asks once to trust the folder; say yes.
Codex, OpenCode, Cursor and Antigravity each need [one setup note](docs/configuration.md#recommended-harnesses).

Or hand the setup to an agent you already run:

```text
Clone https://github.com/kunchenguid/firstmate, check that git and gh are
installed and signed in, and tell me the command that starts you inside that
folder.
```

## Why

You can run one coding agent easily.
The moment you want three things done at once, you become a tab-juggler: babysitting sessions, copy-pasting context between repos, forgetting which terminal had the failing test.

firstmate flips the model.
You talk to the first mate, and it does the juggling.

## What you get

- **One conversation** - the first mate hands out the work, follows it to the end and asks you only for real decisions.
- **A crew you can watch** - every crewmate works in its own tmux window or Herdr tab, and you can step in at any time.
- **No collisions** - each task gets its own [treehouse](https://github.com/kunchenguid/treehouse) worktree, so parallel work on one repo stays apart.
- **Answers as well as code** - ask for an investigation, a plan or an audit and get a written report.
- **Waiting costs no tokens** - a script watches the crew and wakes the first mate only when something needs it. The watcher also reports [worker exits on supported backends](docs/architecture.md#event-driven-supervision).
- **Survives a restart** - all state is on disk, and the next session picks it up.

## What it may touch

- The first mate reads your projects; crewmates make the changes, each in a worktree.
- It never merges a pull request without your word, unless you turn on `+yolo` for that project.
- By default everything runs on your computer, with the agents and subscriptions you already have.

There is no app to install: this repository is the product, a folder of instructions, skills and scripts your agent follows.

## How it works

```
            you (the captain)
                  │  requests, decisions, "merge it"
                  ▼
           ┌─────────────┐
           │  firstmate  │
           └──┬───┬───┬──┘
              ▼   ▼   ▼
        crewmate crewmate crewmate     one window and one worktree each
              │   │   │
              ▼   ▼   ▼
   pull requests, local merges or written reports
```

[Architecture](docs/architecture.md) covers supervision, worktrees, project modes, second mates and Relay.

## Skills

| Say | What happens |
| --- | --- |
| `/ahoy` | Recaps what happened and walks you through open decisions |
| `/bearings` | Gives a short status of everything under way |
| `/afk` | Keeps the crew going while you are away |
| `/quiet` | Keeps routine updates out of the chat while you stay |
| `/stow` | Saves what this session learned before you reset it |
| `/lavish-url <url>` | Turns a web page into one you can mark up for the crew |
| `/updatefirstmate` | Updates firstmate and its second mates |

Codex uses `$` in place of `/`.
[All options](docs/configuration.md#built-in-skills).

## Docs

- [Configuration](docs/configuration.md), [remote second mates](docs/remote-secondmates.md), [Calm](docs/calm.md), [voice](docs/voice-relay.md), [alerts](docs/wedge-alarm.md), [usage warnings](docs/usage-warner.md) and the [activity ledger](docs/fleet-ledger.md)
- Where the crew runs: [tmux](docs/tmux-backend.md) by default, [Herdr](docs/herdr-backend.md), and experimentally [Zellij](docs/zellij-backend.md), [Orca](docs/orca-backend.md), [cmux](docs/cmux-backend.md), [Paseo](docs/paseo-backend.md), [Rex](docs/rex-backend.md), [T3 Code](docs/t3code-backend.md), [tern](docs/tern-backend.md) and [hc](docs/hc-backend.md)
- For maintainers: [every page and who it is for](docs/documentation-audiences.md)

## Contributing

Contributions are welcome: [CONTRIBUTING.md](CONTRIBUTING.md) has the workflow and the tests.

## License

[MIT](LICENSE)

## Star history

<a href="https://www.star-history.com/?repos=kunchenguid%2Ffirstmate&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
 </picture>
</a>
