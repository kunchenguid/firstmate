<h1 align="center">firstmate</h1>
<p align="center">
  <a
    href="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-blue?style=flat-square"
    ><img
      alt="지원 플랫폼"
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

<h3 align="center">한 에이전트와 대화하고, 팀과 함께 결과를 내세요.</h3>

<p align="center"><a href="README.md">English</a> · <a href="README.ar.md">العربية</a> · <a href="README.de.md">Deutsch</a> · <a href="README.es.md">Español</a> · <a href="README.fr.md">Français</a> · <a href="README.ja.md">日本語</a><br /><strong>한국어</strong> · <a href="README.pt-BR.md">Português (Brasil)</a> · <a href="README.ru.md">Русский</a> · <a href="README.vi.md">Tiếng Việt</a> · <a href="README.zh-CN.md">简体中文</a> · <a href="README.zh-Hant.md">繁體中文</a></p>

<p align="center">
  <img alt="firstmate - 한 에이전트와 대화하고 팀과 함께 결과를 내세요" src="assets/banner.png" width="100%" />
</p>

한 에이전트에게 원하는 작업을 말하세요.
그 에이전트가 팀을 운영하고, 각 팀원이 독립된 깨끗한 Git 워크트리에서 작업한 뒤 검토할 수 있는 풀 리퀘스트를 가져옵니다.

macOS와 Linux에서 Claude Code, Grok, Pi, Oh My Pi, Codex, OpenCode, Cursor, Antigravity를 지원합니다.

## 시작하기

```sh
git clone https://github.com/kunchenguid/firstmate && cd firstmate && claude
```

Git, 로그인한 GitHub CLI(`gh auth login`), 위에 나열된 에이전트 중 하나가 필요합니다.
퍼스트메이트는 나머지 요구 사항을 확인하고 필요한 것이 있으면 승인을 받아 설치합니다.

다른 에이전트를 쓰려면 같은 폴더에서 `grok --trust`, `pi`, `omp` 중 하나를 실행하세요.
Pi는 이 폴더를 신뢰할지 한 번 물으면 승인하세요.
Codex, OpenCode, Cursor, Antigravity는 각각 [설정 안내](docs/configuration.md#recommended-harnesses)를 참고하세요.

이미 사용 중인 에이전트에게 설정을 맡겨도 됩니다.

```text
https://github.com/kunchenguid/firstmate 저장소를 복제하고 Git과 gh가
설치되어 있는지, gh에 로그인되어 있는지 확인한 뒤, 그 폴더 안에서 당신을
시작할 명령을 알려 주세요.
```

## 왜 사용하는가

코딩 에이전트 하나를 실행하기는 쉽습니다.
동시에 세 가지 일을 하려면 탭을 오가며 세션을 지켜보고, 저장소 사이에서 맥락을 복사하고, 어느 터미널에서 테스트가 실패했는지 다시 찾아야 합니다.

firstmate는 이 방식을 뒤집습니다.
퍼스트메이트와 대화하면 작업 조율은 퍼스트메이트가 맡습니다.

## 주요 기능

- **대화는 한 곳에서** - 퍼스트메이트가 작업을 나누고 끝까지 챙기며, 실제 결정이 필요할 때만 묻습니다.
- **직접 볼 수 있는 팀** - 각 팀원은 자신의 tmux 창이나 Herdr 탭에서 작업하며, 언제든 개입할 수 있습니다.
- **작업 간 충돌 방지** - 작업마다 독립된 [treehouse](https://github.com/kunchenguid/treehouse) 워크트리를 사용하므로 같은 저장소에서 병렬 작업을 분리할 수 있습니다.
- **코드뿐 아니라 답변도** - 조사, 계획 또는 감사를 요청하면 서면 보고서를 받습니다.
- **대기 시 토큰 소모 없음** - 스크립트가 팀을 지켜보고 조치가 필요할 때만 퍼스트메이트를 깨웁니다.
- **재시작해도 계속** - 모든 상태를 디스크에 저장해 다음 세션에서 이어갑니다.

## 접근 범위

- 퍼스트메이트는 프로젝트를 읽고, 팀원들이 각자의 워크트리에서 수정합니다.
- 프로젝트에서 `+yolo`를 켜지 않는 한, 승인 없이 풀 리퀘스트를 병합하지 않습니다.
- 기본적으로 모든 작업은 이미 가지고 있는 에이전트와 구독을 사용해 자신의 컴퓨터에서 실행됩니다.

설치할 앱 없이 이 저장소 자체가 제품이며 에이전트가 따르는 지침, 스킬, 스크립트가 담긴 폴더입니다.

## 작동 방식

```
      당신(선장)
           │  요청, 결정, "병합해 줘"
           ▼
     ┌───────────┐
     │ firstmate │
     └─────┬─────┘
   ┌───────┴───────┐
   ▼       ▼       ▼
팀원    팀원    팀원     각자 하나의 창과 워크트리
   │       │       │
   ▼       ▼       ▼
풀 리퀘스트, 로컬 병합 또는 서면 보고서
```

[아키텍처](docs/architecture.md)는 감독, 워크트리, 프로젝트 모드, 세컨드메이트, Relay를 설명합니다.

## 스킬

| 명령 | 동작 |
| --- | --- |
| `/ahoy` | 지금까지의 일을 요약하고 미결 결정을 차례로 안내합니다 |
| `/bearings` | 진행 중인 작업의 상태를 간략히 보여 줍니다 |
| `/afk` | 자리를 비운 동안에도 팀이 계속 일합니다 |
| `/quiet` | 자리에 있는 동안 일상적인 업데이트를 채팅에 표시하지 않습니다 |
| `/stow` | 세션을 초기화하기 전에 세션에서 배운 내용을 저장합니다 |
| `/lavish-url <url>` | 웹 페이지를 팀에 전달할 주석을 달 수 있는 뷰로 바꿉니다 |
| `/updatefirstmate` | firstmate와 세컨드메이트를 업데이트합니다 |

Codex에서는 `/` 대신 `$`를 사용합니다.
[모든 옵션](docs/configuration.md#built-in-skills).

## 문서

- [설정](docs/configuration.md), [원격 세컨드메이트](docs/remote-secondmates.md), [Calm](docs/calm.md), [음성](docs/voice-relay.md), [알림](docs/wedge-alarm.md), [사용량 경고](docs/usage-warner.md), [활동 기록](docs/fleet-ledger.md)
- 팀 실행 환경: 기본값 [tmux](docs/tmux-backend.md), [Herdr](docs/herdr-backend.md), 실험적 지원 [Zellij](docs/zellij-backend.md), [Orca](docs/orca-backend.md), [Paradev](docs/paradev-backend.md), [cmux](docs/cmux-backend.md), [Paseo](docs/paseo-backend.md), [Rex](docs/rex-backend.md), [T3 Code](docs/t3code-backend.md), [tern](docs/tern-backend.md), [hc](docs/hc-backend.md)
- 유지보수 담당자용: [모든 페이지와 대상 독자](docs/documentation-audiences.md)

## 기여하기

기여를 환영하며, 작업 흐름과 테스트는 [CONTRIBUTING.md](CONTRIBUTING.md)에서 안내합니다.

## 라이선스

[MIT](LICENSE)

## 스타 기록

<a href="https://www.star-history.com/?repos=kunchenguid%2Ffirstmate&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
   <img alt="GitHub 스타 수 변화 그래프" src="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
 </picture>
</a>
