# maj-timon

Met à jour Timon (paquet `.deb` + service systemd utilisateur) depuis root, **sans aucune question**.
Le compte, l'unité, le dossier de données, les ports et la version sont détectés automatiquement.

## Installation

```sh
git clone https://github.com/Phips02/timon.git /root/maj-timon
chmod 700 /root/maj-timon /root/maj-timon/maj-timon.sh
```

## Utilisation

En root (de préférence dans `tmux`, et après un snapshot de la VM si vous le souhaitez) :

```sh
/root/maj-timon/maj-timon.sh            # met à jour Timon s'il y a une nouvelle version
/root/maj-timon/maj-timon.sh --check    # dit seulement s'il y a une mise à jour
/root/maj-timon/maj-timon.sh --dry-run  # simule tout, n'installe rien
```

Options (rarement utiles) : `--user`, `--unit`, `--home`, `--port`, `--channel stable|beta`, `--force-missions`, `--no-self-update`.
Elles peuvent aussi aller dans `maj-timon.conf` (`TIMON_USER=…`, `TIMON_UNIT=…`, `TIMON_HOME=…`, `EXPECTED_PORT=…`, `CHANNEL=…`, `SELF_UPDATE=0`).

## Ce que fait le script

0. Met à jour le script lui-même depuis ce dépôt GitHub (`git fetch`, puis avance rapide uniquement) et se relance avec les mêmes options. Il ne le fait pas s'il y a des modifications locales ou des commits non publiés (simple avertissement), ni si la nouvelle version a une erreur de syntaxe (retour à l'ancienne). Dépôt injoignable : la version actuelle est utilisée.
   **Désactiver** : `--no-self-update` pour un lancement, ou `SELF_UPDATE=0` dans `maj-timon.conf` pour toujours (le retard est alors seulement signalé).
   **Sécurité** : chaque nouveau commit doit être **signé** par une clé autorisée, sinon la mise à jour est refusée (version actuelle utilisée). Pouvoir pousser sur le dépôt ne suffit donc pas. Voir « Commits signés » ci-dessous.
1. Vérifie qu'aucune mission ne tourne et qu'il y a assez d'espace disque. Sinon, il s'arrête sans rien changer.
2. Télécharge la liste officielle des versions et vérifie ses deux signatures (clés de l'éditeur Timon inscrites dans le script).
3. Télécharge le paquet, vérifie sa taille et son SHA-256, puis l'installe avec `apt-get`.
4. Sous le compte Timon : `timon update apply`, puis `timon update approve` si Timon le demande (Timon sauvegarde les données avant).
5. Contrôle la version, `timon doctor` et le port d'écoute (alerte si le reverse proxy doit être corrigé).
   Les ports dynamiques (plage éphémère du noyau, ex. navigateur intégré qui change de port à chaque démarrage) ne déclenchent pas d'alerte.
   Vérifie aussi que les drop-ins locaux des unités Timon (ex. `50-umask.conf`) sont toujours chargés après `timon update apply` (sinon code 16).

Journal de chaque lancement : `logs/` (les 50 derniers sont gardés). Les sorties très longues de Timon y sont abrégées (200 lignes et 300 caractères par ligne au plus).

## Codes de sortie

| Code | Cas |
|---|---|
| 0 | OK ou déjà à jour |
| 1 | erreur inattendue |
| 2 | option invalide |
| 3 | pas root |
| 4 | prérequis manquant (`curl`, OpenSSL 3 ; `jq` conseillé) ou permissions non sûres |
| 5 | installation Timon introuvable ou ambiguë : préciser `--user` / `--unit` |
| 6 | sortie de Timon ou format du manifeste inattendus |
| 7 | `timon update check` en échec |
| 8 | des missions tournent : relancer plus tard |
| 9 | espace disque insuffisant |
| 11 | liste des versions refusée (signature, expiration, désaccord) ; si l'éditeur a changé de clé, mettre à jour le script |
| 12 | paquet refusé (téléchargement, taille, SHA-256, version) |
| 13 | échec d'apt-get install |
| 14 | échec de `timon update apply` (Timon remet l'ancienne version) |
| 15 | échec de l'approbation ou de la migration |
| 16 | mise à jour faite, mais une vérification finale a échoué |
| 17 | mise à jour faite, mais **le port a changé** : corriger le reverse proxy |
| 21 | déjà en cours |
| 30 | `--check` : une mise à jour est disponible |
| 130 | interrompu (Ctrl-C, coupure) |

## Commits signés

Les clés autorisées sont inscrites dans le script (`GIT_SIGNERS`), rien à configurer sur les serveurs.
Chaque commit est vérifié avec la liste de clés de **son commit parent** (le premier avec la version déjà installée), jamais avec celle qu'il apporte lui-même : une clé ne peut être ajoutée que par un commit signé avec une clé déjà autorisée.

Clés autorisées :

| Usage | Empreinte |
|---|---|
| Instances Claude (clé partagée) | `SHA256:dmyuAn3F2ITL72P12kOH8Ugyd7J8UhuXHPO06XWqhfI` |
| Secours (hors ligne) | `SHA256:zVPs9juVyn5qktsdeYVpq/MQJvbd+EzyaUfB9sjHJJo` |

Règles pour contribuer :

- Signer **chaque** commit (clé SSH) :
  ```sh
  git config gpg.format ssh
  git config user.signingkey /chemin/vers/cle.pub
  git config commit.gpgsign true
  ```
- Historique **linéaire** uniquement (rebase, avance rapide) : un commit de fusion est refusé.
  **Ne pas fusionner via l'interface web de GitHub** (commit signé par la clé de GitHub, refusé).
- Ajouter ou retirer une clé : modifier `GIT_SIGNERS` dans un commit signé par une clé déjà autorisée.
- Clé perdue ou volée : la retirer avec un commit signé par l'autre clé (la clé de secours sert à ça).
- Le tout premier clone n'est pas vérifié (confiance initiale) ; toutes les mises à jour suivantes le sont.
- Fork : remplacez `GIT_SIGNERS` par vos propres clés publiques.

## Licence

Copyright (C) 2026 Phips02 et les contributeurs de maj-timon.

Distribué sous **GNU Affero General Public License v3.0** (`AGPL-3.0-only`), la même licence que [Timon](https://github.com/ai-timon/timon). Texte complet : [LICENSE](LICENSE).
Ce script est fourni **sans aucune garantie** ; il s'exécute en root, relisez-le avant de l'utiliser.

