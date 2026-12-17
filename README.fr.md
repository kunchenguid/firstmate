<h1 align="center">firstmate</h1>
<p align="center">
  <a
    href="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-blue?style=flat-square"
    ><img
      alt="Plateforme"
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

<h3 align="center">Parlez à un agent. Livrez avec un équipage.</h3>

<p align="center"><a href="README.md">English</a> · <a href="README.ar.md">العربية</a> · <a href="README.de.md">Deutsch</a> · <a href="README.es.md">Español</a> · <strong>Français</strong> · <a href="README.ja.md">日本語</a><br /><a href="README.ko.md">한국어</a> · <a href="README.pt-BR.md">Português (Brasil)</a> · <a href="README.ru.md">Русский</a> · <a href="README.vi.md">Tiếng Việt</a> · <a href="README.zh-CN.md">简体中文</a> · <a href="README.zh-Hant.md">繁體中文</a></p>

<p align="center">
  <img alt="firstmate - parlez à un agent, livrez avec un équipage" src="assets/banner.png" width="100%" />
</p>

Dites à un agent ce que vous souhaitez faire.
Il coordonne pour vous un équipage d’agents, chacun dans son propre arbre de travail Git propre, et vous remet des pull requests prêtes à être relues.

Fonctionne avec Claude Code, Grok, Pi, Oh My Pi, Codex, OpenCode, Cursor et Antigravity, sur macOS et Linux.

## Démarrage

```sh
git clone https://github.com/kunchenguid/firstmate && cd firstmate && claude
```

Il vous faut Git, une session ouverte dans la CLI GitHub (`gh auth login`) et l’un des agents ci-dessus.
Le second vérifie le reste et vous propose d’installer ce qui manque, avec votre accord.

Pour utiliser un autre agent, lancez-le dans le même dossier : `grok --trust`, `pi` ou `omp`.
Pi vous demande une fois si vous faites confiance au dossier ; répondez oui.
Codex, OpenCode, Cursor et Antigravity ont chacun [une note de configuration](docs/configuration.md#recommended-harnesses).

Vous pouvez aussi confier la configuration à un agent que vous utilisez déjà :

```text
Clone https://github.com/kunchenguid/firstmate, vérifie que Git et gh sont
installés et que gh est connecté, puis indique-moi la commande pour te
lancer dans ce dossier.
```

## Pourquoi

Il est facile de faire travailler un seul agent de programmation.
Dès que vous voulez faire trois choses à la fois, vous jonglez avec les onglets : surveiller les sessions, copier-coller le contexte entre les dépôts et retrouver le terminal où le test a échoué.

firstmate inverse le modèle.
Vous parlez au second, qui coordonne le travail.

## Ce que vous obtenez

- **Une seule conversation** - le second répartit le travail, le suit jusqu’au bout et ne vous sollicite que pour les vraies décisions.
- **Un équipage que vous pouvez observer** - chaque membre travaille dans sa propre fenêtre tmux ou son propre onglet Herdr, et vous pouvez intervenir à tout moment.
- **Pas d’interférence** - chaque tâche a son propre arbre de travail [treehouse](https://github.com/kunchenguid/treehouse), pour que les travaux parallèles sur un même dépôt restent isolés.
- **Des réponses, pas seulement du code** - demandez une investigation, un plan ou un audit et recevez un rapport écrit.
- **Attendre ne coûte aucun jeton** - un script surveille l’équipage et ne réveille le second que si nécessaire.
- **Reprise après redémarrage** - tout l’état est enregistré sur le disque et repris par la session suivante.

## À quoi firstmate peut accéder

- Le second lit vos projets ; les membres de l’équipage effectuent les modifications, chacun dans un arbre de travail.
- Il ne fusionne jamais de pull request sans votre accord, sauf si vous activez `+yolo` pour ce projet.
- Par défaut, tout s’exécute sur votre ordinateur avec les agents et abonnements dont vous disposez déjà.

Il n’y a pas d’application à installer : ce dépôt est le produit, un dossier d’instructions, de compétences et de scripts que votre agent suit.

## Fonctionnement

```
     vous (le capitaine)
              │  demandes, décisions, « fusionne »
              ▼
        ┌───────────┐
        │ firstmate │
        └─────┬─────┘
    ┌─────────┴─────────┐
    ▼         ▼         ▼
équipier  équipier  équipier   une fenêtre et un arbre de travail par équipier
    │         │         │
    ▼         ▼         ▼
pull requests, fusions locales ou rapports écrits
```

L’[architecture](docs/architecture.md) couvre la supervision, les arbres de travail, les modes de projet, les seconds adjoints et Relay.

## Compétences

| Commande | Résultat |
| --- | --- |
| `/ahoy` | Récapitule ce qui s’est passé et vous guide dans les décisions en attente |
| `/bearings` | Donne un bref état des travaux en cours |
| `/afk` | Laisse l’équipage poursuivre le travail en votre absence |
| `/quiet` | Écarte du chat les mises à jour courantes pendant que vous êtes là |
| `/stow` | Enregistre les acquis de la session avant sa réinitialisation |
| `/lavish-url <url>` | Transforme une page Web en vue que vous pouvez annoter pour l’équipage |
| `/updatefirstmate` | Met à jour firstmate et ses seconds adjoints |

Codex utilise `$` à la place de `/`.
[Toutes les options](docs/configuration.md#built-in-skills).

## Documentation

- [Configuration](docs/configuration.md), [seconds adjoints distants](docs/remote-secondmates.md), [Calm](docs/calm.md), [voix](docs/voice-relay.md), [alertes](docs/wedge-alarm.md), [avertissements d’utilisation](docs/usage-warner.md) et [journal d’activité](docs/fleet-ledger.md)
- Où travaille l’équipage : [tmux](docs/tmux-backend.md) par défaut, [Herdr](docs/herdr-backend.md) et, à titre expérimental, [Zellij](docs/zellij-backend.md), [Orca](docs/orca-backend.md), [Paradev](docs/paradev-backend.md), [cmux](docs/cmux-backend.md), [Paseo](docs/paseo-backend.md), [Rex](docs/rex-backend.md), [T3 Code](docs/t3code-backend.md), [tern](docs/tern-backend.md) et [hc](docs/hc-backend.md)
- Pour les personnes qui maintiennent le projet : [chaque page et son public](docs/documentation-audiences.md)

## Contribuer

Les contributions sont les bienvenues : [CONTRIBUTING.md](CONTRIBUTING.md) décrit le processus et les tests.

## Licence

[MIT](LICENSE)

## Historique des étoiles

<a href="https://www.star-history.com/?repos=kunchenguid%2Ffirstmate&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
   <img alt="Graphique de l’historique des étoiles" src="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
 </picture>
</a>
