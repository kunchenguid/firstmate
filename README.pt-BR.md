<h1 align="center">firstmate</h1>
<p align="center">
  <a
    href="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-blue?style=flat-square"
    ><img
      alt="Plataforma"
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

<h3 align="center">Converse com um agente. Entregue com uma equipe.</h3>

<p align="center"><a href="README.md">English</a> · <a href="README.ar.md">العربية</a> · <a href="README.de.md">Deutsch</a> · <a href="README.es.md">Español</a> · <a href="README.fr.md">Français</a> · <a href="README.ja.md">日本語</a><br /><a href="README.ko.md">한국어</a> · <strong>Português (Brasil)</strong> · <a href="README.ru.md">Русский</a> · <a href="README.vi.md">Tiếng Việt</a> · <a href="README.zh-CN.md">简体中文</a> · <a href="README.zh-Hant.md">繁體中文</a></p>

<p align="center">
  <img alt="firstmate - converse com um agente e entregue com uma equipe" src="assets/banner.png" width="100%" />
</p>

Diga a um agente o que você quer que seja feito.
Ele coordena uma equipe de agentes para você, cada um em sua própria árvore de trabalho limpa do Git, e traz pull requests prontos para sua revisão.

Funciona com Claude Code, Grok, Pi, Oh My Pi, Codex, OpenCode, Cursor e Antigravity no macOS e no Linux.

## Comece aqui

```sh
git clone https://github.com/kunchenguid/firstmate && cd firstmate && claude
```

Você precisa do Git, da CLI do GitHub com a sessão iniciada (`gh auth login`) e de um dos agentes acima.
O imediato verifica o restante e se oferece para instalar o que faltar, com sua aprovação.

Para usar outro agente, inicie-o na mesma pasta: `grok --trust`, `pi` ou `omp`.
O Pi pergunta uma vez se você confia na pasta; responda que sim.
Codex, OpenCode, Cursor e Antigravity têm cada um [uma nota de configuração](docs/configuration.md#recommended-harnesses).

Você também pode pedir a um agente que já usa para fazer a configuração:

```text
Clone https://github.com/kunchenguid/firstmate, verifique se Git e gh estão
instalados e se a sessão do gh está iniciada, e me diga qual comando uso
para iniciar você dentro dessa pasta.
```

## Por quê

É fácil usar um único agente de programação.
Quando você quer fazer três coisas ao mesmo tempo, passa a pular de aba em aba: monitorando sessões, copiando contexto entre repositórios e tentando lembrar em qual terminal o teste falhou.

O firstmate inverte esse modelo.
Você conversa com o imediato, e ele coordena o trabalho.

## O que você ganha

- **Uma só conversa** - o imediato distribui o trabalho, acompanha até o fim e só recorre a você para decisões reais.
- **Uma equipe que você pode acompanhar** - cada integrante trabalha em sua própria janela do tmux ou aba do Herdr, e você pode intervir a qualquer momento.
- **Sem interferência** - cada tarefa tem sua própria árvore de trabalho do [treehouse](https://github.com/kunchenguid/treehouse), então trabalhos em paralelo no mesmo repositório ficam separados.
- **Respostas além de código** - peça uma investigação, um plano ou uma auditoria e receba um relatório por escrito.
- **Esperar não gasta tokens** - um script acompanha a equipe e desperta o imediato apenas quando há algo que exige atenção.
- **Retoma após reiniciar** - todo o estado fica no disco, e a próxima sessão retoma o trabalho.

## O que pode acessar

- O imediato lê seus projetos; os integrantes da equipe fazem as mudanças, cada um em sua própria árvore de trabalho.
- Ele nunca faz merge de um pull request sem sua autorização, a menos que você ative `+yolo` no projeto.
- Por padrão, tudo roda no seu computador, com os agentes e as assinaturas que você já tem.

Não há aplicativo para instalar: este repositório é o produto, uma pasta de instruções, habilidades e scripts que seu agente segue.

## Como funciona

```
         você (no comando)
                 │  pedidos, decisões, “faça o merge”
                 ▼
           ┌───────────┐
           │ firstmate │
           └─────┬─────┘
     ┌───────────┴───────────┐
     ▼           ▼           ▼
integrante  integrante  integrante   uma janela e uma árvore de trabalho para cada integrante
     │           │           │
     ▼           ▼           ▼
pull requests, merges locais ou relatórios por escrito
```

A [arquitetura](docs/architecture.md) aborda supervisão, árvores de trabalho, modos de projeto, segundos imediatos e Relay.

## Habilidades

| Comando | O que acontece |
| --- | --- |
| `/ahoy` | Resume o que aconteceu e orienta você nas decisões pendentes |
| `/bearings` | Dá um resumo rápido de tudo que está em andamento |
| `/afk` | Mantém a equipe trabalhando enquanto você está ausente |
| `/quiet` | Mantém as atualizações de rotina fora do chat enquanto você está presente |
| `/stow` | Salva o que a sessão aprendeu antes de você reiniciá-la |
| `/lavish-url <url>` | Converte uma página da web em uma visualização que você pode anotar para a equipe |
| `/updatefirstmate` | Atualiza o firstmate e seus segundos imediatos |

O Codex usa `$` no lugar de `/`.
[Todas as opções](docs/configuration.md#built-in-skills).

## Documentação

- [Configuração](docs/configuration.md), [segundos imediatos remotos](docs/remote-secondmates.md), [Calm](docs/calm.md), [voz](docs/voice-relay.md), [alertas](docs/wedge-alarm.md), [avisos de uso](docs/usage-warner.md) e [registro de atividades](docs/fleet-ledger.md)
- Onde a equipe trabalha: [tmux](docs/tmux-backend.md) por padrão, [Herdr](docs/herdr-backend.md) e, em caráter experimental, [Zellij](docs/zellij-backend.md), [Orca](docs/orca-backend.md), [Paradev](docs/paradev-backend.md), [cmux](docs/cmux-backend.md), [Paseo](docs/paseo-backend.md), [Rex](docs/rex-backend.md), [T3 Code](docs/t3code-backend.md), [tern](docs/tern-backend.md) e [hc](docs/hc-backend.md)
- Para quem mantém o projeto: [todas as páginas e seus públicos](docs/documentation-audiences.md)

## Contribua

Contribuições são bem-vindas: [CONTRIBUTING.md](CONTRIBUTING.md) descreve o fluxo de trabalho e os testes.

## Licença

[MIT](LICENSE)

## Histórico de estrelas

<a href="https://www.star-history.com/?repos=kunchenguid%2Ffirstmate&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
   <img alt="Gráfico do histórico de estrelas" src="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
 </picture>
</a>
