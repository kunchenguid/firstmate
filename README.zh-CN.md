<h1 align="center">firstmate</h1>
<p align="center">
  <a
    href="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-blue?style=flat-square"
    ><img
      alt="支持的平台"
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

<h3 align="center">只和一个智能体沟通，由整支团队交付。</h3>

<p align="center"><a href="README.md">English</a> · <a href="README.ar.md">العربية</a> · <a href="README.de.md">Deutsch</a> · <a href="README.es.md">Español</a> · <a href="README.fr.md">Français</a> · <a href="README.ja.md">日本語</a><br /><a href="README.ko.md">한국어</a> · <a href="README.pt-BR.md">Português (Brasil)</a> · <a href="README.ru.md">Русский</a> · <a href="README.vi.md">Tiếng Việt</a> · <strong>简体中文</strong> · <a href="README.zh-Hant.md">繁體中文</a></p>

<p align="center">
  <img alt="firstmate - 只和一个智能体沟通，由整支团队交付" src="assets/banner.png" width="100%" />
</p>

把你想做的事告诉一个智能体。
它替你调度一支智能体团队，让每位成员在独立、干净的 Git 工作树中工作，再把可供审阅的拉取请求交给你。

支持 macOS 和 Linux 上的 Claude Code、Grok、Pi、Oh My Pi、Codex、OpenCode、Cursor 和 Antigravity。

## 开始使用

```sh
git clone https://github.com/kunchenguid/firstmate && cd firstmate && claude
```

你需要 Git、已登录的 GitHub CLI（`gh auth login`），以及上面列出的任意一个智能体。
大副会检查其余依赖，缺少的会先征得你同意再安装。

要使用其他智能体，在同一个目录中运行 `grok --trust`、`pi` 或 `omp`。
Pi 会询问一次是否信任此目录，请选择同意。
Codex、OpenCode、Cursor 和 Antigravity 各有一项[设置说明](docs/configuration.md#recommended-harnesses)。

你也可以让已有的智能体帮你完成设置：

```text
请克隆 https://github.com/kunchenguid/firstmate，
检查是否已安装 Git 和 gh、是否已登录 gh，
再告诉我在该目录中启动你的命令。
```

## 为什么用它

运行一个编程智能体并不难。
但如果要同时做三件事，你就得在标签页之间来回切换：盯着各个会话、在仓库之间复制上下文，还得回想哪个终端里的测试失败了。

firstmate 换了一种做法。
你只管和大副沟通，协调工作由它完成。

## 有哪些功能

- **只用一个对话** - 大副分派任务、跟进到结束，只在确实需要你决策时才来询问。
- **团队工作看得见** - 每位成员都有自己的 tmux 窗口或 Herdr 标签页，你可以随时介入。
- **并行工作互不干扰** - 每项任务都有独立的 [treehouse](https://github.com/kunchenguid/treehouse) 工作树，同一仓库中的并行工作也不会混在一起。
- **不只交付代码，也能给出答案** - 你可以要求调查、计划或审计，并收到书面报告。
- **等待不消耗 token** - 脚本监看团队，仅在有事需要处理时唤醒大副。
- **重启后可以继续** - 所有状态都保存在磁盘上，下一次会话会接着处理。

## 它可以访问什么

- 大副读取你的项目；修改由团队成员在各自的工作树中完成。
- 除非你为该项目启用了 `+yolo`，否则它不会未经你同意就合并拉取请求。
- 默认情况下，所有工作都在你的电脑上进行，使用你已有的智能体和订阅。

无需安装应用：这个仓库本身就是产品，包含智能体要遵循的指令、技能和脚本。

## 工作原理

```
      你（船长）
           │  请求、决策、「合并吧」
           ▼
     ┌───────────┐
     │ firstmate │
     └─────┬─────┘
   ┌───────┴───────┐
   ▼       ▼       ▼
成员    成员    成员     每位成员各有一个窗口和一个工作树
   │       │       │
   ▼       ▼       ▼
拉取请求、本地合并或书面报告
```

[架构文档](docs/architecture.md)介绍了监督机制、工作树、项目模式、二副以及 Relay。

## 技能

| 命令 | 功能 |
| --- | --- |
| `/ahoy` | 回顾已经发生的事，并带你处理尚未决定的问题 |
| `/bearings` | 简要汇报所有进行中的工作 |
| `/afk` | 你离开时让团队继续工作 |
| `/quiet` | 你在场时不把例行更新发到聊天中 |
| `/stow` | 在重置会话之前保存本次会话学到的内容 |
| `/lavish-url <url>` | 把网页变成可标注的视图，供团队查看 |
| `/updatefirstmate` | 更新 firstmate 及其二副 |

Codex 使用 `$`，而不是 `/`。
[所有选项](docs/configuration.md#built-in-skills)。

## 文档

- [配置](docs/configuration.md)、[远程二副](docs/remote-secondmates.md)、[Calm](docs/calm.md)、[语音](docs/voice-relay.md)、[告警](docs/wedge-alarm.md)、[用量提醒](docs/usage-warner.md)和[活动记录](docs/fleet-ledger.md)
- 团队的运行环境：默认使用 [tmux](docs/tmux-backend.md)，也支持 [Herdr](docs/herdr-backend.md)，实验性支持 [Zellij](docs/zellij-backend.md)、[Orca](docs/orca-backend.md)、[Paradev](docs/paradev-backend.md)、[cmux](docs/cmux-backend.md)、[Paseo](docs/paseo-backend.md)、[Rex](docs/rex-backend.md)、[T3 Code](docs/t3code-backend.md)、[tern](docs/tern-backend.md) 和 [hc](docs/hc-backend.md)
- 维护者参考：[所有文档及其目标读者](docs/documentation-audiences.md)

## 贡献

欢迎贡献：[CONTRIBUTING.md](CONTRIBUTING.md) 介绍了工作流程和测试。

## 许可证

[MIT](LICENSE)

## Star 历史

<a href="https://www.star-history.com/?repos=kunchenguid%2Ffirstmate&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
   <img alt="GitHub Star 数量变化图" src="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
 </picture>
</a>
