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

<h3 align="center">Habla con un agente. Entrega con una tripulación.</h3>

<p align="center"><a href="README.md">English</a> · <a href="README.ar.md">العربية</a> · <a href="README.de.md">Deutsch</a> · <strong>Español</strong> · <a href="README.fr.md">Français</a> · <a href="README.ja.md">日本語</a><br /><a href="README.ko.md">한국어</a> · <a href="README.pt-BR.md">Português (Brasil)</a> · <a href="README.ru.md">Русский</a> · <a href="README.vi.md">Tiếng Việt</a> · <a href="README.zh-CN.md">简体中文</a> · <a href="README.zh-Hant.md">繁體中文</a></p>

<p align="center">
  <img alt="firstmate - habla con un agente y entrega con una tripulación" src="assets/banner.png" width="100%" />
</p>

Dile a un agente qué quieres que haga.
Coordina por ti una tripulación de agentes, cada uno en su propio árbol de trabajo limpio de Git, y te trae solicitudes de cambios listas para revisar.

Funciona con Claude Code, Grok, Pi, Oh My Pi, Codex, OpenCode, Cursor y Antigravity en macOS y Linux.

## Primeros pasos

```sh
git clone https://github.com/kunchenguid/firstmate && cd firstmate && claude
```

Necesitas Git, la CLI de GitHub con la sesión iniciada (`gh auth login`) y uno de los agentes anteriores.
El primer oficial comprueba lo demás y te ofrece instalar lo que falte, con tu aprobación.

Para usar otro agente, inícialo en la misma carpeta: `grok --trust`, `pi` u `omp`.
Pi te pregunta una vez si confías en la carpeta; responde que sí.
Codex, OpenCode, Cursor y Antigravity tienen cada uno [una nota de configuración](docs/configuration.md#recommended-harnesses).

También puedes encargar la configuración a un agente que ya uses:

```text
Clona https://github.com/kunchenguid/firstmate, comprueba que Git y gh estén
instalados y que hayas iniciado sesión en gh, y dime qué comando debo usar
para iniciarte dentro de esa carpeta.
```

## Por qué

Usar un solo agente de programación es sencillo.
En cuanto quieres hacer tres cosas a la vez, empiezas a hacer malabares con las pestañas: vigilas sesiones, copias y pegas contexto entre repositorios y olvidas en qué terminal falló una prueba.

firstmate invierte el modelo.
Tú hablas con el primer oficial y él coordina el trabajo.

## Qué ofrece

- **Una sola conversación** - el primer oficial reparte el trabajo, lo sigue hasta el final y solo te consulta decisiones reales.
- **Una tripulación que puedes observar** - cada miembro trabaja en su propia ventana de tmux o pestaña de Herdr; puedes intervenir en cualquier momento.
- **Sin interferencias** - cada tarea tiene su propio árbol de trabajo de [treehouse](https://github.com/kunchenguid/treehouse), de modo que el trabajo en paralelo en un mismo repositorio se mantiene separado.
- **Respuestas además de código** - pide una investigación, un plan o una auditoría y recibe un informe escrito.
- **Esperar no consume tokens** - un script vigila a la tripulación y despierta al primer oficial solo cuando algo requiere su atención.
- **Sobrevive a un reinicio** - todo el estado se guarda en disco y la siguiente sesión lo recupera.

## A qué puede acceder

- El primer oficial lee tus proyectos; los miembros de la tripulación hacen los cambios, cada uno en su árbol de trabajo.
- No fusiona una solicitud de cambios sin tu autorización, salvo que actives `+yolo` para ese proyecto.
- De forma predeterminada, todo se ejecuta en tu equipo, con los agentes y las suscripciones que ya tienes.

No hay ninguna aplicación que instalar: este repositorio es el producto, una carpeta de instrucciones, habilidades y scripts que sigue tu agente.

## Cómo funciona

```
           tú (al mando)
                 │  peticiones, decisiones, «fusiónalo»
                 ▼
           ┌───────────┐
           │ firstmate │
           └─────┬─────┘
     ┌───────────┴───────────┐
     ▼           ▼           ▼
tripulante  tripulante  tripulante   una ventana y un árbol de trabajo por persona
     │           │           │
     ▼           ▼           ▼
solicitudes de cambios, fusiones locales o informes escritos
```

La [arquitectura](docs/architecture.md) abarca la supervisión, los árboles de trabajo, los modos de proyecto, los segundos oficiales y Relay.

## Habilidades

| Comando | Qué hace |
| --- | --- |
| `/ahoy` | Resume lo ocurrido y te guía por las decisiones pendientes |
| `/bearings` | Da un resumen breve de todo lo que está en marcha |
| `/afk` | Mantiene a la tripulación trabajando mientras estás fuera |
| `/quiet` | Deja fuera del chat las actualizaciones rutinarias mientras sigues presente |
| `/stow` | Guarda lo aprendido en la sesión antes de que la reinicies |
| `/lavish-url <url>` | Convierte una página web en una vista que puedes anotar para la tripulación |
| `/updatefirstmate` | Actualiza firstmate y sus segundos oficiales |

Codex usa `$` en lugar de `/`.
[Todas las opciones](docs/configuration.md#built-in-skills).

## Documentación

- [Configuración](docs/configuration.md), [segundos oficiales remotos](docs/remote-secondmates.md), [Calm](docs/calm.md), [voz](docs/voice-relay.md), [alertas](docs/wedge-alarm.md), [avisos de uso](docs/usage-warner.md) y [registro de actividad](docs/fleet-ledger.md)
- Dónde se ejecuta la tripulación: [tmux](docs/tmux-backend.md) de forma predeterminada, [Herdr](docs/herdr-backend.md) y, de forma experimental, [Zellij](docs/zellij-backend.md), [Orca](docs/orca-backend.md), [Paradev](docs/paradev-backend.md), [cmux](docs/cmux-backend.md), [Paseo](docs/paseo-backend.md), [Rex](docs/rex-backend.md), [T3 Code](docs/t3code-backend.md), [tern](docs/tern-backend.md) y [hc](docs/hc-backend.md)
- Para quienes mantienen el proyecto: [todas las páginas y a quién se dirigen](docs/documentation-audiences.md)

## Contribuir

Las contribuciones son bienvenidas: [CONTRIBUTING.md](CONTRIBUTING.md) explica el flujo de trabajo y las pruebas.

## Licencia

[MIT](LICENSE)

## Historial de estrellas

<a href="https://www.star-history.com/?repos=kunchenguid%2Ffirstmate&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
   <img alt="Gráfico del historial de estrellas" src="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
 </picture>
</a>
