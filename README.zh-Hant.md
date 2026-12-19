<h1 align="center">firstmate</h1>
<p align="center">
  <a
    href="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-blue?style=flat-square"
    ><img
      alt="支援的平台"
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

<h3 align="center">只和一位代理程式溝通，由整個團隊交付。</h3>

<p align="center"><a href="README.md">English</a> · <a href="README.ar.md">العربية</a> · <a href="README.de.md">Deutsch</a> · <a href="README.es.md">Español</a> · <a href="README.fr.md">Français</a> · <a href="README.ja.md">日本語</a><br /><a href="README.ko.md">한국어</a> · <a href="README.pt-BR.md">Português (Brasil)</a> · <a href="README.ru.md">Русский</a> · <a href="README.vi.md">Tiếng Việt</a> · <a href="README.zh-CN.md">简体中文</a> · <strong>繁體中文</strong></p>

<p align="center">
  <img alt="firstmate - 只和一位代理程式溝通，由整個團隊交付" src="assets/banner.png" width="100%" />
</p>

把你想完成的事告訴一位代理程式。
它會幫你調度一支代理程式團隊，讓每位成員在獨立、乾淨的 Git 工作樹中工作，再把可供審查的提取要求交給你。

支援 macOS 和 Linux 上的 Claude Code、Grok、Pi、Oh My Pi、Codex、OpenCode、Cursor 和 Antigravity。

## 開始使用

```sh
git clone https://github.com/kunchenguid/firstmate && cd firstmate && claude
```

你需要 Git、已登入的 GitHub CLI（`gh auth login`），以及上面列出的任一代理程式。
大副會檢查其餘需求，缺少的項目會先徵得你的同意再安裝。

若要使用其他代理程式，請在同一個資料夾中執行 `grok --trust`、`pi` 或 `omp`。
Pi 會詢問一次是否信任這個資料夾，請選擇同意。
Codex、OpenCode、Cursor 和 Antigravity 各有一項[設定說明](docs/configuration.md#recommended-harnesses)。

你也可以把設定工作交給已經在用的代理程式：

```text
請複製 https://github.com/kunchenguid/firstmate，
確認 Git 和 gh 已安裝、gh 已登入，
再告訴我如何在該資料夾中啟動你。
```

## 為何使用

執行一位程式設計代理程式並不難。
但如果要同時做三件事，你就得在分頁之間來回切換：盯著各個工作階段、在儲存庫之間複製上下文，還得回想哪個終端機裡的測試失敗了。

firstmate 換了一種做法。
你只管和大副溝通，協調工作由它負責。

## 主要功能

- **單一對話** - 大副分派工作、追蹤到結束，只在確實需要你決策時才詢問。
- **看得見的團隊** - 每位成員在自己的 tmux 視窗或 Herdr 分頁中工作，你隨時都能介入。
- **平行作業互不干擾** - 每項工作都有自己的 [treehouse](https://github.com/kunchenguid/treehouse) 工作樹，所以在同一個儲存庫平行進行的工作不會混在一起。
- **不只交付程式碼，也能給出答案** - 你可以要求調查、計畫或稽核，並收到書面報告。
- **等待不消耗 token** - 指令碼會監看團隊，只有在需要處理事情時才喚醒大副。
- **重新啟動後仍可繼續** - 所有狀態都儲存在磁碟上，下一個工作階段會接續處理。

## 可存取的範圍

- 大副讀取你的專案；團隊成員在各自的工作樹中進行變更。
- 除非你為該專案啟用 `+yolo`，否則不會在未取得你同意的情況下合併提取要求。
- 預設都在你的電腦上執行，使用你已有的代理程式和訂閱。

不必安裝應用程式：這個儲存庫本身就是產品，內含代理程式應遵循的指示、技能和指令碼。

## 運作方式

```
      你（船長）
           │  要求、決策、「合併吧」
           ▼
     ┌───────────┐
     │ firstmate │
     └─────┬─────┘
   ┌───────┴───────┐
   ▼       ▼       ▼
成員    成員    成員     每位成員各有一個視窗和一個工作樹
   │       │       │
   ▼       ▼       ▼
提取要求、本機合併或書面報告
```

[架構文件](docs/architecture.md)說明監督機制、工作樹、專案模式、二副以及 Relay。

## 技能

| 指令 | 功能 |
| --- | --- |
| `/ahoy` | 回顧已發生的事，並帶你逐一處理尚未決定的問題 |
| `/bearings` | 簡要回報所有進行中工作的狀態 |
| `/afk` | 你離開時讓團隊繼續工作 |
| `/quiet` | 你在場時不將例行更新發到交談中 |
| `/stow` | 在重設工作階段之前儲存這次學到的內容 |
| `/lavish-url <url>` | 將網頁轉成可加註記的畫面，供團隊查看 |
| `/updatefirstmate` | 更新 firstmate 及其二副 |

Codex 使用 `$`，而不是 `/`。
[所有選項](docs/configuration.md#built-in-skills)。

## 文件

- [設定](docs/configuration.md)、[遠端二副](docs/remote-secondmates.md)、[Calm](docs/calm.md)、[語音](docs/voice-relay.md)、[警示](docs/wedge-alarm.md)、[用量提醒](docs/usage-warner.md)和[活動記錄](docs/fleet-ledger.md)
- 團隊的執行環境：預設使用 [tmux](docs/tmux-backend.md)，也支援 [Herdr](docs/herdr-backend.md)，實驗性支援 [Zellij](docs/zellij-backend.md)、[Orca](docs/orca-backend.md)、[Paradev](docs/paradev-backend.md)、[cmux](docs/cmux-backend.md)、[Paseo](docs/paseo-backend.md)、[Rex](docs/rex-backend.md)、[T3 Code](docs/t3code-backend.md)、[tern](docs/tern-backend.md) 和 [hc](docs/hc-backend.md)
- 維護者參考：[所有文件及其目標讀者](docs/documentation-audiences.md)

## 貢獻

歡迎貢獻：[CONTRIBUTING.md](CONTRIBUTING.md) 介紹了工作流程和測試。

## 授權條款

[MIT](LICENSE)

## Star 歷史

<a href="https://www.star-history.com/?repos=kunchenguid%2Ffirstmate&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
   <img alt="GitHub Star 數量變化圖" src="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
 </picture>
</a>
