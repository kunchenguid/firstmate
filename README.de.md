<h1 align="center">firstmate</h1>
<p align="center">
  <a
    href="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-blue?style=flat-square"
    ><img
      alt="Plattform"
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

<h3 align="center">Sprich mit einem Agenten. Liefere mit einer Crew.</h3>

<p align="center"><a href="README.md">English</a> · <a href="README.ar.md">العربية</a> · <strong>Deutsch</strong> · <a href="README.es.md">Español</a> · <a href="README.fr.md">Français</a> · <a href="README.ja.md">日本語</a><br /><a href="README.ko.md">한국어</a> · <a href="README.pt-BR.md">Português (Brasil)</a> · <a href="README.ru.md">Русский</a> · <a href="README.vi.md">Tiếng Việt</a> · <a href="README.zh-CN.md">简体中文</a> · <a href="README.zh-Hant.md">繁體中文</a></p>

<p align="center">
  <img alt="firstmate - sprich mit einem Agenten, liefere mit einer Crew" src="assets/banner.png" width="100%" />
</p>

Sag einem Agenten, was erledigt werden soll.
Er koordiniert eine Crew von Agenten für dich, jeder in seinem eigenen sauberen Git-Worktree, und bringt dir Pull Requests zur Prüfung zurück.

Funktioniert mit Claude Code, Grok, Pi, Oh My Pi, Codex, OpenCode, Cursor und Antigravity unter macOS und Linux.

## Einstieg

```sh
git clone https://github.com/kunchenguid/firstmate && cd firstmate && claude
```

Du brauchst Git, die angemeldete GitHub CLI (`gh auth login`) und einen der oben genannten Agenten.
Der First Mate prüft die übrigen Voraussetzungen und bietet an, Fehlendes nach deiner Zustimmung zu installieren.

Starte einen anderen Agenten im selben Ordner: `grok --trust`, `pi` oder `omp`.
Pi fragt einmal, ob du dem Ordner vertraust; bestätige die Frage.
Für Codex, OpenCode, Cursor und Antigravity gibt es jeweils [einen Einrichtungshinweis](docs/configuration.md#recommended-harnesses).

Oder übergib die Einrichtung einem Agenten, den du bereits verwendest:

```text
Klone https://github.com/kunchenguid/firstmate, prüfe, ob Git und gh
installiert sind und ob gh angemeldet ist, und nenne mir den Befehl, mit dem
ich dich in diesem Ordner starten kann.
```

## Warum

Einen einzelnen Programmieragenten kannst du leicht bedienen.
Sobald du drei Dinge gleichzeitig erledigen willst, jonglierst du mit Tabs: Du betreust Sitzungen, kopierst Kontext zwischen Repositories und vergisst, in welchem Terminal der Test fehlgeschlagen ist.

firstmate dreht das Prinzip um.
Du sprichst mit dem First Mate, und er übernimmt die Koordination.

## Was du bekommst

- **Ein Gespräch** - der First Mate verteilt die Arbeit, verfolgt sie bis zum Abschluss und fragt dich nur bei echten Entscheidungen.
- **Eine sichtbare Crew** - jedes Crewmitglied arbeitet in einem eigenen tmux-Fenster oder Herdr-Tab, und du kannst jederzeit eingreifen.
- **Keine Konflikte zwischen Aufgaben** - jede Aufgabe erhält einen eigenen [treehouse](https://github.com/kunchenguid/treehouse)-Worktree, damit parallele Arbeit am selben Repository getrennt bleibt.
- **Antworten und Code** - bitte um eine Untersuchung, einen Plan oder ein Audit und erhalte einen schriftlichen Bericht.
- **Warten kostet keine Tokens** - ein Skript beobachtet die Crew und weckt den First Mate nur, wenn etwas seine Aufmerksamkeit braucht.
- **Übersteht einen Neustart** - der gesamte Zustand liegt auf der Festplatte, und die nächste Sitzung setzt die Arbeit fort.

## Worauf firstmate zugreift

- Der First Mate liest deine Projekte; Crewmitglieder nehmen Änderungen vor, jeweils in einem Worktree.
- Er führt Pull Requests nie ohne deine Zustimmung zusammen, außer du aktivierst `+yolo` für das jeweilige Projekt.
- Standardmäßig läuft alles auf deinem Rechner mit den Agenten und Abonnements, die du bereits nutzt.

Du musst keine App installieren: Das Repository ist das Produkt, ein Ordner mit Anweisungen, Skills und Skripten, denen dein Agent folgt.

## So funktioniert es

```
            du (der Kapitän)
                    │  Anfragen, Entscheidungen, „Merge freigeben“
                    ▼
              ┌───────────┐
              │ firstmate │
              └─────┬─────┘
      ┌─────────────┴─────────────┐
      ▼             ▼             ▼
Crewmitglied  Crewmitglied  Crewmitglied   je ein Fenster und ein Worktree
      │             │             │
      ▼             ▼             ▼
Pull Requests, lokale Merges oder schriftliche Berichte
```

Die [Architektur](docs/architecture.md) behandelt Überwachung, Worktrees, Projektmodi, Second Mates und Relay.

## Skills

| Befehl | Wirkung |
| --- | --- |
| `/ahoy` | Fasst zusammen, was passiert ist, und führt dich durch offene Entscheidungen |
| `/bearings` | Gibt einen kurzen Überblick über die laufende Arbeit |
| `/afk` | Lässt die Crew weiterarbeiten, während du weg bist |
| `/quiet` | Hält routinemäßige Meldungen aus dem Chat, während du da bist |
| `/stow` | Sichert die Erkenntnisse aus dieser Sitzung vor dem Zurücksetzen |
| `/lavish-url <url>` | Erstellt aus einer Webseite eine Ansicht, die du für die Crew mit Anmerkungen versehen kannst |
| `/updatefirstmate` | Aktualisiert firstmate und seine Second Mates |

Codex verwendet `$` anstelle von `/`.
[Alle Optionen](docs/configuration.md#built-in-skills).

## Dokumentation

- [Konfiguration](docs/configuration.md), [entfernte Second Mates](docs/remote-secondmates.md), [Calm](docs/calm.md), [Sprache](docs/voice-relay.md), [Alarme](docs/wedge-alarm.md), [Nutzungswarnungen](docs/usage-warner.md) und das [Aktivitätsprotokoll](docs/fleet-ledger.md)
- Wo die Crew läuft: standardmäßig [tmux](docs/tmux-backend.md), außerdem [Herdr](docs/herdr-backend.md) und experimentell [Zellij](docs/zellij-backend.md), [Orca](docs/orca-backend.md), [Paradev](docs/paradev-backend.md), [cmux](docs/cmux-backend.md), [Paseo](docs/paseo-backend.md), [Rex](docs/rex-backend.md), [T3 Code](docs/t3code-backend.md), [tern](docs/tern-backend.md) und [hc](docs/hc-backend.md)
- Für Maintainer: [alle Seiten und ihre Zielgruppen](docs/documentation-audiences.md)

## Mitwirken

Beiträge sind willkommen: [CONTRIBUTING.md](CONTRIBUTING.md) erklärt den Ablauf und die Tests.

## Lizenz

[MIT](LICENSE)

## Sternverlauf

<a href="https://www.star-history.com/?repos=kunchenguid%2Ffirstmate&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
   <img alt="Diagramm des Sternverlaufs" src="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
 </picture>
</a>
