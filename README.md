# maj-timon.sh — mise à jour de Timon depuis root

Met à jour une installation Timon packagée (.deb + service systemd **utilisateur**).
Il est réutilisable sans modification sur d'autres machines et pour les versions suivantes :
rien n'est écrit en dur (compte, uid, port, chemin, version).

## Utilisation (en root, dans une session interactive)

```sh
/root/maj-timon/maj-timon.sh --check                 # rien ne change : y a-t-il une mise à jour, que ferait-on ?
/root/maj-timon/maj-timon.sh --dry-run               # simulation complète (télécharge et vérifie le .deb, apt-get -s)
/root/maj-timon/maj-timon.sh                         # mise à jour réelle, avec confirmations
/root/maj-timon/maj-timon.sh --accept-new-installer  # après relecture : enregistre le nouvel install.sh comme référence
```

Options (elles priment sur `maj-timon.conf`) : `--user NOM`, `--unit NOM`, `--home DOSSIER`,
`--port N` (port attendu par le reverse proxy), `--channel stable|beta`, `--force-missions`.

`maj-timon.conf` (facultatif, root, non modifiable par d'autres, jamais « sourcé ») :
```
TIMON_USER=…
TIMON_UNIT=timon-desktop-….service
TIMON_HOME=/home/…/.timon
EXPECTED_PORT=…
CHANNEL=stable
INSTALLER_URL=https://timon-ai.com/install.sh
```

## Déroulement

0. **Lancer dans tmux ou screen** : une coupure SSH pendant apt ou la migration est ainsi sans effet
   (le script ignore déjà SIGHUP pendant apt et son journal survit à la coupure).
1. Environnement root reconstruit (`env -i`, PATH système, umask 077), refus si pas root,
   refus si le script, son dossier ou la config ne sont pas à root ou sont modifiables par d'autres. Verrou.
   Refus aussi (code 3) si la session de connexion (`/proc/self/loginuid`) appartient
   à un compte Timon, ou si le terminal appartient à un compte qui a des données Timon (ex. SSH en tant que
   ce compte puis `su -`).
2. **Détection** : comptes `UID_MIN..UID_MAX` (`/etc/login.defs`) dont le gestionnaire systemd utilisateur
   tourne (`/run/user/<uid>/bus`), unités `systemctl --user list-unit-files 'timon-*.service'` (commande citée
   par la doc) ayant `TIMON_HOME` dans leur environnement et un dossier de données appartenant au compte.
   0 ou plusieurs résultats : arrêt avec la liste, sans choix au hasard.
3. État : `timon update status` (JSON), `timon app status --json` (port de l'app web), ports réellement
   en écoute par les processus de l'unité (`ss` + `/proc/<pid>/cgroup`, source noyau).
4. Reprise : si `update status` est `pending` (approbation en attente, le daemon ne sert alors que
   `/api/update/*`), le script passe directement à l'approbation (étape 13). Sinon `timon update check --json` :
   à jour → sortie 0. Un paquet déjà installé mais pas basculé est repris sans install.sh ni réseau.
5. **install.sh** téléchargé en root, comparé (SHA-256 + `cmp`, diff affiché) à `install.sh.reference`.
   Nouveau ou modifié : arrêt (code 10), le fichier est gardé dans `install.sh.candidat`, à accepter avec
   `--accept-new-installer` (qui enregistre exactement les octets relus). Seule la référence est exécutée.
6. `install.sh --dry-run` (signature du manifeste) ; version et SHA-256 recoupés avec `update check --json`.
7. Espace disque (sauvegarde Timon `backups/pre-<version>` + copie de la release dans le dossier de
   données, téléchargement, `/opt`), missions (`timon health --json` → `liveMissions`).
8. Plan affiché. `--check` s'arrête ici (code 30 si une action est en attente).
9. `install.sh --download-only` puis revérification root (SHA-256, taille, `Package`/`Version`/`Architecture`).
   `--dry-run` s'arrête ici après `apt-get -s install`.
10. Rappel **snapshot VM + maintenance supervision** → taper `oui` ; confirmation → taper `installer`.
11. Revérification du SHA-256 immédiatement avant `apt-get install -y --no-remove <.deb>` (dossier root 700).
12. Missions revérifiées, puis `timon update apply` sous le compte Timon.
13. `timon update status` : si `pending`, affichage de la version demandée, des migrations destructrices et
    de la sauvegarde, puis il faut **taper la version** lue dans `status` → `timon update approve <cette version>`.
14. Contrôles : version du daemon, échec éventuel de la sauvegarde Timon, unité active, `timon doctor`, ports :
    code 17 si le port attendu (`--port`, sinon celui de l'app web avant la mise à jour) n'écoute plus, si le
    port de l'app change, ou si un port qui écoutait avant a disparu (les ports ajoutés sont seulement signalés).
    En reprise « pending » sans `--port`, le port d'avant est inconnu : code 16. Résumé.

## Choix : `--download-only` + `apt-get install` plutôt qu'install.sh en root

* install.sh en root sur un serveur exécute aussi `/opt/Timon/cli/timon help` (nouveau paquet, en root)
  et peut ajouter des paquets de polices : on garde root limité à `apt-get install` d'un fichier vérifié.
* Le .deb reste dans un dossier root 700 (`tmp/`, puis `paquets/`) : le compte Timon ne peut ni le lire
  ni le remplacer entre la vérification et l'installation (install.sh, lui, le rend lisible dans `$TMPDIR`).
* On peut revérifier soi-même SHA-256, taille, nom et version du paquet juste avant apt, et refuser
  toute suppression de paquet (`--no-remove`). La signature du manifeste reste vérifiée par install.sh.

## Sécurité vis-à-vis du compte Timon (considéré comme compromis)

* Root n'exécute rien qui appartienne à ce compte. Les commandes `timon`/`systemctl --user`/`df`/`du`
  passent par `setsid -w timeout setpriv --reuid --regid --init-groups --inh-caps=-all env -i …` :
  pas de terminal de contrôle, stdin `/dev/null`, descripteur du verrou fermé, cwd `/`, umask 022,
  environnement reconstruit (HOME du passwd, PATH système, `XDG_RUNTIME_DIR`, bus, `TIMON_HOME`).
* Leur sortie est traitée comme des données : JSON validé, versions et chemins filtrés par motif, caractères
  de contrôle supprimés avant affichage (pas de séquence d'échappement vers le terminal root). install.sh et
  son diff sont affichés avec `cat -v`.
* Exception volontaire : `timon update apply` reçoit le PATH actuel du service (sans les dossiers de
  l'ancienne release), car apply l'écrit dans l'unité : sinon les outils des agents (`~/.npm-global/bin`…)
  disparaîtraient du PATH des missions. Ce PATH n'est utilisé que par des processus du compte.

## Codes de sortie

| Code | Signification |
|---|---|
| 0  | succès, déjà à jour, ou --dry-run / --accept-new-installer terminés |
| 1  | erreur inattendue |
| 2  | option invalide |
| 3  | pas root, ou session/terminal appartenant au compte Timon |
| 4  | outil manquant ; script, dossier ou config pas sûrs |
| 5  | détection impossible ou ambiguë (0 ou plusieurs installations, situation anormale) |
| 6  | sortie inattendue du CLI timon ou d'install.sh (interface changée) |
| 7  | `update check` en échec / désactivé |
| 8  | des missions tournent (ou impossible de le savoir) |
| 9  | espace disque insuffisant |
| 10 | install.sh nouveau ou modifié : relecture puis `--accept-new-installer` |
| 11 | install.sh : manifeste, signature, téléchargement refusés, ou désaccord avec le daemon |
| 12 | paquet non conforme (SHA-256, taille, Package, Version, Architecture) |
| 13 | apt-get install en échec |
| 14 | `update apply` en échec / service pas basculé |
| 15 | approbation ou migration en échec |
| 16 | mise à jour faite, mais vérification finale en échec (doctor, version, unité) |
| 17 | mise à jour faite, mais **le port de l'app web a changé** (corriger le reverse proxy) |
| 20 | annulé (réponse différente du mot attendu, ou pas de terminal) |
| 21 | une autre instance tourne |
| 30 | `--check` : une mise à jour ou une étape est en attente |

## Fichiers

* `logs/maj-timon-<date>-<mode>-<aléatoire>.log` : journal horodaté complet (sorties des commandes incluses).
* `install.sh.reference` (+ `.sha256`) : dernière version relue ; anciennes : `install.sh.reference.<date>.ancien`.
* `install.sh.candidat` : version téléchargée en attente de relecture.
* `paquets/` : les 3 derniers .deb installés (retour arrière : voir la doc « Going back to a previous version »).

## Limites

* Prérequis : `curl`, `openssl` (requis par install.sh pour la signature), `jq` conseillé (sinon le Node du
  paquet Timon, vérifié propriété root, sert à lire le JSON). Absents → code 4 dès le départ.
* `update check` désactivé (`TIMON_UPDATES_CHECK`) → code 7 : le script ne met pas à jour sans cette vérification.
* Versions : ordre semver de Timon (`0.2.0-beta.1` < `0.2.0`), traduit pour `dpkg --compare-versions`.

* Le snapshot de VM et la maintenance de supervision restent manuels (confirmés par l'opérateur).
* `liveMissions` compte aussi les sessions vivantes inactives : prudent, peut demander `--force-missions`.
* Le format du plan affiché par install.sh (`Timon X (canal) for …`, `sha256:`, `signature: verified`)
  n'est pas une interface documentée : s'il change, le script s'arrête (code 6) — et comme install.sh
  aura changé, la relecture (code 10) passe de toute façon en premier.
* Les polices qu'install.sh ajoute sur un serveur sans police ne sont pas installées (navigateur intégré :
  `timon doctor --browser` le signale).
* Le reverse proxy n'est pas modifié : le script prévient seulement si le port change.
