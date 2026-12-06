#!/bin/bash
# maj-timon.sh — mise à jour automatique de Timon (paquet .deb + service systemd
# utilisateur), lancée depuis root. Voir README.md.
#
# Copyright (C) 2026 Phips02 et les contributeurs de maj-timon
# SPDX-License-Identifier: AGPL-3.0-only
#
# Sécurité : le compte qui fait tourner Timon est considéré comme potentiellement
# compromis. Root n'exécute rien qui vienne de ce compte (fichier, PATH, variable) ;
# les commandes `timon` sont lancées en ABAISSANT les droits (root -> compte Timon),
# avec un environnement reconstruit, sans terminal et sans descripteur hérité.
# Le paquet est authentifié par le script lui-même : signatures P-256 et Ed25519 du
# manifeste officiel (clés de l'éditeur ci-dessous), puis taille et SHA-256 du .deb,
# dans un dossier root (700) que ce compte ne peut pas lire.

set -eu
set -o pipefail

# --- 0. Environnement propre ----------------------------------------------------
if [ "${MAJ_TIMON_CLEAN_ENV:-}" != 1 ]; then
  self_path=$(/usr/bin/readlink -f -- "$0")
  exec /usr/bin/env -i MAJ_TIMON_CLEAN_ENV=1 \
    PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root USER=root LOGNAME=root \
    LANG=C.UTF-8 LC_ALL=C.UTF-8 TERM="${TERM:-dumb}" \
    /bin/bash --noprofile --norc -- "$self_path" "$@"
fi
umask 077
IFS=$' \t\n'
unset CDPATH BASH_ENV ENV GLOBIGNORE 2>/dev/null || true
cd /

readonly SCRIPT_VERSION=2.5
SELF=$(readlink -f -- "$0")
BASE=$(dirname -- "$SELF")
readonly SELF BASE
readonly CONF_FILE="$BASE/maj-timon.conf"
readonly LOG_DIR="$BASE/logs"
readonly TMP_ROOT="$BASE/tmp"
readonly PKG_DIR="$BASE/paquets"
readonly STD_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
readonly LOG_KEEP=50

# --- Ancres de confiance : manifeste signé des installateurs Timon ---------------
# Mêmes valeurs que l'installateur officiel (https://timon-ai.com/install.sh,
# scripts/install.sh du dépôt ai-timon/timon). Si l'éditeur change de clé, le
# script s'arrête (code 11) : mettre à jour ces lignes depuis install.sh officiel.
readonly DEFAULT_MANIFEST_URL='https://timon-ai.com/.well-known/timon-releases-install.json'
# Clés SSH autorisées à signer les commits de CE script (mise à jour automatique).
# La vérification utilise TOUJOURS la liste de la version déjà installée (en mémoire),
# jamais celle du commit téléchargé : changer cette liste exige un commit signé par une
# clé déjà présente. Un fork remplace ces clés par les siennes. Liste vide = pas de
# mise à jour automatique (jamais de mise à jour non vérifiée).
readonly GIT_SIGNERS=(
  'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMV9itTzUH2BgTI/IRuHEcwswrJVQg2T9AbqwIbXU8Ow signature maj-timon (principale)'
  'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKHG4Md4gaSEmYdW903o1SGH1f8uUY4XOhormZynDyT1 signature maj-timon (secours)'
)
readonly SIGNATURE_DOMAIN='timon-releases-v1'
readonly RELEASE_KEY_ID='release-4253f18d5854243a'
readonly RELEASE_PUBLIC_KEY='-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEA/exKqVlkcdYZ9xhlreEUFmnjlu/7VfHpfPXfdbIyeAk=
-----END PUBLIC KEY-----'
readonly RELEASE_P256_KEY_ID='release-701bbfb6d1c1eed1'
readonly RELEASE_P256_PUBLIC_KEY='-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEyUUvXZE0kGYqgsXTRslQyKnF1Y5M
K2wjSflgy5lGkUbEUzJK9zRP1Iv88aOPoObrkPVSyJWVW4fGJE2Q7N5C6w==
-----END PUBLIC KEY-----'

# --- Codes de sortie -----------------------------------------------------------
readonly E_OK=0             # succès, ou déjà à jour
readonly E_GENERIC=1        # erreur inattendue
readonly E_USAGE=2          # option invalide
readonly E_NOT_ROOT=3       # pas root
readonly E_ENV=4            # outil manquant, permissions du script/config non sûres
readonly E_DETECT=5         # détection du compte / unité / dossier impossible ou ambiguë
readonly E_INTERFACE=6      # sortie inattendue de Timon ou du manifeste (format changé ?)
readonly E_CHECK=7          # `timon update check` en échec ou inutilisable
readonly E_MISSIONS=8       # des missions tournent
readonly E_DISK=9           # espace disque insuffisant
readonly E_MANIFEST=11      # manifeste : téléchargement, signature, expiration, désaccord
readonly E_PACKAGE=12       # paquet : téléchargement, taille, SHA-256, champs
readonly E_APT=13           # apt-get install en échec
readonly E_APPLY=14         # `timon update apply` en échec, service non basculé
readonly E_APPROVE=15       # approbation / migration en échec
readonly E_POSTCHECK=16     # mise à jour faite mais vérification finale en échec
readonly E_PORT=17          # mise à jour faite mais le port d'écoute a changé
readonly E_DESTRUCTIVE=18   # migrations destructrices annoncées : approbation non donnée (--allow-destructive)
readonly E_SELF_STALE=19    # Timon traité sans erreur, mais le script n'a pas pu se mettre à jour (version figée)
readonly E_LOCK=21          # une autre instance tourne déjà
readonly E_CHECK_AVAILABLE=30 # --check : une mise à jour (ou une étape) est en attente

# --- Messages ------------------------------------------------------------------
ts() { date '+%Y-%m-%d %H:%M:%S'; }
say()  { printf '%s\n' "$*"; }
info() { printf '[%s] %s\n' "$(ts)" "$*"; }
warn() { printf '[%s] ATTENTION : %s\n' "$(ts)" "$*" >&2; }
die()  { local code=$1; shift; printf '[%s] ERREUR (code %s) : %s\n' "$(ts)" "$code" "$*" >&2; exit "$code"; }
hr()   { say '------------------------------------------------------------------------'; }
# Supprime les caractères de contrôle (sauf tabulation et saut de ligne) : une sortie
# venant du compte Timon ou du réseau ne doit pas piloter le terminal root.
clean() { LC_ALL=C tr -d "\000-\010\013-\037\177" | LC_ALL=C sed "s/\xc2[\x80-\x9f]//g"; }

usage() {
  cat <<'EOF'
maj-timon.sh — mise à jour automatique de Timon depuis root

Usage : maj-timon.sh [--check | --dry-run] [options]

  (aucun mode)   met à jour, sans aucune question
  --check        ne change rien : dit s'il y a une mise à jour et ce qui serait fait
  --dry-run      simulation : télécharge et vérifie le paquet, simule apt, n'installe rien

Options (priorité sur maj-timon.conf) :
  --user NOM              compte qui possède Timon (sinon détecté)
  --unit NOM              unité systemd utilisateur du daemon Timon (sinon détectée)
  --home DOSSIER          dossier de données Timon (sinon lu dans l'unité)
  --port N                port attendu par le reverse proxy (sinon : port actuel de l'app web)
  --channel stable|beta   canal (sinon : celui du daemon)
  --force-missions        continuer même si des missions tournent (elles seront coupées)
  --allow-destructive     approuver aussi une migration annoncée comme destructrice
  --no-self-update        ne pas mettre à jour le script depuis son dépôt Git au lancement
  -h, --help              cette aide

Codes de sortie : voir README.md.
EOF
}

# --- Options -------------------------------------------------------------------
ORIG_ARGS=("$@")
MODE=normal
SELF_UPDATE=1
OPT_USER= OPT_UNIT= OPT_HOME= OPT_PORT= OPT_CHANNEL= FORCE_MISSIONS=0 OPT_ALLOW_DESTRUCTIVE=0
need_arg() { [ $# -ge 2 ] && [ -n "$2" ] || { usage >&2; die $E_USAGE "l'option $1 attend une valeur"; }; }
set_mode() { [ "$MODE" = normal ] || die $E_USAGE "un seul mode à la fois (--check ou --dry-run)"; MODE=$1; }
while [ $# -gt 0 ]; do
  case "$1" in
    --check) set_mode check ;;
    --dry-run) set_mode dryrun ;;
    --user) need_arg "$@"; OPT_USER=$2; shift ;;
    --user=*) OPT_USER=${1#*=} ;;
    --unit) need_arg "$@"; OPT_UNIT=$2; shift ;;
    --unit=*) OPT_UNIT=${1#*=} ;;
    --home) need_arg "$@"; OPT_HOME=$2; shift ;;
    --home=*) OPT_HOME=${1#*=} ;;
    --port) need_arg "$@"; OPT_PORT=$2; shift ;;
    --port=*) OPT_PORT=${1#*=} ;;
    --channel) need_arg "$@"; OPT_CHANNEL=$2; shift ;;
    --channel=*) OPT_CHANNEL=${1#*=} ;;
    --force-missions) FORCE_MISSIONS=1 ;;
    --allow-destructive) OPT_ALLOW_DESTRUCTIVE=1 ;;
    --no-self-update) SELF_UPDATE=0 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die $E_USAGE "option inconnue : $1" ;;
  esac
  shift
done

# --- 1. Root, intégrité du script et de son dossier ----------------------------
[ "$(id -u)" = 0 ] && [ "$(id -ru)" = 0 ] || die $E_NOT_ROOT "ce script doit être lancé en root."

# Sûr = lui et tous ses parents à root, non modifiables par groupe/autres, sans lien symbolique.
path_is_root_safe() {
  local p=$1 st
  while :; do
    [ -L "$p" ] && return 1
    st=$(stat -c '%u %a' -- "$p" 2>/dev/null) || return 1
    set -- $st
    [ "$1" = 0 ] || return 1
    [ $(( 8#$2 & 8#022 )) -eq 0 ] || return 1
    [ "$p" = / ] && return 0
    p=$(dirname -- "$p")
  done
}
path_is_root_safe "$SELF" || die $E_ENV "le script $SELF (ou un dossier parent) n'appartient pas à root ou est modifiable par d'autres."
path_is_root_safe "$BASE" || die $E_ENV "le dossier $BASE n'est pas sûr (propriétaire root et non modifiable par d'autres requis)."
[ "$(stat -c %a -- "$BASE")" = 700 ] || warn "le dossier $BASE n'est pas en mode 700."

for tool in awk sed grep sha256sum stat df ss setpriv setsid timeout flock dpkg dpkg-query dpkg-deb apt-get \
            systemctl getent curl openssl mktemp cat tr cmp; do
  command -v "$tool" >/dev/null 2>&1 || die $E_ENV "outil requis absent : $tool"
done
openssl version 2>/dev/null | grep -Eq '^OpenSSL ([3-9]|[1-9][0-9])\.' \
  || die $E_ENV "OpenSSL 3 ou plus est requis pour vérifier la signature Ed25519 du manifeste."

mkdir -p -m 700 "$LOG_DIR" "$TMP_ROOT" "$PKG_DIR"
chmod 700 "$LOG_DIR" "$TMP_ROOT" "$PKG_DIR"

# --- Verrou + journal ----------------------------------------------------------
exec 9>"$BASE/.verrou"
flock -n 9 || die $E_LOCK "une autre instance de maj-timon.sh tourne déjà."
# Verrou tenu : tout dossier run.* ou fichier temporaire restant vient d'un lancement tué (SIGKILL, coupure).
rm -rf -- "$TMP_ROOT"/run.* "$TMP_ROOT"/allowed_signers.* 2>/dev/null || true

# --- Mise à jour du script depuis son dépôt Git (avance rapide uniquement) ------
# Le dépôt devient une source de code exécuté en root : n'y donner l'écriture qu'à des
# personnes / clés de confiance. Jamais bloquant : en cas de doute on garde la version actuelle.
# Tout se passe dans cette fonction (déjà lue en entier par bash) jusqu'au exec.
SELF_MSGS=()
# verify_signed_commits SHA : chaque commit de HEAD..SHA (historique linéaire, du plus ancien
# au plus récent) doit porter une signature SSH valide d'une clé autorisée PAR SON PARENT :
# le 1er commit est vérifié avec GIT_SIGNERS de la version installée (en mémoire), les
# suivants avec la liste lue dans le commit précédent, lui-même déjà vérifié. Une clé
# n'entre donc dans la liste que par un commit signé avec une clé déjà présente.
# git : verify-commit OK ET statut %G? = G (U = clé inconnue, N = non signé).
signers_file() { # REV FICHIER : écrit allowed_signers ; REV vide = liste en mémoire
  local k keys
  if [ -z "$1" ]; then keys=$(printf '%s\n' "${GIT_SIGNERS[@]}")
  else
    keys=$("${g[@]}" show "$1:$SELF_REL" 2>/dev/null \
      | awk '/^readonly GIT_SIGNERS=\($/ {f=1; next} f && /^\)/ {exit} f' \
      | sed -n "s/^ *'\(\(ssh-ed25519\|sk-ssh-ed25519@openssh\.com\|ecdsa-sha2-nistp256\) [A-Za-z0-9+\/]*=* *[^'\\\$\`]*\)' *\$/\1/p")
  fi
  : >"$2"
  while IFS= read -r k; do [ -n "$k" ] && printf '* namespaces="git" %s\n' "$k" >>"$2"; done <<<"$keys"
  [ -s "$2" ]
}
verify_signed_commits() {
  local g=(git -C "$BASE" -c core.fsmonitor=false -c core.hooksPath=/dev/null) f c st n=0 bad= prev=
  SELF_REL=$(basename -- "$SELF")
  command -v ssh-keygen >/dev/null 2>&1 \
    || { SELF_MSGS+=("S:ssh-keygen absent : signatures des commits invérifiables, version actuelle utilisée."); return 1; }
  if [ "$("${g[@]}" rev-list --count "HEAD..$1" 2>/dev/null)" != "$("${g[@]}" rev-list --count --first-parent "HEAD..$1" 2>/dev/null)" ]; then
    SELF_MSGS+=("S:mise à jour du script REFUSÉE : historique non linéaire (commit de fusion). Version actuelle utilisée."); return 1
  fi
  f=$(mktemp "$TMP_ROOT/allowed_signers.XXXXXXXX") \
    || { SELF_MSGS+=("S:fichier temporaire impossible : version actuelle utilisée."); return 1; }
  g+=(-c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$f")
  while read -r c; do
    [ -n "$c" ] || continue
    n=$((n+1))
    if ! signers_file "$prev" "$f"; then
      bad="${prev:-version installée} : aucune clé de signature inscrite"; break
    fi
    st=$("${g[@]}" log -1 --format=%G? "$c" 2>/dev/null || echo E)
    if [ "$st" != G ] || ! "${g[@]}" verify-commit "$c" </dev/null >/dev/null 2>&1; then
      bad="$("${g[@]}" log -1 --format='%h (%an, %s)' "$c" 2>/dev/null | clean) [statut $st]"; break
    fi
    prev=$c
  done < <("${g[@]}" rev-list --reverse "HEAD..$1" 2>/dev/null || echo "?")
  rm -f -- "$f"
  if [ -n "$bad" ] || [ "$n" = 0 ]; then
    SELF_MSGS+=("S:mise à jour du script REFUSÉE : commit non signé par une clé autorisée : ${bad:-liste des commits illisible}. Version actuelle utilisée.")
    return 1
  fi
  return 0
}
self_update() {
  local g=(git -C "$BASE" -c core.fsmonitor=false -c core.hooksPath=/dev/null) up behind ahead old new target
  [ -z "${MAJ_TIMON_SELF_UPDATED:-}" ] || return 0          # déjà relancé une fois
  command -v git >/dev/null 2>&1 && [ -d "$BASE/.git" ] || return 0
  GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND='ssh -o BatchMode=yes -o ConnectTimeout=10' \
    timeout -k 5 30 "${g[@]}" fetch --quiet </dev/null >/dev/null 2>&1 \
    || { SELF_MSGS+=("S:dépôt du script : dépôt distant injoignable, version actuelle utilisée."); return 0; }
  up=$("${g[@]}" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null) \
    || { SELF_MSGS+=("S:dépôt du script : pas de branche distante suivie, version non vérifiée."); return 0; }
  # SHA exact de la branche distante : c'est lui (et rien d'autre) qui est vérifié puis fusionné.
  target=$("${g[@]}" rev-parse --verify --quiet '@{u}^{commit}' 2>/dev/null) \
    || { SELF_MSGS+=("S:dépôt du script : branche distante illisible, version actuelle utilisée."); return 0; }
  behind=$("${g[@]}" rev-list --count "HEAD..$target" 2>/dev/null || echo '?')
  ahead=$("${g[@]}" rev-list --count "$target..HEAD" 2>/dev/null || echo '?')
  old=$("${g[@]}" rev-parse --short HEAD 2>/dev/null || echo '?')
  if [ -n "$("${g[@]}" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
    SELF_MSGS+=("W:le script a des modifications locales non enregistrées dans Git : pas de mise à jour automatique.")
    [ "$behind" = 0 ] || SELF_MSGS+=("W:le script a $behind commit(s) de retard sur $up (version actuelle utilisée).")
    return 0
  fi
  if [ "$ahead" != 0 ]; then
    SELF_MSGS+=("W:le script a $ahead commit(s) local(aux) non publié(s) sur $up : pas de mise à jour automatique.")
    return 0
  fi
  if [ "$behind" = 0 ]; then
    SELF_MSGS+=("I:Script à jour par rapport à $up ($old).")
    return 0
  fi
  [ "$SELF_UPDATE" = 1 ] || { SELF_MSGS+=("W:le script a $behind commit(s) de retard sur $up (mise à jour automatique désactivée : version actuelle utilisée)."); return 0; }
  verify_signed_commits "$target" || return 0
  if ! "${g[@]}" merge --ff-only --quiet "$target" </dev/null >/dev/null 2>&1; then
    SELF_MSGS+=("S:mise à jour du script impossible (git merge --ff-only) : version actuelle utilisée.")
    return 0
  fi
  new=$("${g[@]}" rev-parse --short HEAD)
  if ! bash -n -- "$SELF" 2>/dev/null || ! path_is_root_safe "$SELF"; then
    "${g[@]}" reset --quiet --hard "$old" >/dev/null 2>&1 || true
    SELF_MSGS+=("S:la nouvelle version du script ($new) est invalide : retour à $old.")
    return 0
  fi
  say "[$(ts)] Script mis à jour ($old -> $new, $behind commit(s), signatures vérifiées) : relance…"
  exec 9>&-
  exec /usr/bin/env -i MAJ_TIMON_CLEAN_ENV=1 MAJ_TIMON_SELF_UPDATED="$old..$new" \
    PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root USER=root LOGNAME=root \
    LANG=C.UTF-8 LC_ALL=C.UTF-8 TERM="${TERM:-dumb}" \
    /bin/bash --noprofile --norc -- "$SELF" "${ORIG_ARGS[@]}"
}
# Réglage permanent : SELF_UPDATE=0 dans maj-timon.conf (lu ici car le reste de la
# configuration est lu plus loin). --no-self-update fait la même chose pour un lancement.
if [ "$SELF_UPDATE" = 1 ] && [ -f "$CONF_FILE" ] && path_is_root_safe "$CONF_FILE"; then
  su_val=$(sed -n 's/^SELF_UPDATE=//p' "$CONF_FILE" | tail -n 1 | tr -d "\r\"' ")
  case "$su_val" in 0|non|no|false) SELF_UPDATE=0 ;; esac
fi
self_update
LOG=$(mktemp --suffix=.log "$LOG_DIR/maj-timon-$(date +%Y%m%d-%H%M%S)-$MODE-XXXXXX")
chmod 600 "$LOG"
# tee ignore SIGHUP/SIGPIPE : une coupure SSH ne doit pas tuer apt par SIGPIPE.
exec > >(trap "" HUP PIPE INT; exec tee -i --output-error=warn -a "$LOG") 2>&1
ls -1t -- "$LOG_DIR"/maj-timon-*.log 2>/dev/null | tail -n +$((LOG_KEEP + 1)) | while IFS= read -r old; do rm -f -- "$old"; done || true
RUN=$(mktemp -d "$TMP_ROOT/run.XXXXXXXX")
chmod 700 "$RUN"
SELF_STALE=0
cleanup() {
  local rc=$?
  rm -rf -- "$RUN" 2>/dev/null || true
  if [ "$rc" = 0 ] && [ "$SELF_STALE" = 1 ]; then
    warn "le script n'a pas pu se mettre à jour depuis son dépôt (voir plus haut) : code $E_SELF_STALE."
    rc=$E_SELF_STALE
  fi
  say "Journal : $LOG"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

info "maj-timon.sh $SCRIPT_VERSION — mode : $MODE — hôte : $(hostname)"

# Messages de la mise à jour du script (émise avant l'ouverture du journal).
for m in "${SELF_MSGS[@]}"; do
  case "$m" in S:*) warn "${m#S:}"; SELF_STALE=1 ;; W:*) warn "${m#W:}" ;; *) info "${m#I:}" ;; esac
done
if [ -n "${MAJ_TIMON_SELF_UPDATED:-}" ]; then
  info "Script mis à jour depuis son dépôt Git ($MAJ_TIMON_SELF_UPDATED) puis relancé. Commits appliqués :"
  git -C "$BASE" log --format='    %h %ad %an : %s' --date=short "${MAJ_TIMON_SELF_UPDATED%%..*}..${MAJ_TIMON_SELF_UPDATED##*..}" 2>/dev/null | clean || true
fi

# --- Configuration (KEY=VALUE, jamais « sourcée ») ------------------------------
CONF_USER= CONF_UNIT= CONF_HOME= CONF_PORT= CONF_CHANNEL= CONF_MANIFEST_URL=
CONF_ALLOW_DESTRUCTIVE= PROXY_URL= PROXY_IP= PROXY_CACERT=
if [ -e "$CONF_FILE" ]; then
  path_is_root_safe "$CONF_FILE" || die $E_ENV "$CONF_FILE doit appartenir à root et ne pas être modifiable par d'autres."
  [ -f "$CONF_FILE" ] || die $E_ENV "$CONF_FILE n'est pas un fichier ordinaire."
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in ''|'#'*) continue ;; esac
    key=${line%%=*}; val=${line#*=}
    [ "$key" != "$line" ] || die $E_ENV "ligne invalide dans $CONF_FILE : $line"
    val=${val#\"}; val=${val%\"}; val=${val#\'}; val=${val%\'}
    case "$key" in
      TIMON_USER) CONF_USER=$val ;;
      TIMON_UNIT) CONF_UNIT=$val ;;
      TIMON_HOME) CONF_HOME=$val ;;
      EXPECTED_PORT) CONF_PORT=$val ;;
      CHANNEL) CONF_CHANNEL=$val ;;
      MANIFEST_URL) CONF_MANIFEST_URL=$val ;;
      ALLOW_DESTRUCTIVE) CONF_ALLOW_DESTRUCTIVE=$val ;;
      PROXY_URL) PROXY_URL=$val ;;
      PROXY_IP) PROXY_IP=$val ;;
      PROXY_CACERT) PROXY_CACERT=$val ;;
      SELF_UPDATE) case "$val" in 0|1|non|oui|no|yes|false|true) ;; *) die $E_ENV "SELF_UPDATE doit valoir 0 ou 1 dans $CONF_FILE" ;; esac ;;
      *) die $E_ENV "clé inconnue dans $CONF_FILE : $key" ;;
    esac
  done <"$CONF_FILE"
  info "configuration lue : $CONF_FILE"
fi
WANT_USER=${OPT_USER:-$CONF_USER}
WANT_UNIT=${OPT_UNIT:-$CONF_UNIT}
WANT_HOME=${OPT_HOME:-$CONF_HOME}
WANT_PORT=${OPT_PORT:-$CONF_PORT}
WANT_CHANNEL=${OPT_CHANNEL:-$CONF_CHANNEL}
MANIFEST_URL=${CONF_MANIFEST_URL:-$DEFAULT_MANIFEST_URL}
ALLOW_DESTRUCTIVE=$OPT_ALLOW_DESTRUCTIVE
case "$CONF_ALLOW_DESTRUCTIVE" in ''|0|non|no|false) ;; 1|oui|yes|true) ALLOW_DESTRUCTIVE=1 ;;
  *) die $E_ENV "ALLOW_DESTRUCTIVE doit valoir 0 ou 1 dans $CONF_FILE" ;; esac

case "$WANT_USER" in ''|[a-z_]*) ;; *) die $E_USAGE "nom de compte invalide : $WANT_USER" ;; esac
case "$WANT_USER" in *[!a-z0-9_.-]*) die $E_USAGE "nom de compte invalide : $WANT_USER" ;; esac
case "$WANT_UNIT" in ''|timon-*.service) ;; timon-*) WANT_UNIT="$WANT_UNIT.service" ;; *) die $E_USAGE "unité invalide (attendu timon-*.service) : $WANT_UNIT" ;; esac
case "$WANT_UNIT" in *[!A-Za-z0-9@_.:-]*) die $E_USAGE "unité invalide : $WANT_UNIT" ;; esac
case "$WANT_HOME" in ''|/*) ;; *) die $E_USAGE "--home doit être un chemin absolu" ;; esac
case "$WANT_PORT" in ''|[1-9]|[1-9][0-9]|[1-9][0-9][0-9]|[1-9][0-9][0-9][0-9]|[1-6][0-9][0-9][0-9][0-9]) ;; *) die $E_USAGE "port invalide : $WANT_PORT" ;; esac
[ -z "$WANT_PORT" ] || [ "$WANT_PORT" -le 65535 ] || die $E_USAGE "port invalide : $WANT_PORT"
case "$WANT_CHANNEL" in ''|stable|beta) ;; *) die $E_USAGE "canal invalide : $WANT_CHANNEL (stable ou beta)" ;; esac
case "$MANIFEST_URL" in https://*) ;; *) die $E_USAGE "MANIFEST_URL doit être en https://" ;; esac
# Contrôle de bout en bout par le reverse proxy (facultatif, jamais bloquant).
case "$PROXY_URL" in ''|https://*|http://*) ;; *) die $E_USAGE "PROXY_URL doit commencer par https:// ou http://" ;; esac
case "$PROXY_URL" in *[[:space:]]*) die $E_USAGE "PROXY_URL invalide" ;; esac
case "$PROXY_IP" in ''|*[!0-9a-fA-F.:]*) [ -z "$PROXY_IP" ] || die $E_USAGE "PROXY_IP invalide : $PROXY_IP" ;; esac
[ -z "$PROXY_IP$PROXY_CACERT" ] || [ -n "$PROXY_URL" ] || die $E_USAGE "PROXY_IP / PROXY_CACERT sans PROXY_URL"
if [ -n "$PROXY_CACERT" ]; then
  case "$PROXY_CACERT" in /*) ;; *) die $E_USAGE "PROXY_CACERT doit être un chemin absolu" ;; esac
  [ -f "$PROXY_CACERT" ] && path_is_root_safe "$PROXY_CACERT" || die $E_ENV "PROXY_CACERT absent ou non sûr (root, non modifiable par d'autres) : $PROXY_CACERT"
fi

# --- Lecture JSON (jq si présent, sinon le Node du paquet Timon, propriété root) --
JSON_NODE=
if command -v jq >/dev/null 2>&1; then JSON_TOOL=jq; else JSON_TOOL=node; fi
json_init_node() {
  local cli node
  cli=$(command -v timon 2>/dev/null) && cli=$(readlink -f -- "$cli") || die $E_ENV "jq absent et commande timon introuvable : installez jq (apt-get install jq)."
  node=$(readlink -f -- "$(dirname -- "$cli")/../resources/node/node")
  [ -x "$node" ] && path_is_root_safe "$node" || die $E_ENV "jq absent et le Node du paquet ($node) n'est pas sûr : installez jq."
  JSON_NODE=$node
}
# jget FICHIER .chemin.vers[0].cle -> valeur (vide si absente/null), une ligne, filtrée
jget() { jget_raw "$@" | clean | sed -n 1p; }
jget_raw() {
  if [ "$JSON_TOOL" = jq ]; then
    jq -rc --arg p "$2" 'getpath($p | ltrimstr(".") | gsub("\\[(?<i>[0-9]+)\\]"; ".\(.i)") | split(".") | map(select(. != "") | (tonumber? // .))) | if . == null then empty else . end' "$1"
  else
    [ -n "$JSON_NODE" ] || json_init_node
    "$JSON_NODE" -e '
      const d = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
      let v = d;
      for (const k of process.argv[2].replace(/\[(\d+)\]/g, ".$1").split(".").filter(Boolean)) { if (v == null) break; v = v[k]; }
      if (v !== undefined && v !== null) process.stdout.write((typeof v === "object" ? JSON.stringify(v) : String(v)) + "\n");
    ' "$1" "$2"
  fi
}
jvalid() {
  if [ "$JSON_TOOL" = jq ]; then jq -e 'type == "object"' "$1" >/dev/null 2>&1
  else [ -n "$JSON_NODE" ] || json_init_node; "$JSON_NODE" -e 'const d=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); if (typeof d!=="object"||d===null||Array.isArray(d)) process.exit(1)' "$1" >/dev/null 2>&1; fi
}
jlen() { # longueur d'un tableau, -1 si ce n'est pas un tableau
  if [ "$JSON_TOOL" = jq ]; then
    jq -r --arg p "$2" 'getpath($p | ltrimstr(".") | split(".") | map(select(. != ""))) | if type == "array" then length else -1 end' "$1"
  else
    [ -n "$JSON_NODE" ] || json_init_node
    "$JSON_NODE" -e 'let v=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); for (const k of process.argv[2].split(".").filter(Boolean)) { if (v==null) break; v=v[k]; } console.log(Array.isArray(v)?v.length:-1)' "$1" "$2"
  fi
}
# Artefact .deb linux/<arch> de `update check --json` : nom<TAB>taille<TAB>sha256
jdeb() {
  if [ "$JSON_TOOL" = jq ]; then
    jq -r --arg a "$2" '[.available.artifacts[]? | select(.os == "linux" and .format == "deb" and .arch == $a)] | if length == 1 then (.[0] | [.name, (.size|tostring), .sha256] | @tsv) else empty end' "$1"
  else
    [ -n "$JSON_NODE" ] || json_init_node
    "$JSON_NODE" -e 'const d=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const l=((d.available||{}).artifacts||[]).filter(a=>a&&a.os==="linux"&&a.format==="deb"&&a.arch===process.argv[2]); if (l.length===1) console.log([l[0].name,String(l[0].size),l[0].sha256].join("\t"))' "$1" "$2"
  fi
}
[ "$JSON_TOOL" = jq ] || { json_init_node; info "jq absent : lecture JSON via $JSON_NODE"; }

# --- Exécution sous le compte Timon (abaissement de droits uniquement) ----------
T_USER= T_UID= T_GID= T_HOMEDIR= T_RUNTIME= T_DATA= T_UNIT=
# as_user DÉLAI [--path P] -- commande… : stdin /dev/null, nouvelle session (pas de terminal),
# verrou fermé, environnement reconstruit, cwd /, umask 022.
as_user() {
  local to=$1; shift
  local upath=$STD_PATH
  if [ "${1:-}" = --path ]; then upath=$2; shift 2; fi
  [ "${1:-}" = -- ] && shift
  [ -n "$T_UID" ] && [ "$T_UID" != 0 ] || die $E_GENERIC "as_user appelé sans compte cible non-root"
  local envs=(HOME="$T_HOMEDIR" USER="$T_USER" LOGNAME="$T_USER" SHELL=/bin/sh PATH="$upath"
              LANG=C.UTF-8 TERM=dumb NO_COLOR=1)
  [ -z "$T_RUNTIME" ] || envs+=(XDG_RUNTIME_DIR="$T_RUNTIME" DBUS_SESSION_BUS_ADDRESS="unix:path=$T_RUNTIME/bus")
  [ -z "$T_DATA" ] || envs+=(TIMON_HOME="$T_DATA")
  ( cd / && umask 022 && exec setsid -w timeout -k 15 "$to" \
      setpriv --reuid="$T_UID" --regid="$T_GID" --init-groups --inh-caps=-all -- \
      /usr/bin/env -i "${envs[@]}" "$@" </dev/null 9>&- )
}
# ucmd NOM DÉLAI [--path P] -- commande… : stdout -> $RUN/NOM.out, stderr -> $RUN/NOM.err ; renvoie le code
ucmd() {
  local name=$1 to=$2; shift 2
  local rc=0
  as_user "$to" "$@" >"$RUN/$name.out" 2>"$RUN/$name.err" || rc=$?
  { printf '[%s] (compte %s) %s -> code %s\n' "$(ts)" "$T_USER" "$*" "$rc"
    clean <"$RUN/$name.out" | log_trim 200 | sed "s/^/    | /"
    clean <"$RUN/$name.err" | log_trim 100 | sed "s/^/    ! /"; } >>"$LOG"
  return "$rc"
}
# log_trim N : garde N lignes et coupe les lignes très longues (notes de version…) pour le journal.
log_trim() {
  awk -v max="$1" -v w=300 '
    NR <= max { if (length($0) > w) $0 = substr($0, 1, w) " … [" length($0) " caractères, coupé]"; print }
    END { if (NR > max) print "… [" NR - max " lignes de plus non journalisées]" }'
}
show_err() { cat -- "$RUN/$1.err" "$RUN/$1.out" 2>/dev/null | clean | sed "s/^/    /" | grep -v '^\s*$' | head -n 40 >&2 || true; }

set_target_user() { # nom -> T_* (depuis la base des comptes, source root)
  local ent
  ent=$(getent passwd -- "$1") || return 1
  IFS=: read -r T_USER _ T_UID T_GID _ T_HOMEDIR _ <<<"$ent"
  T_RUNTIME="/run/user/$T_UID"
  T_DATA= T_UNIT=
}
runtime_ok() { # bus utilisateur présent et appartenant au compte
  [ -d "$T_RUNTIME" ] && [ ! -L "$T_RUNTIME" ] && [ "$(stat -c %u -- "$T_RUNTIME")" = "$T_UID" ] && [ -S "$T_RUNTIME/bus" ]
}

# --- 2. Détection de l'installation Timon --------------------------------------
UID_MIN=$(awk '$1=="UID_MIN"{print $2}' /etc/login.defs 2>/dev/null); UID_MIN=${UID_MIN:-1000}
UID_MAX=$(awk '$1=="UID_MAX"{print $2}' /etc/login.defs 2>/dev/null); UID_MAX=${UID_MAX:-60000}

unit_timon_home() { # unité -> TIMON_HOME de l'unité, ou vide ; code 2 si chemin avec espaces
  local env h
  ucmd showenv 30 -- systemctl --user show -p Environment --value -- "$1" || return 1
  env=$(clean <"$RUN/showenv.out")
  case " $env" in *' "TIMON_HOME='*|*" 'TIMON_HOME="*) return 2 ;; esac
  h=$(printf '%s\n' "$env" | tr ' ' '\n' | sed -n 's/^TIMON_HOME=//p' | tail -n 1)
  printf '%s\n' "$h"
}

FOUND=()        # lignes « compte|uid|unité|données »
UNREACHABLE=()  # comptes avec unité timon mais sans gestionnaire systemd utilisateur joignable
detect() {
  local name uid home unit h rc
  while IFS=: read -r name _ uid _ _ home _; do
    case "$uid" in ""|*[!0-9]*) continue ;; esac
    [ "$uid" != 0 ] || continue
    if [ -z "$WANT_USER" ]; then
      [ "$uid" -ge "$UID_MIN" ] && [ "$uid" -le "$UID_MAX" ] || continue
    else
      [ "$name" = "$WANT_USER" ] || continue
    fi
    set_target_user "$name" || continue
    [ -d "$T_HOMEDIR" ] || continue
    if ! runtime_ok; then
      if ucmd lsfiles 30 -- /usr/bin/find "$T_HOMEDIR/.config/systemd/user" -maxdepth 1 -name 'timon-*.service' -print \
         && [ -s "$RUN/lsfiles.out" ]; then
        UNREACHABLE+=("$name (uid $uid)")
      fi
      continue
    fi
    ucmd units 30 -- systemctl --user list-unit-files --no-legend --no-pager --type=service -- 'timon-*.service' || continue
    while read -r unit _; do
      case "$unit" in timon-*.service) ;; *) continue ;; esac
      case "$unit" in timon-update-*) continue ;; esac   # unités transitoires de `update apply`
      [ -z "$WANT_UNIT" ] || [ "$unit" = "$WANT_UNIT" ] || continue
      rc=0; h=$(unit_timon_home "$unit") || rc=$?
      if [ "$rc" = 2 ]; then
        [ -n "$WANT_HOME" ] || die $E_DETECT "l'unité $unit de $name a un TIMON_HOME contenant des espaces : donnez-le avec --home."
        h=$WANT_HOME; rc=0
      fi
      [ "$rc" = 0 ] || continue
      if [ -z "$h" ]; then
        # Sans TIMON_HOME ce n'est pas une unité de daemon Timon, sauf si désignée par --unit.
        [ -n "$WANT_UNIT" ] && [ -d "$T_HOMEDIR/.timon" ] || continue
        h="$T_HOMEDIR/.timon"
        warn "unité $unit sans TIMON_HOME : dossier par défaut $h retenu (--unit)."
      fi
      case "$h$unit" in *[[:cntrl:]]*) continue ;; esac
      case "$h" in /*) ;; *) continue ;; esac
      [ -z "$WANT_HOME" ] || [ "$h" = "$WANT_HOME" ] || continue
      [ -d "$h" ] && [ ! -L "$h" ] && [ "$(stat -c %u -- "$h")" = "$uid" ] || { warn "unité $unit de $name : dossier $h absent ou pas au compte, ignorée."; continue; }
      FOUND+=("$name|$uid|$unit|$h")
    done <"$RUN/units.out"
  done < <(if [ -n "$WANT_USER" ]; then getent passwd -- "$WANT_USER" || true; else getent passwd; fi)
}

# Plusieurs unités pour un même dossier de données (dès 0.1.12 : timon-browser-* du navigateur
# intégré porte aussi TIMON_HOME) : `timon service status --json` dit laquelle est le daemon
# (ligne « unit : … », et browserHost.unit). Sans réponse claire : ambiguïté (code 5).
dedupe_found() {
  local cli f g a b c d n main browser i line kept=()
  cli=$(command -v timon 2>/dev/null) && cli=$(readlink -f -- "$cli") && path_is_root_safe "$cli" || return 0
  for f in "${FOUND[@]}"; do
    IFS='|' read -r a b c d <<<"$f"; n=0
    for g in "${FOUND[@]}"; do case "$g" in "$a|"*"|$d") n=$((n+1)) ;; esac; done
    if [ "$n" -le 1 ]; then kept+=("$f"); continue; fi
    set_target_user "$a"; T_DATA=$d
    main= browser=
    if ucmd svcstatus 60 -- "$cli" service status --json && jvalid "$RUN/svcstatus.out"; then
      browser=$(jget "$RUN/svcstatus.out" .browserHost.unit)
      i=0
      while line=$(jget "$RUN/svcstatus.out" ".lines[$i]") && [ -n "$line" ]; do
        case "$line" in unit*:*) main=$(printf '%s' "${line#*:}" | tr -d ' '); break ;; esac
        i=$((i+1)); [ "$i" -lt 50 ] || break
      done
    fi
    T_DATA=
    case "$main" in ''|*.service) ;; *) main="$main.service" ;; esac
    case "$browser" in ''|*.service) ;; *) browser="$browser.service" ;; esac
    if [ -n "$main" ]; then
      [ "$c" = "$main" ] && kept+=("$f")
    elif [ -n "$browser" ] && [ "$c" = "$browser" ]; then
      :
    else
      kept+=("$f")
    fi
  done
  FOUND=("${kept[@]}")
}

info "Détection de l'installation Timon…"
detect
[ "${#FOUND[@]}" -le 1 ] || dedupe_found
if [ "${#FOUND[@]}" -ne 1 ]; then
  if [ "${#FOUND[@]}" -eq 0 ]; then
    say "Aucune installation Timon trouvée (unité systemd utilisateur timon-*.service avec un dossier de données appartenant au compte)."
  else
    say "Plusieurs installations Timon trouvées :"
    for f in "${FOUND[@]}"; do IFS='|' read -r a b c d <<<"$f"; say "  - compte $a (uid $b), unité $c, données $d"; done
  fi
  if [ "${#UNREACHABLE[@]}" -gt 0 ]; then
    say "Comptes avec une unité timon mais sans gestionnaire systemd utilisateur actif (linger désactivé et personne connecté ?) :"
    for f in "${UNREACHABLE[@]}"; do say "  - $f"; done
  fi
  [ -z "$WANT_USER$WANT_UNIT$WANT_HOME" ] || say "Filtres appliqués : user='$WANT_USER' unit='$WANT_UNIT' home='$WANT_HOME'"
  die $E_DETECT "détection ambiguë ou vide : précisez --user / --unit / --home (ou maj-timon.conf). Rien n'a été choisi au hasard."
fi
IFS='|' read -r d_user d_uid d_unit d_home <<<"${FOUND[0]}"
set_target_user "$d_user"
T_UNIT=$d_unit T_DATA=$d_home
[ "$T_UID" = "$d_uid" ] || die $E_DETECT "uid incohérent pour $T_USER"
[ "$T_UID" != 0 ] || die $E_DETECT "refus : le compte Timon détecté est root."
LINGER=non; [ -e "/var/lib/systemd/linger/$T_USER" ] && LINGER=oui
info "Compte Timon : $T_USER (uid $T_UID, gid $T_GID), home $T_HOMEDIR, linger : $LINGER"
info "Unité : $T_UNIT — données : $T_DATA"

# --- 3. Commande timon et paquet (sources root : dpkg) ------------------------
TIMON_CLI=$(command -v timon 2>/dev/null) || die $E_ENV "commande timon introuvable dans $PATH"
TIMON_CLI_REAL=$(readlink -f -- "$TIMON_CLI")
path_is_root_safe "$TIMON_CLI_REAL" || die $E_ENV "$TIMON_CLI_REAL n'appartient pas à root ou est modifiable par d'autres."
PKG_LINE=$(dpkg -S "$TIMON_CLI_REAL" 2>/dev/null | head -n 1) || die $E_DETECT "$TIMON_CLI_REAL n'appartient à aucun paquet Debian : installation non packagée, non prise en charge."
PKG_NAME=${PKG_LINE%%:*}
case "$PKG_NAME" in ''|*[!a-z0-9.+-]*) die $E_INTERFACE "nom de paquet illisible : $PKG_LINE" ;; esac
PKG_VER=$(dpkg-query -W -f='${Version}' "$PKG_NAME") || die $E_DETECT "version du paquet $PKG_NAME illisible"
PKG_ISIZE_KB=$(dpkg-query -W -f='${Installed-Size}' "$PKG_NAME" 2>/dev/null || true)
case "$PKG_ISIZE_KB" in ''|*[!0-9]*) PKG_ISIZE_KB=0 ;; esac
DEB_ARCH=$(dpkg --print-architecture)
case "$(uname -m)" in x86_64|amd64) HOST_ARCH=x64 ;; aarch64|arm64) HOST_ARCH=arm64 ;; *) HOST_ARCH=$(uname -m) ;; esac
info "Paquet : $PKG_NAME $PKG_VER ($DEB_ARCH) — CLI : $TIMON_CLI -> $TIMON_CLI_REAL"
TB=$TIMON_CLI_REAL

# --- 4. Fonctions d'état (commandes documentées, sous le compte Timon) --------
read_status() { # -> $RUN/status.out validé ; variables ST_*
  ucmd status 120 -- "$TB" update status || { [ "${STATUS_QUIET:-0}" = 1 ] || show_err status; return 1; }
  jvalid "$RUN/status.out" || { status_bad "« timon update status » ne renvoie pas un objet JSON."; return 1; }
  ST_STATUS=$(jget "$RUN/status.out" .status)
  ST_DAEMON=$(jget "$RUN/status.out" .daemonVersion)
  ST_DATA=$(jget "$RUN/status.out" .dataVersion)
  ST_APPROVAL=$(jget "$RUN/status.out" .approvalRequired)
  ST_ERROR=$(jget "$RUN/status.out" .error)
  ST_BK_PATH=$(jget "$RUN/status.out" .backup.path)
  ST_BK_REQ=$(jget "$RUN/status.out" .backup.requiredBytes)
  ST_BK_AVAIL=$(jget "$RUN/status.out" .backup.availableBytes)
  case "$ST_STATUS" in pending|ready|applying|failed) ;; *) status_bad "« update status » : champ status inattendu « $ST_STATUS »."; return 1 ;; esac
  case "$ST_DAEMON" in [0-9]*) ;; *) status_bad "« update status » : daemonVersion inattendu « $ST_DAEMON »."; return 1 ;; esac
  case "$ST_DAEMON" in *[!A-Za-z0-9.+~-]*) status_bad "« update status » : daemonVersion invalide."; return 1 ;; esac
  return 0
}
# Réponse inattendue de « update status » : arrêt (code 6), sauf pendant une attente (STATUS_QUIET=1) où
# un état transitoire ou une réponse partielle déclenche simplement un nouvel essai.
STATUS_LAST_ERR=
status_bad() {
  STATUS_LAST_ERR=$1
  [ "${STATUS_QUIET:-0}" = 1 ] && return 0
  show_err status; die $E_INTERFACE "$1"
}

listening_socks() { # adresses:ports TCP en écoute des processus de l'unité (source noyau : /proc/PID/cgroup)
  local cg
  ucmd cgroup 30 -- systemctl --user show -p ControlGroup --value -- "$T_UNIT" || return 0
  cg=$(head -n 1 "$RUN/cgroup.out")
  case "$cg" in "/user.slice/user-$T_UID.slice/user@$T_UID.service/"*) ;; *) return 0 ;; esac
  case "$cg" in *..*|*[!A-Za-z0-9@_.:/-]*) return 0 ;; esac
  ss -ltnpH 2>/dev/null | while read -r _ _ _ laddr _ procs; do
    port=${laddr##*:}
    for pid in $(printf '%s' "$procs" | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u); do
      if grep -qxF -e "0::$cg" /proc/"$pid"/cgroup 2>/dev/null || grep -q -e "^0::$cg/" /proc/"$pid"/cgroup 2>/dev/null; then
        printf '%s\n' "$laddr"
      fi
    done
  done | sort -u | tr '\n' ' ' | sed 's/ $//'
}
ports_of() { printf '%s\n' $1 | sed 's/.*://' | grep -E '^[0-9]+$' | sort -un | tr '\n' ' ' | sed 's/ $//'; }
is_loopback() { case "$1" in 127.*:*|'[::1]:'*|'[::ffff:127.'*) return 0 ;; *) return 1 ;; esac; }
# proxy_probe -> code HTTP (000 = pas de réponse) de PROXY_URL, via PROXY_IP / PROXY_CACERT si donnés
proxy_probe() {
  local host port args=(-s -o /dev/null -w '%{http_code}' --max-time 15 --proto '=https,http' --max-redirs 0)
  [ -z "$PROXY_CACERT" ] || args+=(--cacert "$PROXY_CACERT")
  if [ -n "$PROXY_IP" ]; then
    host=${PROXY_URL#*://}; host=${host%%/*}; port=443
    case "$PROXY_URL" in http://*) port=80 ;; esac
    case "$host" in *:*) port=${host##*:}; host=${host%:*} ;; esac
    case "$PROXY_IP" in *:*) args+=(--resolve "$host:$port:[$PROXY_IP]") ;; *) args+=(--resolve "$host:$port:$PROXY_IP") ;; esac
  fi
  curl "${args[@]}" -- "$PROXY_URL" 2>/dev/null || true
}
proxy_ok() { case "$1" in [1-4][0-9][0-9]) return 0 ;; *) return 1 ;; esac; }
# Drop-ins locaux (ex. 50-umask.conf ajouté par l'admin) de l'unité Timon et de ses unités sœurs
# (même identifiant : timon-browser-<id> dès 0.1.12). `timon update apply` réécrit les unités :
# on vérifie après coup qu'aucun drop-in chargé avant ne manque. Sortie : un chemin par ligne.
dropins() {
  local pat=$T_UNIT id
  id=${T_UNIT%.service}; id=${id##*-}
  case "$id" in ''|*[!A-Za-z0-9]*) ;; *) case "$T_UNIT" in timon-*-"$id".service) pat="timon-*-$id.service" ;; esac ;; esac
  ucmd dropins 30 -- systemctl --user show -p DropInPaths --value -- "$pat" || return 0
  clean <"$RUN/dropins.out" | tr ' ' '\n' | grep '^/' | sort -u
}
app_port() { # port de l'app web selon `timon app status --json`
  ucmd appstatus 60 -- "$TB" app status --json || return 1
  jvalid "$RUN/appstatus.out" || return 1
  jget "$RUN/appstatus.out" .listen.port
}
missions_running() { # -> nombre de missions vivantes (timon health --json : liveMissions)
  ucmd health 60 -- "$TB" health --json || { show_err health; return 1; }
  jvalid "$RUN/health.out" || return 1
  local n; n=$(jget "$RUN/health.out" .liveMissions)
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$n"
}
check_missions() { # $1 = moment
  local n
  if ! n=$(missions_running); then
    [ "$FORCE_MISSIONS" = 1 ] && { warn "impossible de compter les missions ($1) ; --force-missions : on continue."; return 0; }
    die $E_MISSIONS "impossible de savoir si des missions tournent (timon health --json) : arrêt. --force-missions pour passer outre."
  fi
  MISSIONS=$n
  if [ "$n" -gt 0 ]; then
    if [ "$FORCE_MISSIONS" = 1 ]; then warn "$n mission(s) vivante(s) ($1) : --force-missions, elles seront coupées par la bascule."
    else die $E_MISSIONS "$n mission(s) vivante(s) ($1) : relancez quand elles sont finies, ou avec --force-missions."; fi
  else
    info "Missions vivantes ($1) : 0"
  fi
}
free_bytes_user() {
  ucmd df 30 -- df -B1 --output=avail -- "$T_DATA" || return 1
  tail -n 1 "$RUN/df.out" | tr -d ' '
}
free_bytes_root() { df -B1 --output=avail -- "$1" | tail -n 1 | tr -d ' '; }
human() { awk -v b="$1" 'BEGIN{ split("o Kio Mio Gio Tio",u," "); i=1; while (b>=1024 && i<5){b/=1024;i++}; printf "%.1f %s", b, u[i] }'; }
# Ordre semver de Timon (0.2.0-beta.1 < 0.2.0) traduit pour dpkg (« - » -> « ~ »).
vgt() { dpkg --compare-versions "${1/-/\~}" gt "${2/-/\~}"; }

# --- 5. État actuel ------------------------------------------------------------
info "Lecture de l'état Timon…"
read_status || die $E_INTERFACE "« timon update status » a échoué : daemon arrêté, ou CLI qui vise un autre port (daemon.listen absent de timon.config.json ?)."
[ "$ST_STATUS" != failed ] || die $E_APPROVE "« update status » est en échec : ${ST_ERROR:-voir le journal du daemon}. Corrigez avant de relancer."
info "update status : status=$ST_STATUS daemonVersion=$ST_DAEMON dataVersion=$ST_DATA approvalRequired=$ST_APPROVAL"
ucmd svc 60 -- systemctl --user is-active -- "$T_UNIT" || true
SVC_STATE=$(clean <"$RUN/svc.out" | sed -n 1p)
info "Service $T_UNIT : ${SVC_STATE:-inconnu}"

SOCKS_BEFORE=$(listening_socks || true)
PORTS_BEFORE=$(ports_of "$SOCKS_BEFORE")
APP_PORT_BEFORE=$(app_port || true)
case "$APP_PORT_BEFORE" in ''|*[!0-9]*) APP_PORT_BEFORE= ;; esac
info "Ports en écoute de l'unité : ${SOCKS_BEFORE:-aucun} — app web : ${APP_PORT_BEFORE:-inconnu}"
PROXY_BEFORE=
if [ -n "$PROXY_URL" ] && [ "$ST_STATUS" != pending ]; then
  PROXY_BEFORE=$(proxy_probe)
  info "Reverse proxy $PROXY_URL : HTTP $PROXY_BEFORE$(proxy_ok "$PROXY_BEFORE" || echo ' (EN ÉCHEC déjà avant la mise à jour)')"
fi
DROPINS_BEFORE=$(dropins || true)
info "Drop-ins locaux chargés : $(printf '%s\n' "$DROPINS_BEFORE" | grep -c '^/' || true)"
printf '%s\n' "$DROPINS_BEFORE" | grep '^/' | sed 's/^/    /' >>"$LOG" || true
EXPECTED_PORT=${WANT_PORT:-$APP_PORT_BEFORE}
if [ -n "$WANT_PORT" ] && [ -n "$APP_PORT_BEFORE" ] && [ "$WANT_PORT" != "$APP_PORT_BEFORE" ]; then
  warn "port attendu $WANT_PORT mais l'app écoute aujourd'hui sur $APP_PORT_BEFORE : vérifiez le reverse proxy."
fi
if vgt "$ST_DAEMON" "$PKG_VER"; then
  die $E_DETECT "le service tourne en $ST_DAEMON, plus récent que le paquet $PKG_VER : situation anormale, rien n'est fait."
fi

# Variables des étapes (définies dans tous les chemins).
TARGET= CHANNEL= CK_STATE= CK_CHANNEL= CK_PUBLISHED=
NEED_INSTALL=0 NEED_APPLY=0 NEED_APPROVE=0 RESUME_PENDING=0
M_VERSION= M_NAME= M_URL= M_SIZE= M_SHA= X_NAME= X_SIZE= X_SHA= DEB= MISSIONS=? DISK_OK=1
OPT_DIR=$(dirname -- "$(dirname -- "$TIMON_CLI_REAL")")
MARGIN=$(( 512 * 1048576 ))

# Reprise d'une approbation en attente : le daemon ne sert alors QUE /api/update/* (update
# check, health, app status indisponibles) : on passe directement à l'approbation.
if [ "$ST_STATUS" = pending ]; then
  [ "$ST_DAEMON" = "$PKG_VER" ] || die $E_DETECT "approbation en attente pour $ST_DAEMON mais paquet installé $PKG_VER : situation anormale."
  RESUME_PENDING=1 TARGET=$ST_DAEMON NEED_APPROVE=1 MISSIONS=0
  info "Une approbation est en attente pour $ST_DAEMON : reprise directe à l'approbation."
fi

# --- 6. Manifeste signé ----------------------------------------------------------
b64_ok() { [ -s "$1" ] && ! LC_ALL=C grep -q '[^A-Za-z0-9+/=]' "$1"; }
verify_manifest() { # $1 = canal -> M_VERSION M_NAME M_URL M_SIZE M_SHA
  local ch=$1 m="$RUN/manifest.json" p="$RUN/payload.json" key exp now
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --max-time 60 --max-filesize 10000000 \
       -o "$m" -- "$MANIFEST_URL" || die $E_MANIFEST "téléchargement du manifeste impossible ($MANIFEST_URL)."
  jvalid "$m" || die $E_MANIFEST "manifeste illisible (JSON invalide)."
  [ "$(jget "$m" .keyId)" = "$RELEASE_KEY_ID" ] \
    || die $E_MANIFEST "manifeste signé avec une clé inconnue ($(jget "$m" .keyId)) : l'éditeur a peut-être changé de clé, mettre à jour les clés du script depuis install.sh officiel."
  [ "$(jget "$m" .p256.keyId)" = "$RELEASE_P256_KEY_ID" ] \
    || die $E_MANIFEST "signature P-256 avec une clé inconnue ($(jget "$m" .p256.keyId)) : mettre à jour les clés du script."
  jget_raw "$m" .payload | tr -d '\n' >"$RUN/payload.b64"
  jget_raw "$m" .sig | tr -d '\n' >"$RUN/sig.b64"
  jget_raw "$m" .p256.sig | tr -d '\n' >"$RUN/p256.b64"
  for f in payload sig p256; do b64_ok "$RUN/$f.b64" || die $E_MANIFEST "manifeste malformé (champ $f)."; done
  openssl base64 -d -A -in "$RUN/payload.b64" -out "$p" && openssl base64 -d -A -in "$RUN/sig.b64" -out "$RUN/sig.bin" \
    && openssl base64 -d -A -in "$RUN/p256.b64" -out "$RUN/p256.der" || die $E_MANIFEST "manifeste malformé (base64)."
  { printf '%s\000' "$SIGNATURE_DOMAIN"; cat -- "$p"; } >"$RUN/signed.bin"
  printf '%s\n' "$RELEASE_P256_PUBLIC_KEY" >"$RUN/p256.pem"
  printf '%s\n' "$RELEASE_PUBLIC_KEY" >"$RUN/ed25519.pem"
  openssl dgst -sha256 -verify "$RUN/p256.pem" -signature "$RUN/p256.der" "$RUN/signed.bin" >/dev/null 2>&1 \
    || die $E_MANIFEST "signature P-256 du manifeste INVALIDE : rien n'est installé."
  openssl pkeyutl -verify -pubin -inkey "$RUN/ed25519.pem" -rawin -in "$RUN/signed.bin" -sigfile "$RUN/sig.bin" >/dev/null 2>&1 \
    || die $E_MANIFEST "signature Ed25519 du manifeste INVALIDE : rien n'est installé."
  jvalid "$p" || die $E_MANIFEST "contenu du manifeste illisible."
  [ "$(jget "$p" .schema)" = 1 ] || die $E_INTERFACE "format du manifeste inconnu (schema $(jget "$p" .schema)) : script à adapter."
  # Un manifeste expiré peut être un ancien manifeste rejoué, qui épinglerait une vieille version.
  exp=$(jget "$p" .expiresAt); now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  case "$exp" in 20[0-9][0-9]-[01][0-9]-[0-3][0-9]T*) ;; *) die $E_MANIFEST "date d'expiration du manifeste illisible." ;; esac
  [[ "$exp" > "$now" ]] || die $E_MANIFEST "le manifeste a expiré ($exp) : réessayez plus tard."
  M_VERSION=$(jget "$p" ".channels.$ch.version")
  [ -n "$M_VERSION" ] || die $E_MANIFEST "aucune version publiée sur le canal $ch."
  case "$M_VERSION" in [0-9]*) ;; *) die $E_MANIFEST "version invalide dans le manifeste." ;; esac
  case "$M_VERSION" in *[!A-Za-z0-9.+~-]*) die $E_MANIFEST "version invalide dans le manifeste." ;; esac
  key="linux-$HOST_ARCH-deb"
  M_NAME=$(jget "$p" ".channels.$ch.artifacts.$key.name")
  M_URL=$(jget "$p" ".channels.$ch.artifacts.$key.url")
  M_SIZE=$(jget "$p" ".channels.$ch.artifacts.$key.size")
  M_SHA=$(jget "$p" ".channels.$ch.artifacts.$key.sha256" | tr 'A-F' 'a-f')
  [ -n "$M_NAME" ] || die $E_MANIFEST "pas de paquet $key sur le canal $ch."
  case "$M_NAME" in .*|*[!A-Za-z0-9._+~-]*|'') die $E_MANIFEST "nom de paquet invalide : $M_NAME" ;; esac
  case "$M_URL" in https://*) ;; *) die $E_MANIFEST "adresse du paquet non HTTPS : $M_URL" ;; esac
  case "$M_URL" in *[[:space:]]*) die $E_MANIFEST "adresse du paquet invalide." ;; esac
  case "$M_SIZE" in ''|*[!0-9]*) die $E_MANIFEST "taille du paquet invalide." ;; esac
  case "$M_SHA" in *[!0-9a-f]*|'') die $E_MANIFEST "SHA-256 du paquet invalide." ;; esac
  [ "${#M_SHA}" -eq 64 ] || die $E_MANIFEST "SHA-256 du paquet invalide."
}

if [ "$RESUME_PENDING" = 0 ]; then
  # --- 7. Mise à jour disponible ? ---------------------------------------------
  info "timon update check --json…"
  if ! ucmd check 180 -- "$TB" update check --json; then
    show_err check
    die $E_CHECK "« timon update check » a échoué (liste des versions illisible ou non vérifiée : voir le journal du daemon)."
  fi
  jvalid "$RUN/check.out" || die $E_INTERFACE "« update check --json » ne renvoie pas un objet JSON."
  CK_STATE=$(jget "$RUN/check.out" .state)
  CK_CHANNEL=$(jget "$RUN/check.out" .channel)
  CK_VERSION=$(jget "$RUN/check.out" .available.version)
  CK_PUBLISHED=$(jget "$RUN/check.out" .available.publishedAt)
  CHANNEL=${WANT_CHANNEL:-$CK_CHANNEL}
  case "$CHANNEL" in stable|beta) ;; *) die $E_INTERFACE "canal inconnu renvoyé par update check : « $CK_CHANNEL » (forcez --channel)." ;; esac
  info "update check : state=$CK_STATE installé=$(jget "$RUN/check.out" .installed) canal=$CK_CHANNEL disponible=${CK_VERSION:-—}"
  case "$CK_STATE" in
    available)
      case "$CK_VERSION" in [0-9]*) ;; *) die $E_INTERFACE "update check : available.version inattendu." ;; esac
      case "$CK_VERSION" in *[!A-Za-z0-9.+~-]*) die $E_INTERFACE "update check : version invalide." ;; esac
      TARGET=$CK_VERSION ;;
    up_to_date) ;;
    off) die $E_CHECK "la vérification des mises à jour est désactivée (TIMON_UPDATES_CHECK) : réactivez-la." ;;
    unchecked|failed) die $E_CHECK "update check : état « $CK_STATE » (pas de liste vérifiée). Réessayez plus tard." ;;
    *) die $E_INTERFACE "update check : état inconnu « $CK_STATE »." ;;
  esac
  FORCED_CHANNEL=0
  [ -z "$WANT_CHANNEL" ] || [ "$WANT_CHANNEL" = "$CK_CHANNEL" ] || FORCED_CHANNEL=1

  [ -n "$TARGET" ] && vgt "$TARGET" "$PKG_VER" && NEED_INSTALL=1
  vgt "$PKG_VER" "$ST_DAEMON" && NEED_APPLY=1
  [ "$NEED_INSTALL" = 1 ] || [ -z "$TARGET" ] || TARGET=$PKG_VER
  if [ "$NEED_INSTALL$NEED_APPLY" = 00 ] && [ "$FORCED_CHANNEL" = 0 ]; then
    info "Timon est à jour ($PKG_VER, service $ST_DAEMON, canal $CK_CHANNEL). Rien à faire."
    exit $E_OK
  fi
  [ "$NEED_APPLY" = 1 ] && info "Le service ($ST_DAEMON) est en retard sur le paquet installé ($PKG_VER) : bascule à faire."

  # --- 8. Manifeste signé (seulement s'il faut installer un paquet) -------------
  if [ "$NEED_INSTALL" = 1 ] || [ "$FORCED_CHANNEL" = 1 ]; then
    info "Manifeste signé : téléchargement et vérification des signatures…"
    verify_manifest "$CHANNEL"
    info "Manifeste vérifié (P-256 + Ed25519) : Timon $M_VERSION (canal $CHANNEL), $M_NAME, $(human "$M_SIZE"), sha256 $M_SHA"
    if [ "$FORCED_CHANNEL" = 1 ]; then
      TARGET=$M_VERSION NEED_INSTALL=0
      vgt "$TARGET" "$PKG_VER" && NEED_INSTALL=1
      if [ "$NEED_INSTALL$NEED_APPLY" = 00 ]; then
        info "Rien à faire : canal $CHANNEL en $M_VERSION, paquet installé $PKG_VER, service $ST_DAEMON."
        exit $E_OK
      fi
    elif [ "$TARGET" != "$M_VERSION" ]; then
      die $E_MANIFEST "désaccord de version : daemon $TARGET, manifeste signé $M_VERSION. Réessayez plus tard (publication en cours ?)."
    fi
    # Recoupement avec le daemon (source non fiable, mais tout désaccord arrête tout).
    if [ "$FORCED_CHANNEL" = 0 ]; then
      IFS=$'\t' read -r X_NAME X_SIZE X_SHA < <(jdeb "$RUN/check.out" "$HOST_ARCH" || true) || true
      if [ -n "$X_SHA" ]; then
        [ "$X_SHA" = "$M_SHA" ] && [ "$X_NAME" = "$M_NAME" ] && [ "$X_SIZE" = "$M_SIZE" ] \
          || die $E_MANIFEST "désaccord entre le manifeste ($M_NAME $M_SIZE $M_SHA) et le daemon ($X_NAME $X_SIZE $X_SHA)."
        info "Recoupement avec update check : nom, taille et SHA-256 identiques."
      else
        warn "update check ne liste pas d'artefact deb linux-$HOST_ARCH : seul le manifeste signé fait foi."
      fi
    fi
  fi
  [ -n "$TARGET" ] || TARGET=$PKG_VER

  # --- 9. Espace disque ---------------------------------------------------------
  ISIZE=$(( PKG_ISIZE_KB * 1024 ))
  BK_REQ=$ST_BK_REQ
  case "$BK_REQ" in ''|*[!0-9]*)
    ucmd du 600 -- du -sb --exclude=backups -- "$T_DATA" || true
    BK_REQ=$(awk 'NR==1{print $1}' "$RUN/du.out"); case "$BK_REQ" in ''|*[!0-9]*) BK_REQ=0 ;; esac
    warn "taille de sauvegarde non fournie par update status : estimation par du = $(human "$BK_REQ")." ;;
  esac
  NEED_DATA=$(( BK_REQ + BK_REQ / 10 + ISIZE + MARGIN ))   # sauvegarde pre-<version> + copie de la release
  NEED_ROOT=$(( ${M_SIZE:-0} * 2 + MARGIN ))
  NEED_OPT=$(( ISIZE + ISIZE / 5 + MARGIN ))
  FREE_DATA=$(free_bytes_user || echo 0); case "$FREE_DATA" in ''|*[!0-9]*) FREE_DATA=0 ;; esac
  FREE_ROOT=$(free_bytes_root "$BASE") || die $E_DISK "df impossible sur $BASE"
  FREE_OPT=$(free_bytes_root "$OPT_DIR") || die $E_DISK "df impossible sur $OPT_DIR"
  info "Espace : données $(human "$FREE_DATA") libres (besoin ~$(human "$NEED_DATA")), $BASE $(human "$FREE_ROOT"), $OPT_DIR $(human "$FREE_OPT")"
  [ "$FREE_DATA" -ge "$NEED_DATA" ] || { warn "espace insuffisant pour la sauvegarde Timon dans $T_DATA."; DISK_OK=0; }
  if [ "$NEED_INSTALL" = 1 ]; then
    [ "$FREE_ROOT" -ge "$NEED_ROOT" ] || { warn "espace insuffisant dans $BASE pour le téléchargement."; DISK_OK=0; }
    [ "$FREE_OPT" -ge "$NEED_OPT" ] || { warn "espace insuffisant dans $OPT_DIR pour le paquet."; DISK_OK=0; }
  fi

  # --- 10. Missions --------------------------------------------------------------
  if [ "$MODE" = check ]; then MISSIONS=$(missions_running || echo '?'); else check_missions "avant installation"; fi
fi

# --- 11. Plan --------------------------------------------------------------------
hr
say "PLAN"
say "  Compte Timon     : $T_USER (uid $T_UID) — unité $T_UNIT — données $T_DATA"
say "  Installé         : paquet $PKG_NAME $PKG_VER — service $ST_DAEMON (status $ST_STATUS)"
say "  Version visée    : $TARGET${CHANNEL:+ (canal $CHANNEL${CK_PUBLISHED:+, publiée $CK_PUBLISHED})}"
[ "$NEED_INSTALL" = 0 ] || say "  Paquet           : $M_NAME — sha256 $M_SHA — manifeste signé vérifié"
say "  Ports            : unité ${PORTS_BEFORE:-?} — app web ${APP_PORT_BEFORE:-?} — attendu ${EXPECTED_PORT:-?}"
say "  Missions         : $MISSIONS — espace disque : $([ "$DISK_OK" = 1 ] && echo suffisant || echo INSUFFISANT)"
say "  Étapes :"
[ "$NEED_INSTALL" = 0 ] || say "    - téléchargement et vérification du .deb (root), puis apt-get install --no-remove"
{ [ "$NEED_INSTALL" = 1 ] || [ "$NEED_APPLY" = 1 ]; } && say "    - (compte $T_USER) timon update apply"
say "    - (compte $T_USER) timon update approve <version lue dans update status>, si Timon le demande$([ "$ALLOW_DESTRUCTIVE" = 1 ] && echo ' (migrations destructrices acceptées)' || echo ' (arrêt si migration destructrice)')"
say "    - contrôles : version, timon doctor, ports et adresses d'écoute${PROXY_URL:+, reverse proxy}, résumé"
hr
if [ "$MODE" = check ]; then
  [ "$DISK_OK" = 1 ] || warn "espace disque insuffisant : la mise à jour réelle s'arrêterait."
  case "$MISSIONS" in 0) ;; *) warn "missions vivantes : $MISSIONS — la mise à jour réelle s'arrêterait (sauf --force-missions)." ;; esac
  info "--check : rien n'a été installé."
  exit $E_CHECK_AVAILABLE
fi
[ "$DISK_OK" = 1 ] || die $E_DISK "espace disque insuffisant (voir ci-dessus)."

# --- 12. Téléchargement et vérification du paquet (dossier root 700) --------------
verify_deb() { # $1 = libellé du contrôle
  local sum size pkg ver arch
  [ -f "$DEB" ] && [ ! -L "$DEB" ] && [ "$(stat -c %u -- "$DEB")" = 0 ] || die $E_PACKAGE "paquet absent ou pas à root : $DEB"
  path_is_root_safe "$(dirname -- "$DEB")" || die $E_PACKAGE "dossier du paquet non sûr : $(dirname -- "$DEB")"
  size=$(stat -c %s -- "$DEB")
  [ "$size" = "$M_SIZE" ] || die $E_PACKAGE "taille du paquet $size != manifeste $M_SIZE"
  sum=$(sha256sum -- "$DEB" | awk '{print $1}')
  [ "$sum" = "$M_SHA" ] || die $E_PACKAGE "SHA-256 du paquet $sum != manifeste $M_SHA"
  pkg=$(dpkg-deb -f "$DEB" Package) ver=$(dpkg-deb -f "$DEB" Version) arch=$(dpkg-deb -f "$DEB" Architecture)
  [ "$pkg" = "$PKG_NAME" ] || die $E_PACKAGE "le paquet s'appelle « $pkg », attendu « $PKG_NAME »"
  [ "$ver" = "$TARGET" ] || die $E_PACKAGE "le paquet est en version « $ver », attendu « $TARGET »"
  [ "$arch" = "$DEB_ARCH" ] || [ "$arch" = all ] || die $E_PACKAGE "architecture « $arch » != $DEB_ARCH"
  info "$1 : $M_NAME, $(human "$size"), SHA-256 $sum, $pkg $ver $arch"
}
if [ "$NEED_INSTALL" = 1 ]; then
  info "Téléchargement de $M_URL…"
  DEB="$RUN/$M_NAME"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --max-time 1800 \
       --max-filesize $(( M_SIZE + 1 )) -o "$DEB" -- "$M_URL" || die $E_PACKAGE "téléchargement du paquet impossible : $M_URL"
  chmod 600 -- "$DEB"
  verify_deb "Paquet vérifié en root"
  NEW_ISIZE=$(dpkg-deb -f "$DEB" Installed-Size 2>/dev/null || true)
  case "$NEW_ISIZE" in ''|*[!0-9]*) NEW_ISIZE=0 ;; esac
  NEW_ISIZE=$(( NEW_ISIZE * 1024 ))
  if [ "$NEW_ISIZE" -gt 0 ] && [ "$FREE_OPT" -lt $(( NEW_ISIZE + NEW_ISIZE / 5 + MARGIN )) ]; then
    die $E_DISK "espace insuffisant dans $OPT_DIR pour $(human "$NEW_ISIZE") déployés."
  fi
fi

# --- 13. Dry-run : simulation apt et arrêt ---------------------------------------
if [ "$MODE" = dryrun ]; then
  if [ -n "$DEB" ]; then
    info "Simulation apt (apt-get -s install) :"
    apt-get -s install --no-remove "$DEB" </dev/null 9>&- 2>&1 | sed 's/^/    /' || warn "la simulation apt signale un problème (voir ci-dessus)."
  fi
  info "--dry-run : rien n'a été installé ni basculé (le paquet téléchargé est supprimé)."
  exit $E_OK
fi

info "Rappel : ce script ne fait pas de snapshot de la VM (à faire avant, si vous le souhaitez)."
# À partir d'ici le système change : une coupure SSH (SIGHUP) ne doit pas arrêter le script entre
# l'installation, la bascule et l'approbation (Timon resterait en « pending », app web hors service).
# Ctrl-C (INT) et TERM restent actifs. La sortie continue d'aller dans le journal (tee ignore HUP/PIPE).
trap '' HUP

# --- 14. Installation (root) -------------------------------------------------------
if [ -n "$DEB" ]; then
  FINAL="$PKG_DIR/$M_NAME"
  mv -f -- "$DEB" "$FINAL"; DEB=$FINAL
  verify_deb "Paquet revérifié juste avant apt"   # dossier root 700
  info "apt-get install de $DEB…"
  # SIGHUP ignoré : une coupure SSH ne doit pas interrompre dpkg en plein milieu.
  if ! ( umask 022; trap "" HUP; exec env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-remove \
        -o DPkg::Lock::Timeout=600 -o Dpkg::Use-Pty=0 \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$DEB" </dev/null 9>&- ); then
    die $E_APT "apt-get install a échoué : le paquet $PKG_VER reste en place, le service n'a pas été touché."
  fi
  NEWV=$(dpkg-query -W -f='${Version}' "$PKG_NAME")
  [ "$NEWV" = "$TARGET" ] || die $E_APT "après apt, dpkg indique $PKG_NAME $NEWV au lieu de $TARGET."
  info "Paquet installé : $PKG_NAME $NEWV"
  PKG_VER=$NEWV
  ls -1t -- "$PKG_DIR"/*.deb 2>/dev/null | tail -n +4 | while read -r old; do rm -f -- "$old"; done || true
fi

# --- 15. Bascule du service (compte Timon) -----------------------------------------
# `timon update apply` écrit le PATH de l'appelant dans l'unité : on lui donne le PATH actuel
# du service, sans les dossiers de la release précédente (sinon claude/codex disparaissent).
service_path() {
  local p
  ucmd showenv2 30 -- systemctl --user show -p Environment --value -- "$T_UNIT" || { printf '%s\n' "$STD_PATH"; return; }
  p=$(clean <"$RUN/showenv2.out" | tr ' ' '\n' | sed -n 's/^PATH=//p' | tail -n 1)
  p=$(printf '%s' "$p" | tr ':' '\n' | grep '^/' | grep -v '/desktop-runtime/releases/' | awk '!seen[$0]++' | paste -sd: -)
  printf '%s\n' "${p:-$STD_PATH}"
}
read_status || die $E_APPLY "« update status » a échoué après l'installation."
if vgt "$PKG_VER" "$ST_DAEMON"; then
  check_missions "avant la bascule"
  UPATH=$(service_path)
  info "timon update apply (compte $T_USER)…"
  if ! ucmd apply 1800 --path "$UPATH" -- "$TB" update apply; then
    cat -- "$RUN/apply.out" "$RUN/apply.err" | clean | sed "s/^/    /" | tail -n 30 >&2
    ucmd applylog 30 -- tail -n 40 -- "$T_DATA/desktop-runtime/update-apply.log" || true
    clean <"$RUN/applylog.out" | sed "s/^/    log: /" >&2 || true
    die $E_APPLY "timon update apply a échoué : selon la doc, le service précédent est restauré et les données intactes. Détails : $T_DATA/desktop-runtime/update-apply.log"
  fi
  clean <"$RUN/apply.out" | sed "s/^/    /"
fi

# --- 16. Approbation automatique ----------------------------------------------------
RC_FINAL=$E_OK
# Pendant le redémarrage du daemon, « no Timon daemon answers » est normal : pas affiché
# (il reste dans le journal) ; la dernière erreur n'est montrée qu'en cas d'échec final.
wait_status() { # attend que status quitte « applying » (max $1 s)
  local end=$(( $(date +%s) + $1 ))
  while :; do
    STATUS_LAST_ERR=
    if STATUS_QUIET=1 read_status; then [ "$ST_STATUS" != applying ] && return 0; fi
    [ "$(date +%s)" -lt "$end" ] || { show_err status; [ -z "$STATUS_LAST_ERR" ] || warn "dernière réponse : $STATUS_LAST_ERR"; return 1; }
    sleep 5
  done
}
wait_status 600 || die $E_APPLY "le daemon ne répond pas (ou reste en « applying ») après la bascule."
[ "$ST_DAEMON" = "$PKG_VER" ] || die $E_APPLY "le service tourne en $ST_DAEMON au lieu de $PKG_VER : la bascule n'a pas eu lieu (voir timon doctor)."
if [ "$ST_STATUS" = pending ]; then
  NDM=$(jlen "$RUN/status.out" .destructiveMigrations)
  [ "$NDM" != -1 ] || die $E_INTERFACE "update status : destructiveMigrations n'est pas une liste."
  info "Approbation demandée par Timon pour $ST_DAEMON (données $ST_DATA) — migrations destructrices : $NDM — sauvegarde : ${ST_BK_PATH:-?}"
  [ "$NDM" = 0 ] || jget "$RUN/status.out" .destructiveMigrations | sed 's/^/    /'
  if [ -n "$ST_BK_REQ" ] && [ -z "${ST_BK_REQ//[0-9]/}" ] && [ -n "$ST_BK_AVAIL" ] && [ -z "${ST_BK_AVAIL//[0-9]/}" ]; then
    [ "$ST_BK_AVAIL" -ge $(( ST_BK_REQ + ST_BK_REQ / 10 )) ] || die $E_DISK "espace insuffisant pour la sauvegarde avant migration : rien n'est approuvé."
  else
    warn "update status ne donne pas la place requise/disponible pour la sauvegarde : contrôle d'espace non fait par le script."
  fi
  if [ "$NDM" != 0 ] && [ "$ALLOW_DESTRUCTIVE" != 1 ]; then
    hr
    say "!!! Timon $ST_DAEMON annonce $NDM migration(s) DESTRUCTRICE(S) (liste ci-dessus) : approbation NON donnée."
    say "!!! Timon reste en attente d'approbation : l'app web est indisponible tant que ce n'est pas approuvé."
    say "!!! Après lecture : relancez avec --allow-destructive (la reprise est directe), ou approuvez à la main."
    hr
    die $E_DESTRUCTIVE "migrations destructrices non approuvées automatiquement (--allow-destructive pour les accepter)."
  fi
  [ "$NDM" = 0 ] || warn "--allow-destructive : approbation de $NDM migration(s) destructrice(s)."
  APPROVE_VER=$ST_DAEMON   # la version lue dans update status, jamais devinée
  info "timon update approve $APPROVE_VER (compte $T_USER)…"
  if ! ucmd approve 3600 -- "$TB" update approve "$APPROVE_VER"; then
    cat -- "$RUN/approve.out" "$RUN/approve.err" | clean | sed "s/^/    /" | tail -n 30 >&2
    die $E_APPROVE "timon update approve $APPROVE_VER a échoué (voir ci-dessus et timon update status)."
  fi
  wait_status 1800 || die $E_APPROVE "la migration ne s'est pas terminée dans le délai."
  [ "$ST_STATUS" = ready ] || die $E_APPROVE "après approbation, status=$ST_STATUS : ${ST_ERROR:-voir le journal du daemon}"
  info "Approbation faite, status=ready."
  BKF=$(jget "$RUN/status.out" .backup.failure)
  if [ -n "$BKF" ]; then
    warn "Timon signale un échec de sauvegarde avant migration : $BKF"
    RC_FINAL=$E_POSTCHECK
  fi
elif [ "$ST_STATUS" != ready ]; then
  die $E_APPROVE "status inattendu après la bascule : $ST_STATUS ${ST_ERROR:-}"
fi

# --- 17. Vérifications finales -------------------------------------------------------
read_status || die $E_POSTCHECK "« update status » ne répond plus."
[ "$ST_DAEMON" = "$TARGET" ] || { warn "le daemon annonce $ST_DAEMON, attendu $TARGET."; RC_FINAL=$E_POSTCHECK; }

APP_PORT_AFTER= PORTS_AFTER= SOCKS_AFTER=
end=$(( $(date +%s) + 120 ))
while :; do
  if ucmd units2 30 -- systemctl --user is-active -- "$T_UNIT" && [ "$(head -n 1 "$RUN/units2.out")" = active ]; then
    APP_PORT_AFTER=$(app_port || true); case "$APP_PORT_AFTER" in *[!0-9]*) APP_PORT_AFTER= ;; esac
    SOCKS_AFTER=$(listening_socks || true); PORTS_AFTER=$(ports_of "$SOCKS_AFTER")
    if [ -n "$APP_PORT_AFTER" ] && printf ' %s ' "$PORTS_AFTER" | grep -q " $APP_PORT_AFTER "; then break; fi
  fi
  [ "$(date +%s)" -lt "$end" ] || break
  sleep 5
done
if ! ucmd units3 30 -- systemctl --user is-active -- "$T_UNIT" || [ "$(head -n 1 "$RUN/units3.out")" != active ]; then
  warn "l'unité $T_UNIT n'est pas active."
  RC_FINAL=$E_POSTCHECK
fi

ucmd doctorjson 180 -- "$TB" doctor --json || true
ucmd doctor 180 -- "$TB" doctor || true
DOC_OK=? DOC_BLOCKERS=?
if jvalid "$RUN/doctorjson.out"; then
  DOC_OK=$(jget "$RUN/doctorjson.out" .ok); DOC_BLOCKERS=$(jlen "$RUN/doctorjson.out" .blockers)
fi
if [ "$DOC_OK" != true ] || [ "$DOC_BLOCKERS" != 0 ]; then
  warn "timon doctor : ok=$DOC_OK, bloquants=$DOC_BLOCKERS"
  clean <"$RUN/doctor.out" | sed "s/^/    /" | sed -n 1,60p
  [ "$RC_FINAL" != 0 ] || RC_FINAL=$E_POSTCHECK
fi

in_ports() { printf " %s " "$2" | grep -qF -- " $1 "; }   # -F : adresses IPv6 entre [ ]
port_alert() { hr; say "!!! $1"; say "!!! Le reverse proxy doit être corrigé (ce script ne le modifie pas)."; hr; [ "$RC_FINAL" != 0 ] || RC_FINAL=$E_PORT; }
# Ports pris dans la plage éphémère du noyau (listen(0) : port aléatoire à chaque démarrage, ex.
# navigateur intégré) : leur changement est normal et n'est pas signalé, sauf s'il s'agit du port
# attendu ou de celui de l'app web (contrôlés à part ci-dessous).
EPH_LO=32768 EPH_HI=60999
if read -r a b </proc/sys/net/ipv4/ip_local_port_range 2>/dev/null; then
  case "$a$b" in ''|*[!0-9]*) ;; *) EPH_LO=$a EPH_HI=$b ;; esac
fi
MISSING_PORTS= DYN_PORTS_GONE=
for p in $PORTS_BEFORE; do
  in_ports "$p" "$PORTS_AFTER" && continue
  if [ "$p" -ge "$EPH_LO" ] && [ "$p" -le "$EPH_HI" ] && [ "$p" != "$EXPECTED_PORT" ] && [ "$p" != "$APP_PORT_BEFORE" ]; then
    DYN_PORTS_GONE="$DYN_PORTS_GONE $p"
  else
    MISSING_PORTS="$MISSING_PORTS $p"
  fi
done
MISSING_PORTS=${MISSING_PORTS# } DYN_PORTS_GONE=${DYN_PORTS_GONE# }
[ -z "$DYN_PORTS_GONE" ] || info "Ports dynamiques (plage éphémère $EPH_LO-$EPH_HI) disparus, changement normal ignoré : $DYN_PORTS_GONE"
PORT_MSG="inchangé (app $APP_PORT_AFTER)"
if [ -z "$APP_PORT_AFTER" ]; then
  PORT_MSG="INCONNU : l'app web ne répond pas"; [ "$RC_FINAL" != 0 ] || RC_FINAL=$E_POSTCHECK
elif [ -n "$EXPECTED_PORT" ] && ! in_ports "$EXPECTED_PORT" "$PORTS_AFTER"; then
  PORT_MSG="CHANGÉ : $EXPECTED_PORT n'écoute plus (app web : $APP_PORT_AFTER)"
  port_alert "LE PORT ATTENDU $EXPECTED_PORT N'EST PLUS EN ÉCOUTE : l'app web écoute sur $APP_PORT_AFTER"
elif [ -n "$APP_PORT_BEFORE" ] && [ "$APP_PORT_AFTER" != "$APP_PORT_BEFORE" ]; then
  PORT_MSG="CHANGÉ : app web $APP_PORT_BEFORE -> $APP_PORT_AFTER"
  port_alert "LE PORT DE L'APP WEB A CHANGÉ : $APP_PORT_BEFORE -> $APP_PORT_AFTER"
elif [ "$RESUME_PENDING" = 0 ] && [ -n "$MISSING_PORTS" ]; then
  PORT_MSG="CHANGÉ : ports disparus « $MISSING_PORTS »"
  port_alert "DES PORTS DE L'UNITÉ N'ÉCOUTENT PLUS : « $MISSING_PORTS » (après : « $PORTS_AFTER »)"
elif [ -z "$EXPECTED_PORT" ] && [ -z "$APP_PORT_BEFORE" ]; then
  PORT_MSG="NON COMPARÉ (port d'avant inconnu ; précisez --port) — app $APP_PORT_AFTER"
  [ "$RC_FINAL" != 0 ] || RC_FINAL=$E_POSTCHECK
fi

# Nouvelle écoute hors loopback (ex. 127.0.0.1:3110 -> 0.0.0.0:3110) : l'app serait joignable sans le
# reverse proxy. Signalé même si le port est inchangé.
EXPOSED=
for a in $SOCKS_AFTER; do
  is_loopback "$a" && continue
  in_ports "$a" "$SOCKS_BEFORE" && continue
  EXPOSED="$EXPOSED $a"
done
EXPOSED=${EXPOSED# }
if [ -n "$EXPOSED" ]; then
  hr; say "!!! NOUVELLE ÉCOUTE HORS LOOPBACK : « $EXPOSED » (avant : « $SOCKS_BEFORE »)"
  say "!!! Timon est joignable sans passer par le reverse proxy : vérifier sa configuration et le pare-feu."; hr
  [ "$RC_FINAL" != 0 ] || RC_FINAL=$E_PORT
  PORT_MSG="$PORT_MSG — EXPOSÉ : $EXPOSED"
fi

PROXY_MSG="non configuré (PROXY_URL)"
if [ -n "$PROXY_URL" ]; then
  end=$(( $(date +%s) + 60 ))
  while :; do
    PROXY_AFTER=$(proxy_probe)
    proxy_ok "$PROXY_AFTER" && break
    [ "$(date +%s)" -lt "$end" ] || break
    sleep 5
  done
  if proxy_ok "$PROXY_AFTER"; then PROXY_MSG="OK (HTTP $PROXY_AFTER) — $PROXY_URL"
  else
    PROXY_MSG="EN ÉCHEC (HTTP $PROXY_AFTER) — $PROXY_URL"
    if [ -n "$PROXY_BEFORE" ] && ! proxy_ok "$PROXY_BEFORE"; then PROXY_MSG="$PROXY_MSG (déjà en échec avant)"; fi
    warn "le reverse proxy ne répond pas correctement : $PROXY_MSG"
    [ "$RC_FINAL" != 0 ] || RC_FINAL=$E_POSTCHECK
  fi
fi

DROPINS_AFTER=$(dropins || true) DROPINS_LOST= DROPINS_N=0
while IFS= read -r f; do
  [ -n "$f" ] || continue
  DROPINS_N=$((DROPINS_N+1))
  printf '%s\n' "$DROPINS_AFTER" | grep -qxF -- "$f" && continue
  DROPINS_LOST="$DROPINS_LOST $f"
  if [ -e "$f" ]; then warn "drop-in local plus chargé par systemd (fichier présent) : $f"
  else warn "drop-in local SUPPRIMÉ par la mise à jour : $f"; fi
done <<<"$DROPINS_BEFORE"
if [ -n "$DROPINS_LOST" ]; then
  DROPIN_MSG="PERDUS :$DROPINS_LOST"
  [ "$RC_FINAL" != 0 ] || RC_FINAL=$E_POSTCHECK
elif [ "$DROPINS_N" = 0 ]; then DROPIN_MSG="aucun"
else DROPIN_MSG="$DROPINS_N conservé(s)"; fi

hr
say "RÉSUMÉ"
say "  Compte / unité   : $T_USER (uid $T_UID) / $T_UNIT"
say "  Paquet           : $PKG_NAME $(dpkg-query -W -f='${Version}' "$PKG_NAME")"
say "  Daemon           : $ST_DAEMON (status $ST_STATUS, données ${ST_DATA:-?})"
say "  timon doctor     : ok=$DOC_OK, bloquants=$DOC_BLOCKERS"
say "  Port app web     : $PORT_MSG — ports de l'unité : ${PORTS_AFTER:-?}"
say "  Reverse proxy    : $PROXY_MSG"
say "  Drop-ins locaux  : $DROPIN_MSG"
say "  Sauvegarde Timon : ${ST_BK_PATH:-?}"
say "  Code de sortie   : $RC_FINAL"
hr
exit "$RC_FINAL"
