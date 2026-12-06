# maj-timon

Met à jour Timon (paquet `.deb` + service systemd utilisateur) depuis root, **sans aucune question** (une seule exception : migration destructrice, voir le code 18).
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

Options (rarement utiles) : `--user`, `--unit`, `--home`, `--port`, `--channel stable|beta`, `--force-missions`, `--allow-destructive`, `--no-self-update`.
Elles peuvent aussi aller dans `maj-timon.conf` (`TIMON_USER=…`, `TIMON_UNIT=…`, `TIMON_HOME=…`, `EXPECTED_PORT=…`, `CHANNEL=…`, `ALLOW_DESTRUCTIVE=1`, `SELF_UPDATE=0`).

Conseillé : fixer `TIMON_USER` et `EXPECTED_PORT` dans `maj-timon.conf` (détection non ambiguë, port contrôlé même lors d'une reprise).

Contrôle facultatif de bout en bout par le reverse proxy, en fin de mise à jour (jamais bloquant, code 16 en cas d'échec) :

```sh
PROXY_URL=https://timon.example.org/
PROXY_IP=192.168.1.10                     # si le nom ne pointe pas vers le proxy depuis la VM
PROXY_CACERT=/root/caddy-root-ca.crt      # CA locale (Caddy « tls internal »), fichier root non modifiable par d'autres
```

Tout code HTTP 1xx-4xx compte comme une réponse (une redirection vers la connexion est normale) ; 5xx ou pas de réponse = échec.

## Ce que fait le script

0. Se met à jour depuis ce dépôt (commits signés uniquement) et se relance. Désactiver : `--no-self-update` ou `SELF_UPDATE=0` dans `maj-timon.conf`.
1. Vérifie qu'aucune mission ne tourne et qu'il y a assez d'espace disque. Sinon, il s'arrête sans rien changer.
2. Télécharge la liste officielle des versions et vérifie ses deux signatures (clés de l'éditeur Timon inscrites dans le script).
3. Télécharge le paquet, vérifie sa taille et son SHA-256, puis l'installe avec `apt-get`.
4. Sous le compte Timon : `timon update apply`, puis `timon update approve` si Timon le demande (Timon sauvegarde les données avant). Si Timon annonce une migration **destructrice**, le script n'approuve pas et s'arrête (code 18) : relire la liste, puis relancer avec `--allow-destructive`. Dès l'installation, une coupure SSH n'interrompt plus le script.
5. Contrôle la version, `timon doctor`, le port d'écoute, l'absence de nouvelle écoute hors loopback, le reverse proxy (si `PROXY_URL`) et les drop-ins systemd locaux.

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
| 17 | mise à jour faite, mais **le port a changé** (corriger le reverse proxy) ou Timon **écoute hors loopback** |
| 18 | migration destructrice annoncée : non approuvée, Timon attend (`--allow-destructive` après relecture) |
| 19 | Timon traité sans erreur, mais **le script n'a pas pu se mettre à jour** (dépôt injoignable, commit refusé…) |
| 21 | déjà en cours |
| 30 | `--check` : une mise à jour est disponible |
| 130 | interrompu (Ctrl-C ; coupure SSH seulement avant l'installation) |

### Code 18 : migration destructrice

Une nouvelle version de Timon peut annoncer des migrations **destructrices** de ses données (suppression
de tables ou de colonnes, conversion sans retour…). Le script en affiche la liste et **n'approuve pas** à
votre place.

Pourquoi la page web est alors inaccessible : à ce stade, le nouveau paquet est installé et
`timon update apply` a déjà basculé le service sur la nouvelle version. Mais les données sont encore au
format de l'ancienne version. Timon reste donc en état « en attente d'approbation » (`pending`) et ne
sert pas l'app web : il ne peut ni travailler sur des données qu'il n'a pas migrées, ni migrer sans
accord. Rien n'est perdu : les données n'ont pas été touchées.

Pour en sortir :

1. Lire la liste des migrations, dans le journal (`logs/`) ou avec `timon update status` sous le compte Timon.
2. Si c'est acceptable, relancer `maj-timon.sh --allow-destructive`. Il reprend directement à l'approbation,
   et Timon sauvegarde ses données avant de migrer.
3. Sinon, ne rien approuver et demander conseil à l'éditeur. Timon reste hors service en attendant.

Pour approuver d'office (déconseillé) : `ALLOW_DESTRUCTIVE=1` dans `maj-timon.conf`.

## Commits signés

Le script n'accepte que les commits signés par une clé inscrite dans `GIT_SIGNERS`.

| Clé | Empreinte |
|---|---|
| Principale | `SHA256:dmyuAn3F2ITL72P12kOH8Ugyd7J8UhuXHPO06XWqhfI` |
| Secours | `SHA256:zVPs9juVyn5qktsdeYVpq/MQJvbd+EzyaUfB9sjHJJo` |

Pour contribuer : signer chaque commit (`git config gpg.format ssh`, `user.signingkey`, `commit.gpgsign true`), historique linéaire, pas de fusion via l'interface GitHub.

## Licence

AGPL-3.0 — voir [LICENSE](LICENSE). Fourni sans garantie.
