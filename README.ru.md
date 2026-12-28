<h1 align="center">firstmate</h1>
<p align="center">
  <a
    href="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-blue?style=flat-square"
    ><img
      alt="Платформа"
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

<h3 align="center">Общайтесь с одним агентом. Выпускайте изменения всей командой.</h3>

<p align="center"><a href="README.md">English</a> · <a href="README.ar.md">العربية</a> · <a href="README.de.md">Deutsch</a> · <a href="README.es.md">Español</a> · <a href="README.fr.md">Français</a> · <a href="README.ja.md">日本語</a><br /><a href="README.ko.md">한국어</a> · <a href="README.pt-BR.md">Português (Brasil)</a> · <strong>Русский</strong> · <a href="README.vi.md">Tiếng Việt</a> · <a href="README.zh-CN.md">简体中文</a> · <a href="README.zh-Hant.md">繁體中文</a></p>

<p align="center">
  <img alt="firstmate - общайтесь с одним агентом, выпускайте изменения всей командой" src="assets/banner.png" width="100%" />
</p>

Скажите одному агенту, что нужно сделать.
Он координирует команду агентов: каждый работает в отдельном чистом рабочем дереве Git, а вам возвращаются запросы на слияние, готовые к проверке.

Работает с Claude Code, Grok, Pi, Oh My Pi, Codex, OpenCode, Cursor и Antigravity на macOS и Linux.

## Начало работы

```sh
git clone https://github.com/kunchenguid/firstmate && cd firstmate && claude
```

Понадобятся Git, GitHub CLI с выполненным входом (`gh auth login`) и один из перечисленных выше агентов.
Старпом проверит остальные требования и предложит установить недостающее с вашего разрешения.

Чтобы использовать другого агента, запустите его в той же папке: `grok --trust`, `pi` или `omp`.
Pi один раз спросит, доверяете ли вы этой папке; ответьте «да».
У Codex, OpenCode, Cursor и Antigravity есть свои [примечания по настройке](docs/configuration.md#recommended-harnesses).

Или поручите настройку агенту, которым уже пользуетесь:

```text
Клонируй https://github.com/kunchenguid/firstmate, проверь, что Git и gh
установлены и вход в gh выполнен, и подскажи, какой командой запустить тебя
в этой папке.
```

## Зачем

Запустить одного агента для работы с кодом несложно.
Но как только вам нужно сделать три дела одновременно, приходится переключать вкладки, следить за сессиями, переносить контекст между репозиториями и вспоминать, в каком терминале упал тест.

firstmate меняет подход.
Вы общаетесь со старпомом, а координацию он берёт на себя.

## Что вы получаете

- **Один разговор** - старпом распределяет работу, следит за ней до конца и обращается к вам только за реальными решениями.
- **Команда на виду** - каждый участник работает в своём окне tmux или вкладке Herdr; вы можете вмешаться в любой момент.
- **Задачи не мешают друг другу** - у каждой задачи своё рабочее дерево [treehouse](https://github.com/kunchenguid/treehouse), поэтому параллельные изменения в одном репозитории остаются изолированными.
- **Не только код, но и ответы** - попросите провести исследование, составить план или выполнить аудит и получите письменный отчёт.
- **Ожидание не тратит токены** - скрипт наблюдает за командой и будит старпома, только когда требуется его внимание.
- **Работа продолжается после перезапуска** - всё состояние хранится на диске, и следующая сессия его подхватывает.

## К чему есть доступ

- Старпом читает ваши проекты, а участники команды вносят изменения каждый в своём рабочем дереве.
- Старпом не сливает запросы без вашего разрешения, если только вы не включили `+yolo` для проекта.
- По умолчанию всё работает на вашем компьютере, с уже имеющимися агентами и подписками.

Приложение устанавливать не нужно: продуктом является этот репозиторий, папка с инструкциями, навыками и скриптами, которым следует ваш агент.

## Как это работает

```
        вы (капитан)
              │  запросы, решения, «выполни слияние»
              ▼
        ┌───────────┐
        │ firstmate │
        └─────┬─────┘
    ┌─────────┴─────────┐
    ▼         ▼         ▼
участник  участник  участник   у каждого своё окно и рабочее дерево
    │         │         │
    ▼         ▼         ▼
запросы на слияние, локальные слияния или письменные отчёты
```

В разделе [Архитектура](docs/architecture.md) описаны наблюдение, рабочие деревья, режимы проектов, вторые помощники и Relay.

## Навыки

| Команда | Что происходит |
| --- | --- |
| `/ahoy` | Подводит итоги и помогает разобраться с нерешёнными вопросами |
| `/bearings` | Кратко показывает состояние текущих работ |
| `/afk` | Команда продолжает работать, пока вас нет |
| `/quiet` | Убирает из чата обычные уведомления, пока вы на месте |
| `/stow` | Сохраняет полученные за сессию сведения перед её сбросом |
| `/lavish-url <url>` | Превращает веб-страницу в представление, где можно оставить пометки для команды |
| `/updatefirstmate` | Обновляет firstmate и его вторых помощников |

Codex использует `$` вместо `/`.
[Все параметры](docs/configuration.md#built-in-skills).

## Документация

- [Настройка](docs/configuration.md), [удалённые вторые помощники](docs/remote-secondmates.md), [Calm](docs/calm.md), [голос](docs/voice-relay.md), [оповещения](docs/wedge-alarm.md), [предупреждения об использовании](docs/usage-warner.md) и [журнал активности](docs/fleet-ledger.md)
- Где работает команда: [tmux](docs/tmux-backend.md) по умолчанию, [Herdr](docs/herdr-backend.md) и экспериментальные [Zellij](docs/zellij-backend.md), [Orca](docs/orca-backend.md), [Paradev](docs/paradev-backend.md), [cmux](docs/cmux-backend.md), [Paseo](docs/paseo-backend.md), [Rex](docs/rex-backend.md), [T3 Code](docs/t3code-backend.md), [tern](docs/tern-backend.md) и [hc](docs/hc-backend.md)
- Для сопровождающих проект: [все страницы и их аудитории](docs/documentation-audiences.md)

## Как помочь проекту

Будем рады вкладу: в [CONTRIBUTING.md](CONTRIBUTING.md) описаны порядок работы и тесты.

## Лицензия

[MIT](LICENSE)

## История звёзд

<a href="https://www.star-history.com/?repos=kunchenguid%2Ffirstmate&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
   <img alt="График истории звёзд" src="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
 </picture>
</a>
