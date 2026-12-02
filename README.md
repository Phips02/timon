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

0. Se met à jour depuis ce dépôt (commits signés uniquement) et se relance. Désactiver : `--no-self-update` ou `SELF_UPDATE=0` dans `maj-timon.conf`.
1. Vérifie qu'aucune mission ne tourne et qu'il y a assez d'espace disque. Sinon, il s'arrête sans rien changer.
2. Télécharge la liste officielle des versions et vérifie ses deux signatures (clés de l'éditeur Timon inscrites dans le script).
3. Télécharge le paquet, vérifie sa taille et son SHA-256, puis l'installe avec `apt-get`.
4. Sous le compte Timon : `timon update apply`, puis `timon update approve` si Timon le demande (Timon sauvegarde les données avant).
5. Contrôle la version, `timon doctor`, le port d'écoute et les drop-ins systemd locaux.

Journal de chaque lancement : `logs/` (les 50 derniers sont gardés).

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

Le script n'accepte que les commits signés par une clé inscrite dans `GIT_SIGNERS`.

| Clé | Empreinte |
|---|---|
| Principale | `SHA256:dmyuAn3F2ITL72P12kOH8Ugyd7J8UhuXHPO06XWqhfI` |
| Secours | `SHA256:zVPs9juVyn5qktsdeYVpq/MQJvbd+EzyaUfB9sjHJJo` |

Pour contribuer : signer chaque commit (`git config gpg.format ssh`, `user.signingkey`, `commit.gpgsign true`), historique linéaire, pas de fusion via l'interface GitHub.

## Licence

AGPL-3.0 — voir [LICENSE](LICENSE). Fourni sans garantie.
