# maj-timon

Met à jour Timon (paquet `.deb` + service systemd utilisateur) depuis root.
Le compte, l'unité, le dossier de données, les ports et la version sont détectés automatiquement.

## Installation

```sh
git clone https://github.com/Phips02/timon.git /root/maj-timon
chmod 700 /root/maj-timon /root/maj-timon/maj-timon.sh
```

## Utilisation

En root, dans `tmux` ou `screen`, après le snapshot de la VM et la mise en maintenance de la supervision :

```sh
./maj-timon.sh --check     # y a-t-il une mise à jour ? n'installe rien (écrit seulement un journal)
./maj-timon.sh --dry-run   # simulation complète, n'installe rien
./maj-timon.sh             # mise à jour, avec confirmations
```

Au premier lancement, ou si `install.sh` a changé, le script s'arrête (code 10), affiche le script officiel
et son SHA-256. Relisez-le (`install.sh.candidat`), puis enregistrez-le comme référence avec ce SHA-256 :

```sh
./maj-timon.sh --accept-new-installer <SHA-256 affiché>
```

À faire sur chaque machine. Si le fichier a changé entre votre relecture et l'acceptation, il est refusé.

Options : `--user`, `--unit`, `--home`, `--port`, `--channel stable|beta`, `--force-missions`.
Elles peuvent aussi aller dans `maj-timon.conf` (`TIMON_USER=…`, `TIMON_UNIT=…`, `TIMON_HOME=…`, `EXPECTED_PORT=…`, `CHANNEL=…`).

## Ce que fait le script

1. Vérifie qu'aucune mission ne tourne et qu'il y a assez d'espace disque.
2. Télécharge le paquet avec `install.sh --download-only` (signature vérifiée), revérifie son SHA-256 en root, puis l'installe avec `apt-get`.
3. Sous le compte Timon : `timon update apply`, puis `timon update approve <version>` si Timon demande une approbation (après confirmation).
4. Contrôle la version, `timon doctor` et le port d'écoute (alerte si le reverse proxy doit être corrigé).

Journal de chaque lancement : `logs/` (les 50 derniers sont gardés).

## Codes de sortie

| Code | Cas |
|---|---|
| 0 | OK ou déjà à jour |
| 1 | erreur inattendue |
| 2 | option invalide |
| 3 | pas root, ou session ouverte depuis le compte Timon |
| 4 | prérequis manquant (`curl`, `openssl`, `ps` ; `jq` conseillé) ou permissions non sûres |
| 5 | installation Timon introuvable ou ambiguë : préciser `--user` / `--unit` |
| 6 | sortie de Timon ou d'install.sh inattendue |
| 7 | `timon update check` en échec |
| 8 | des missions tournent |
| 9 | espace disque insuffisant |
| 10 | `install.sh` à relire, puis `--accept-new-installer <SHA-256>` |
| 11 | téléchargement ou signature refusés par install.sh |
| 12 | paquet non conforme (SHA-256, taille, version) |
| 13 | échec d'apt-get install |
| 14 | échec de `timon update apply` |
| 15 | échec de l'approbation ou de la migration |
| 16 | mise à jour faite, mais une vérification finale a échoué |
| 17 | mise à jour faite, mais **le port a changé** : corriger le reverse proxy |
| 20 | annulé |
| 21 | déjà en cours |
| 30 | `--check` : une mise à jour est disponible |
| 130 | interrompu (Ctrl-C, coupure) |
