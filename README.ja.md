<h1 align="center">firstmate</h1>
<p align="center">
  <a
    href="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-blue?style=flat-square"
    ><img
      alt="対応プラットフォーム"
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

<h3 align="center">話す相手は一人。届けるのはチーム。</h3>

<p align="center"><a href="README.md">English</a> · <a href="README.ar.md">العربية</a> · <a href="README.de.md">Deutsch</a> · <a href="README.es.md">Español</a> · <a href="README.fr.md">Français</a> · <strong>日本語</strong><br /><a href="README.ko.md">한국어</a> · <a href="README.pt-BR.md">Português (Brasil)</a> · <a href="README.ru.md">Русский</a> · <a href="README.vi.md">Tiếng Việt</a> · <a href="README.zh-CN.md">简体中文</a> · <a href="README.zh-Hant.md">繁體中文</a></p>

<p align="center">
  <img alt="firstmate - 一人のエージェントに話しかけ、チームで成果を届ける" src="assets/banner.png" width="100%" />
</p>

やってほしいことを、一人のエージェントに伝えます。
そのエージェントがチームを動かし、各メンバーが独立したクリーンな Git ワークツリーで作業して、レビューできる状態のプルリクエストを届けます。

macOS と Linux で、Claude Code、Grok、Pi、Oh My Pi、Codex、OpenCode、Cursor、Antigravity に対応します。

## はじめる

```sh
git clone https://github.com/kunchenguid/firstmate && cd firstmate && claude
```

Git、サインイン済みの GitHub CLI（`gh auth login`）、上記のいずれかのエージェントが必要です。
ファーストメイトは残りの要件を確認し、不足しているものがあれば、あなたの承認を得てインストールします。

別のエージェントを使うには、同じフォルダーで `grok --trust`、`pi`、`omp` のいずれかを実行します。
Pi はフォルダーを信頼するか一度だけ尋ねるので、承認してください。
Codex、OpenCode、Cursor、Antigravity にはそれぞれ[セットアップ上の注意点](docs/configuration.md#recommended-harnesses)があります。

すでに使っているエージェントにセットアップを任せることもできます。

```text
https://github.com/kunchenguid/firstmate をクローンし、Git と gh
がインストール済みで、gh
にサインイン済みであることを確認して、そのフォルダー内であなたを起動するコマンドを教えてください。
```

## なぜ使うのか

コーディングエージェントを一人だけ使うのは簡単です。
でも三つのことを同時に進めようとすると、セッションを見張り、リポジトリ間で文脈をコピーし、テストが失敗したターミナルを探しながら、タブを行き来することになります。

firstmate はこのやり方を逆転させます。
あなたはファーストメイトに話すだけで、調整はファーストメイトが引き受けます。

## できること

- **やりとりは一か所** - ファーストメイトが作業を割り振り、最後まで見届け、本当に判断が必要なときだけ相談します。
- **チームの作業が見える** - 各メンバーは専用の tmux ウィンドウまたは Herdr タブで作業し、いつでもあなたが介入できます。
- **作業がぶつからない** - タスクごとに専用の [treehouse](https://github.com/kunchenguid/treehouse) ワークツリーがあるため、同じリポジトリで並行作業しても混ざりません。
- **コードだけでなく答えも** - 調査、計画、監査を依頼すると、文章のレポートが届きます。
- **待機中はトークン消費なし** - スクリプトがチームを見守り、対応が必要なときだけファーストメイトを起こします。
- **再起動しても続けられる** - すべての状態をディスクに保存し、次のセッションが引き継ぎます。

## アクセスする範囲

- ファーストメイトはプロジェクトを読み取り、変更は各メンバーがそれぞれのワークツリーで行います。
- プロジェクトで `+yolo` を有効にしない限り、あなたの許可なくプルリクエストをマージしません。
- デフォルトでは、すべてがあなたのコンピューター上で、すでに使っているエージェントとサブスクリプションで動作します。

このリポジトリそのものが製品なので、アプリをインストールする必要はなく、ここにはエージェントが従う指示、スキル、スクリプトが入ったフォルダーです。

## 仕組み

```
    あなた（キャプテン）
              │  依頼、判断、「マージして」
              ▼
        ┌───────────┐
        │ firstmate │
        └─────┬─────┘
    ┌─────────┴─────────┐
    ▼         ▼         ▼
メンバー  メンバー  メンバー   各自にウィンドウとワークツリー
    │         │         │
    ▼         ▼         ▼
プルリクエスト、ローカルマージ、または文章のレポート
```

[アーキテクチャ](docs/architecture.md)では、監督、ワークツリー、プロジェクトのモード、セカンドメイト、Relay を説明します。

## スキル

| コマンド | 動作 |
| --- | --- |
| `/ahoy` | これまでの経緯をまとめ、未決の判断を順に案内する |
| `/bearings` | 進行中の作業の状況を簡潔に伝える |
| `/afk` | 席を外している間もチームの作業を続ける |
| `/quiet` | 在席中に定例の更新をチャットに出さない |
| `/stow` | セッションをリセットする前に、そこで得た知識を保存する |
| `/lavish-url <url>` | ウェブページをチーム向けに注釈できるビューにする |
| `/updatefirstmate` | firstmate とセカンドメイトを更新する |

Codex では `/` の代わりに `$` を使います。
[すべてのオプション](docs/configuration.md#built-in-skills)。

## ドキュメント

- [設定](docs/configuration.md)、[リモートのセカンドメイト](docs/remote-secondmates.md)、[Calm](docs/calm.md)、[音声](docs/voice-relay.md)、[アラート](docs/wedge-alarm.md)、[使用量の警告](docs/usage-warner.md)、[活動記録](docs/fleet-ledger.md)
- チームの実行環境: デフォルトは [tmux](docs/tmux-backend.md)、ほかに [Herdr](docs/herdr-backend.md)、実験的対応として [Zellij](docs/zellij-backend.md)、[Orca](docs/orca-backend.md)、[Paradev](docs/paradev-backend.md)、[cmux](docs/cmux-backend.md)、[Paseo](docs/paseo-backend.md)、[Rex](docs/rex-backend.md)、[T3 Code](docs/t3code-backend.md)、[tern](docs/tern-backend.md)、[hc](docs/hc-backend.md)
- メンテナー向け: [全ページとその対象読者](docs/documentation-audiences.md)

## コントリビュート

コントリビューションを歓迎しますので、手順とテストは [CONTRIBUTING.md](CONTRIBUTING.md) をご覧ください。

## ライセンス

[MIT](LICENSE)

## スターの推移

<a href="https://www.star-history.com/?repos=kunchenguid%2Ffirstmate&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
   <img alt="スター数の推移グラフ" src="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
 </picture>
</a>
