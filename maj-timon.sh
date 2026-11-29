#!/bin/bash
# maj-timon.sh — mise à jour de Timon (paquet .deb + service systemd utilisateur),
# lancée depuis une session root. Voir README.md à côté de ce fichier.
#
# Principe de sécurité : le compte qui fait tourner Timon est considéré comme
# potentiellement compromis. Root n'exécute jamais rien qui provienne de ce compte
# (ni fichier, ni PATH, ni variable) ; les commandes `timon` sont lancées en
# ABAISSANT les droits (root -> compte Timon), avec un environnement reconstruit,
# sans terminal de contrôle et sans descripteur hérité. Le paquet est téléchargé,
# vérifié et installé dans un dossier root (700) que ce compte ne peut pas lire.

set -eu
set -o pipefail

# --- 0. Environnement propre (avant toute autre chose) -------------------------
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

readonly SCRIPT_VERSION=1.0
SELF=$(readlink -f -- "$0")
BASE=$(dirname -- "$SELF")
readonly SELF BASE
readonly CONF_FILE="$BASE/maj-timon.conf"
readonly LOG_DIR="$BASE/logs"
readonly TMP_ROOT="$BASE/tmp"
readonly PKG_DIR="$BASE/paquets"
readonly REF_INSTALLER="$BASE/install.sh.reference"
readonly REF_INSTALLER_SUM="$BASE/install.sh.reference.sha256"
readonly CAND_INSTALLER="$BASE/install.sh.candidat"
readonly STD_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# --- Codes de sortie -----------------------------------------------------------
readonly E_OK=0             # succès, ou déjà à jour
readonly E_GENERIC=1        # erreur inattendue
readonly E_USAGE=2          # option invalide
readonly E_NOT_ROOT=3       # pas root
readonly E_ENV=4            # outil manquant, permissions du script/config non sûres
readonly E_DETECT=5         # détection du compte / unité / dossier impossible ou ambiguë
readonly E_INTERFACE=6      # sortie inattendue du CLI timon ou d'install.sh (interface changée ?)
readonly E_CHECK=7          # `timon update check` en échec ou inutilisable
readonly E_MISSIONS=8       # des missions tournent
readonly E_DISK=9           # espace disque insuffisant
readonly E_INSTALLER_NEW=10 # install.sh nouveau ou modifié : relecture requise
readonly E_INSTALLER=11     # téléchargement / signature / manifeste refusés par install.sh
readonly E_PACKAGE=12       # paquet téléchargé non conforme (taille, SHA-256, champs)
readonly E_APT=13           # apt-get install en échec
readonly E_APPLY=14         # `timon update apply` en échec, service non basculé
readonly E_APPROVE=15       # approbation / migration en échec
readonly E_POSTCHECK=16     # mise à jour faite mais vérification finale en échec
readonly E_PORT=17          # mise à jour faite mais le port d'écoute a changé
readonly E_CANCEL=20        # annulé par l'opérateur (ou pas de terminal pour confirmer)
readonly E_LOCK=21          # une autre instance tourne déjà
readonly E_CHECK_AVAILABLE=30 # --check : une mise à jour (ou une étape) est en attente

# --- Messages ------------------------------------------------------------------
ts() { date '+%Y-%m-%d %H:%M:%S'; }
say()  { printf '%s\n' "$*"; }
info() { printf '[%s] %s\n' "$(ts)" "$*"; }
warn() { printf '[%s] ATTENTION : %s\n' "$(ts)" "$*" >&2; }
die()  { local code=$1; shift; printf '[%s] ERREUR (code %s) : %s\n' "$(ts)" "$code" "$*" >&2; exit "$code"; }
hr()   { say '------------------------------------------------------------------------'; }

usage() {
  cat <<'EOF'
maj-timon.sh — mise à jour de Timon depuis root (paquet .deb + service utilisateur)

Usage : maj-timon.sh [mode] [options]

Modes :
  (aucun)                 mise à jour réelle, avec confirmations explicites
  --check                 ne change rien : dit s'il y a une mise à jour et ce qui serait fait
  --dry-run               simulation complète : vérifie tout, télécharge et vérifie le paquet,
                          simule apt (apt-get -s), n'installe ni ne bascule rien
  --accept-new-installer SHA256
                          enregistre install.sh.candidat comme référence, seulement si son
                          SHA-256 est celui que vous avez relu (affiché par le script)
  -h, --help              cette aide

Options (priorité sur maj-timon.conf) :
  --user NOM              compte qui possède Timon (sinon détecté)
  --unit NOM              unité systemd utilisateur de Timon (sinon détectée)
  --home DOSSIER          dossier de données Timon (sinon lu dans l'unité)
  --port N                port attendu par le reverse proxy (sinon : port actuel de l'app web)
  --channel stable|beta   canal (sinon : celui du daemon)
  --force-missions        continuer même si des missions tournent (elles seront coupées)

Codes de sortie : voir README.md.
EOF
}

# --- Options -------------------------------------------------------------------
MODE=normal ACCEPT_SHA=
OPT_USER= OPT_UNIT= OPT_HOME= OPT_PORT= OPT_CHANNEL= FORCE_MISSIONS=0
need_arg() { [ $# -ge 2 ] && [ -n "$2" ] || { usage >&2; die $E_USAGE "l'option $1 attend une valeur"; }; }
set_mode() { [ "$MODE" = normal ] || die $E_USAGE "un seul mode à la fois (--check, --dry-run, --accept-new-installer)"; MODE=$1; }
while [ $# -gt 0 ]; do
  case "$1" in
    --check) set_mode check ;;
    --dry-run) set_mode dryrun ;;
    --accept-new-installer) need_arg "$@"; set_mode accept; ACCEPT_SHA=$2; shift ;;
    --accept-new-installer=*) set_mode accept; ACCEPT_SHA=${1#*=} ;;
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
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die $E_USAGE "option inconnue : $1" ;;
  esac
  shift
done

# --- 1. Root, intégrité du script et de son dossier ----------------------------
[ "$(id -u)" = 0 ] && [ "$(id -ru)" = 0 ] || die $E_NOT_ROOT "ce script doit être lancé en root (session root, pas via le compte Timon)."

# Un chemin est sûr si lui et tous ses parents appartiennent à root et ne sont
# modifiables ni par le groupe ni par les autres (les liens symboliques sont refusés).
path_is_root_safe() {
  local p=$1 st
  while :; do
    [ -L "$p" ] && return 1
    st=$(stat -c '%u %a' -- "$p" 2>/dev/null) || return 1
    set -- $st
    [ "$1" = 0 ] || return 1
    # bits w pour groupe (020) ou autres (002) ; /tmp-like (sticky) refusé aussi
    [ $(( 8#$2 & 8#022 )) -eq 0 ] || return 1
    [ "$p" = / ] && return 0
    p=$(dirname -- "$p")
  done
}
path_is_root_safe "$SELF" || die $E_ENV "le script $SELF (ou un dossier parent) n'appartient pas à root ou est modifiable par d'autres : refus."
path_is_root_safe "$BASE" || die $E_ENV "le dossier $BASE n'est pas sûr (propriétaire root et non modifiable par d'autres requis)."
[ "$(stat -c %a -- "$BASE")" = 700 ] || warn "le dossier $BASE n'est pas en mode 700."

for tool in awk sed grep diff sha256sum stat df ss setpriv setsid timeout flock dpkg dpkg-query dpkg-deb apt-get systemctl getent curl openssl sh mktemp cat tr ps; do
  command -v "$tool" >/dev/null 2>&1 || die $E_ENV "outil requis absent : $tool"
done

mkdir -p -m 700 "$LOG_DIR" "$TMP_ROOT" "$PKG_DIR"
chmod 700 "$LOG_DIR" "$TMP_ROOT" "$PKG_DIR"

# --- Verrou + journal ----------------------------------------------------------
exec 9>"$BASE/.verrou"
flock -n 9 || die $E_LOCK "une autre instance de maj-timon.sh tourne déjà."
LOG=$(mktemp --suffix=.log "$LOG_DIR/maj-timon-$(date +%Y%m%d-%H%M%S)-$MODE-XXXXXX")
chmod 600 "$LOG"
# tee ignore SIGHUP/SIGPIPE : une coupure SSH ne doit pas tuer apt par SIGPIPE en pleine installation.
exec > >(trap "" HUP PIPE INT; exec tee -i --output-error=warn -a "$LOG") 2>&1
RUN=$(mktemp -d "$TMP_ROOT/run.XXXXXXXX")
chmod 700 "$RUN"
cleanup() {
  local rc=$?
  rm -rf -- "$RUN" 2>/dev/null || true
  say "Journal : $LOG"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

info "maj-timon.sh $SCRIPT_VERSION — mode : $MODE — hôte : $(hostname)"

# --- Fichier de configuration (KEY=VALUE, jamais « sourcé ») --------------------
CONF_USER= CONF_UNIT= CONF_HOME= CONF_PORT= CONF_CHANNEL= CONF_INSTALLER_URL=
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
      INSTALLER_URL) CONF_INSTALLER_URL=$val ;;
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
INSTALLER_URL=${CONF_INSTALLER_URL:-https://timon-ai.com/install.sh}

case "$WANT_USER" in ''|[a-z_]*) ;; *) die $E_USAGE "nom de compte invalide : $WANT_USER" ;; esac
case "$WANT_USER" in *[!a-z0-9_.-]*) die $E_USAGE "nom de compte invalide : $WANT_USER" ;; esac
case "$WANT_UNIT" in ''|timon-*.service) ;; timon-*) WANT_UNIT="$WANT_UNIT.service" ;; *) die $E_USAGE "unité invalide (attendu timon-*.service) : $WANT_UNIT" ;; esac
case "$WANT_UNIT" in *[!A-Za-z0-9@_.:-]*) die $E_USAGE "unité invalide : $WANT_UNIT" ;; esac
case "$WANT_HOME" in ''|/*) ;; *) die $E_USAGE "--home doit être un chemin absolu" ;; esac
case "$WANT_PORT" in ''|[1-9]|[1-9][0-9]|[1-9][0-9][0-9]|[1-9][0-9][0-9][0-9]|[1-6][0-9][0-9][0-9][0-9]) ;; *) die $E_USAGE "port invalide : $WANT_PORT" ;; esac
[ -z "$WANT_PORT" ] || [ "$WANT_PORT" -le 65535 ] || die $E_USAGE "port invalide : $WANT_PORT"
case "$WANT_CHANNEL" in ''|stable|beta) ;; *) die $E_USAGE "canal invalide : $WANT_CHANNEL (stable ou beta)" ;; esac
case "$INSTALLER_URL" in https://*) ;; *) die $E_USAGE "INSTALLER_URL doit être en https://" ;; esac
if [ "$MODE" = accept ]; then
  case "$ACCEPT_SHA" in *[!0-9a-f]*|"") die $E_USAGE "--accept-new-installer attend le SHA-256 (64 caractères hexadécimaux) du fichier relu" ;; esac
  [ "${#ACCEPT_SHA}" = 64 ] || die $E_USAGE "--accept-new-installer attend un SHA-256 de 64 caractères"
fi
# Purge : on garde les 50 derniers journaux.
ls -1t -- "$LOG_DIR"/maj-timon-*.log 2>/dev/null | tail -n +51 | while IFS= read -r old; do rm -f -- "$old"; done || true

# --- Confirmation sur le terminal ---------------------------------------------
confirm() { # confirm "question" "mot attendu"
  local q=$1 want=$2 ans
  ( : </dev/tty >/dev/tty ) 2>/dev/null || die $E_CANCEL "aucun terminal pour confirmer : lancez le script dans une session root interactive."
  printf '\n%s\nTapez « %s » pour continuer (autre chose = abandon) : ' "$q" "$want" >/dev/tty
  IFS= read -r ans </dev/tty || ans=
  printf '[%s] confirmation « %s » -> réponse « %s »\n' "$(ts)" "$q" "$ans" >>"$LOG"
  [ "$ans" = "$want" ] || die $E_CANCEL "abandon demandé par l'opérateur."
}

# Supprime les caractères de contrôle (sauf tabulation et saut de ligne) : une sortie venant
# du compte Timon ou du réseau ne doit pas pouvoir piloter le terminal root.
clean() { LC_ALL=C tr -d "\000-\010\013-\037\177" | LC_ALL=C sed "s/\xc2[\x80-\x9f]//g"; }

# --- Mode --accept-new-installer : promotion du candidat relu, puis arrêt -------
# (appelé après la détection et la vérification de la session)
do_accept() {
  [ -f "$CAND_INSTALLER" ] && [ ! -L "$CAND_INSTALLER" ] && path_is_root_safe "$CAND_INSTALLER" \
    || die $E_USAGE "aucun install.sh candidat ($CAND_INSTALLER) : lancez d'abord le script (par ex. --check) pour le télécharger."
  CSUM=$(sha256sum -- "$CAND_INSTALLER" | awk '{print $1}')
  [ "$CSUM" = "$ACCEPT_SHA" ] || die $E_INSTALLER_NEW "le candidat actuel (SHA-256 $CSUM) n'est pas celui que vous avez indiqué ($ACCEPT_SHA) : il a changé depuis votre relecture. Relisez-le à nouveau."
  hr
  if [ -f "$REF_INSTALLER" ]; then
    say "Différences entre la référence actuelle et le candidat :"
    diff -u --label "install.sh (référence)" --label "install.sh (candidat)" -- "$REF_INSTALLER" "$CAND_INSTALLER" | cat -v || true
  else
    say "Pas encore de référence : le candidat ($(wc -l <"$CAND_INSTALLER") lignes) a été affiché lors du lancement précédent."
  fi
  hr
  say "Candidat : $CAND_INSTALLER"
  say "SHA-256  : $CSUM"
  confirm "Avez-vous relu ce fichier et voulez-vous l'enregistrer comme référence d'install.sh ?" "oui"
  [ ! -f "$REF_INSTALLER" ] || install -m 600 -- "$REF_INSTALLER" "$REF_INSTALLER.$(date +%Y%m%d-%H%M%S).ancien"
  install -m 600 -- "$CAND_INSTALLER" "$REF_INSTALLER.tmp"
  [ "$(sha256sum -- "$REF_INSTALLER.tmp" | awk '{print $1}')" = "$CSUM" ] || die $E_GENERIC "copie de la référence altérée"
  mv -f -- "$REF_INSTALLER.tmp" "$REF_INSTALLER"
  printf '%s\n' "$CSUM" >"$REF_INSTALLER_SUM"; chmod 600 "$REF_INSTALLER_SUM"
  rm -f -- "$CAND_INSTALLER"
  info "install.sh enregistré comme référence (SHA-256 $CSUM). Relancez le script (par ex. --check)."
  exit $E_OK
}

# --- Lecture JSON (jq si présent, sinon le Node du paquet Timon, propriété root) --
JSON_NODE=
if command -v jq >/dev/null 2>&1; then
  JSON_TOOL=jq
else
  JSON_TOOL=node
fi
json_init_node() {
  local cli node
  cli=$(command -v timon 2>/dev/null) && cli=$(readlink -f -- "$cli") || die $E_ENV "jq absent et commande timon introuvable : installez jq (apt-get install jq)."
  node=$(dirname -- "$cli")/../resources/node/node
  node=$(readlink -f -- "$node")
  [ -x "$node" ] && path_is_root_safe "$node" || die $E_ENV "jq absent et le Node du paquet ($node) n'est pas sûr : installez jq."
  JSON_NODE=$node
}
# jget FICHIER .chemin.vers[0].cle -> valeur (vide si absente/null), UNE ligne, sans caractère de contrôle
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
# Variables du compte cible, remplies par la détection.
T_USER= T_UID= T_GID= T_HOMEDIR= T_RUNTIME= T_DATA= T_UNIT=
# as_user DÉLAI [--path P] -- commande… : stdin=/dev/null, nouvelle session (pas de
# terminal de contrôle), descripteur du verrou fermé, environnement reconstruit,
# répertoire courant /. Les sorties vont là où l'appelant les redirige.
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
    clean <"$RUN/$name.out" | sed "s/^/    | /" | sed -n 1,400p
    clean <"$RUN/$name.err" | sed "s/^/    ! /" | sed -n 1,100p; } >>"$LOG"
  return "$rc"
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

# Dossier de données déclaré par une unité (variable TIMON_HOME de l'unité).
unit_timon_home() { # unité -> chemin ou vide ; code 2 si chemin non pris en charge
  local env h
  ucmd showenv 30 -- systemctl --user show -p Environment --value -- "$1" || return 1
  env=$(clean <"$RUN/showenv.out")
  case " $env" in *' "TIMON_HOME='*|*" 'TIMON_HOME="*) return 2 ;; esac
  h=$(printf '%s\n' "$env" | tr ' ' '\n' | sed -n 's/^TIMON_HOME=//p' | tail -n 1)
  printf '%s\n' "$h"
}

FOUND=()        # lignes « compte|uid|unité|données »
TIMON_UIDS=      # uids des comptes qui ont une unité timon
UNREACHABLE=()  # comptes avec unité timon mais sans gestionnaire systemd utilisateur joignable
detect() {
  local name uid home unit h rc
  while IFS=: read -r name _ uid _ _ home _; do
    case "$uid" in ""|*[!0-9]*) continue ;; esac
    [ "$uid" != 0 ] || continue                          # jamais root
    if [ -z "$WANT_USER" ]; then
      [ "$uid" -ge "$UID_MIN" ] && [ "$uid" -le "$UID_MAX" ] || continue
    else
      [ "$name" = "$WANT_USER" ] || continue            # compte forcé : pas de filtre de plage
    fi
    set_target_user "$name" || continue
    [ -d "$T_HOMEDIR" ] || continue
    if ! runtime_ok; then
      # Le gestionnaire utilisateur ne tourne pas : on regarde seulement s'il existe des unités timon.
      if ucmd lsfiles 30 -- /usr/bin/find "$T_HOMEDIR/.config/systemd/user" -maxdepth 1 -name 'timon-*.service' -print 2>/dev/null \
         && [ -s "$RUN/lsfiles.out" ]; then
        UNREACHABLE+=("$name (uid $uid)"); TIMON_UIDS+=" $uid"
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
        # Pas de TIMON_HOME : pas une unité de daemon Timon (une version future peut ajouter
        # d'autres unités timon-*). Acceptée seulement si elle est désignée par --unit.
        [ -n "$WANT_UNIT" ] && [ -d "$T_HOMEDIR/.timon" ] || continue
        h="$T_HOMEDIR/.timon"
        warn "unité $unit sans TIMON_HOME : dossier par défaut $h retenu (--unit)."
      fi
      case "$h$unit" in *[[:cntrl:]]*) continue ;; esac
      case "$h" in /*) ;; *) continue ;; esac
      [ -z "$WANT_HOME" ] || [ "$h" = "$WANT_HOME" ] || continue
      # Le dossier doit appartenir au compte (lstat : un lien symbolique est refusé).
      [ -d "$h" ] && [ ! -L "$h" ] && [ "$(stat -c %u -- "$h")" = "$uid" ] || { warn "unité $unit de $name : dossier $h absent ou pas au compte, ignorée."; continue; }
      FOUND+=("$name|$uid|$unit|$h"); TIMON_UIDS+=" $uid"
    done <"$RUN/units.out"
  done < <(if [ -n "$WANT_USER" ]; then getent passwd -- "$WANT_USER" || true; else getent passwd; fi)
}

info "Détection de l'installation Timon…"
detect

# Plusieurs unités pour un même compte et un même dossier de données (dès 0.1.12 : le navigateur
# intégré a sa propre unité timon-browser-*, avec TIMON_HOME) : on demande à Timon laquelle est le
# daemon (`timon service status --json`, ligne « unit : … »). Sans réponse claire : ambiguïté (code 5).
dedupe_found() {
  local cli f g a b c d key n main browser i line kept=()
  cli=$(command -v timon 2>/dev/null) && cli=$(readlink -f -- "$cli") && path_is_root_safe "$cli" || return 0
  for f in "${FOUND[@]}"; do
    IFS='|' read -r a b c d <<<"$f"; key="$a|$d"; n=0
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
      [ "$c" = "$main" ] && kept+=("$f")          # seule l'unité désignée comme daemon est gardée
    elif [ -n "$browser" ] && [ "$c" = "$browser" ]; then
      :                                            # unité du navigateur : écartée
    else
      kept+=("$f")                                 # pas de réponse : on garde, l'ambiguïté sera signalée
    fi
  done
  FOUND=("${kept[@]}")
}
[ "${#FOUND[@]}" -le 1 ] || dedupe_found

# Session : refus si le terminal ou la session de connexion appartiennent à un compte Timon
# (ex. connexion SSH en tant que ce compte puis `su -`) : les confirmations passeraient par
# un terminal que ce compte contrôle.
session_check() {
  local luid tty_dev owner u
  luid=$(cat /proc/self/loginuid 2>/dev/null || true)
  tty_dev=$(ps -o tty= -p $$ 2>/dev/null | tr -d " " || true)
  owner=
  case "$tty_dev" in ""|"?") tty_dev= ;; *) tty_dev=/dev/$tty_dev; owner=$(stat -c %u -- "$tty_dev" 2>/dev/null || true) ;; esac
  # Terminal d'un autre compte que root : refus si ce compte a des données Timon, même si son
  # gestionnaire systemd est arrêté (il ne figure alors pas dans TIMON_UIDS).
  if [ -n "$owner" ] && [ "$owner" != 0 ]; then
    local ohome; ohome=$(getent passwd "$owner" | cut -d: -f6 || true)
    if [ -n "$ohome" ] && { [ -e "$ohome/.timon" ] || ls -d -- "$ohome"/.config/systemd/user/timon-*.service >/dev/null 2>&1; }; then
      die $E_NOT_ROOT "le terminal $tty_dev appartient à un compte qui possède des données Timon (uid $owner) : ouvrez une session root."
    fi
  fi
  for u in $TIMON_UIDS; do
    [ "$luid" != "$u" ] || die $E_NOT_ROOT "cette session a été ouverte par le compte Timon (loginuid $u) : connectez-vous directement en root ou depuis un compte d'administration."
    [ "$owner" != "$u" ] || die $E_NOT_ROOT "le terminal $tty_dev appartient au compte Timon (uid $u) : ouvrez une session root."
  done
}
session_check
[ "$MODE" != accept ] || do_accept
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

# --- 4. État Timon (commandes documentées, sous le compte Timon) --------------
TB=$TIMON_CLI_REAL

read_status() { # -> fichier $RUN/status.out validé ; variables ST_*
  ucmd status 120 -- "$TB" update status || { show_err status; return 1; }
  jvalid "$RUN/status.out" || { show_err status; die $E_INTERFACE "« timon update status » ne renvoie pas un objet JSON."; }
  ST_STATUS=$(jget "$RUN/status.out" .status)
  ST_DAEMON=$(jget "$RUN/status.out" .daemonVersion)
  ST_DATA=$(jget "$RUN/status.out" .dataVersion)
  ST_APPROVAL=$(jget "$RUN/status.out" .approvalRequired)
  ST_ERROR=$(jget "$RUN/status.out" .error)
  ST_BK_PATH=$(jget "$RUN/status.out" .backup.path)
  ST_BK_REQ=$(jget "$RUN/status.out" .backup.requiredBytes)
  ST_BK_AVAIL=$(jget "$RUN/status.out" .backup.availableBytes)
  case "$ST_STATUS" in pending|ready|applying|failed) ;; *) die $E_INTERFACE "« update status » : champ status inattendu « $ST_STATUS »." ;; esac
  case "$ST_DAEMON" in [0-9]*) ;; *) die $E_INTERFACE "« update status » : daemonVersion inattendu « $ST_DAEMON »." ;; esac
  case "$ST_DAEMON" in *[!A-Za-z0-9.+~-]*) die $E_INTERFACE "« update status » : daemonVersion invalide." ;; esac
  return 0
}

listening_ports() { # ports TCP en écoute des processus de l'unité (source noyau : /proc/PID/cgroup)
  local cg
  ucmd cgroup 30 -- systemctl --user show -p ControlGroup --value -- "$T_UNIT" || return 0
  cg=$(head -n 1 "$RUN/cgroup.out")
  case "$cg" in "/user.slice/user-$T_UID.slice/user@$T_UID.service/"*) ;; *) return 0 ;; esac
  case "$cg" in *..*|*[!A-Za-z0-9@_.:/-]*) return 0 ;; esac
  ss -ltnpH 2>/dev/null | while read -r _ _ _ laddr _ procs; do
    port=${laddr##*:}
    for pid in $(printf '%s' "$procs" | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u); do
      if grep -qxF -e "0::$cg" /proc/"$pid"/cgroup 2>/dev/null || grep -q -e "^0::$cg/" /proc/"$pid"/cgroup 2>/dev/null; then
        printf '%s\n' "$port"
      fi
    done
  done | sort -un | tr '\n' ' ' | sed 's/ $//'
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
    else die $E_MISSIONS "$n mission(s) vivante(s) ($1) : attendez leur fin, ou relancez avec --force-missions."; fi
  else
    info "Missions vivantes ($1) : 0"
  fi
}

free_bytes_user() { # espace libre (octets) du système de fichiers du dossier de données, vu par le compte
  ucmd df 30 -- df -B1 --output=avail -- "$T_DATA" || return 1
  tail -n 1 "$RUN/df.out" | tr -d ' '
}
free_bytes_root() { df -B1 --output=avail -- "$1" | tail -n 1 | tr -d ' '; }
human() { awk -v b="$1" 'BEGIN{ split("o Kio Mio Gio Tio",u," "); i=1; while (b>=1024 && i<5){b/=1024;i++}; printf "%.1f %s", b, u[i] }'; }
# Ordre de Timon (semver) : 0.2.0-beta.1 < 0.2.0. dpkg classe « -rc » APRÈS la finale : on
# traduit le premier « - » en « ~ » (préversion pour dpkg) avant de comparer.
vgt() { dpkg --compare-versions "${1/-/\~}" gt "${2/-/\~}"; }

info "Lecture de l'état Timon…"
read_status || die $E_INTERFACE "« timon update status » a échoué : daemon arrêté, ou CLI qui vise un autre port (daemon.listen absent de timon.config.json ?)."
[ "$ST_STATUS" != failed ] || die $E_APPROVE "« update status » est en échec : ${ST_ERROR:-voir le journal du daemon}. Corrigez avant de relancer."
info "update status : status=$ST_STATUS daemonVersion=$ST_DAEMON dataVersion=$ST_DATA approvalRequired=$ST_APPROVAL"
ucmd svc 60 -- systemctl --user is-active -- "$T_UNIT" || true
SVC_STATE=$(clean <"$RUN/svc.out" | sed -n 1p)
info "Service $T_UNIT : ${SVC_STATE:-inconnu}"

PORTS_BEFORE=$(listening_ports || true)
APP_PORT_BEFORE=$(app_port || true)
case "$APP_PORT_BEFORE" in ''|*[!0-9]*) APP_PORT_BEFORE= ;; esac
info "Ports en écoute de l'unité : ${PORTS_BEFORE:-aucun} — app web : ${APP_PORT_BEFORE:-inconnu}"
EXPECTED_PORT=${WANT_PORT:-$APP_PORT_BEFORE}
if [ -n "$APP_PORT_BEFORE" ] && [ -n "$PORTS_BEFORE" ] && ! printf ' %s ' "$PORTS_BEFORE" | grep -q " $APP_PORT_BEFORE "; then
  warn "le port de l'app ($APP_PORT_BEFORE) annoncé par timon n'est pas vu en écoute par le noyau pour cette unité."
fi
if [ -n "$WANT_PORT" ] && [ -n "$APP_PORT_BEFORE" ] && [ "$WANT_PORT" != "$APP_PORT_BEFORE" ]; then
  warn "port attendu $WANT_PORT mais l'app écoute AUJOURD'HUI sur $APP_PORT_BEFORE : vérifiez le reverse proxy."
fi
[ -n "$EXPECTED_PORT" ] || warn "port de l'app web inconnu : la vérification du port après mise à jour sera limitée."

# Version de service en retard sur le paquet déjà installé ? (cas d'une reprise)
if vgt "$ST_DAEMON" "$PKG_VER"; then
  die $E_DETECT "le service tourne en $ST_DAEMON, plus récent que le paquet $PKG_VER : situation anormale, rien n'est fait."
fi

# Reprise d'une approbation en attente : le daemon ne sert alors QUE /api/update/* (503 sinon :
# update check, health, app status sont indisponibles). On va directement à l'approbation.
RESUME_PENDING=0
if [ "$ST_STATUS" = pending ]; then
  [ "$ST_DAEMON" = "$PKG_VER" ] || die $E_DETECT "approbation en attente pour $ST_DAEMON mais paquet installé $PKG_VER : situation anormale, rien n'est fait."
  RESUME_PENDING=1
  TARGET=$ST_DAEMON NEED_INSTALL=0 NEED_APPLY=0 NEED_APPROVE=1 DEB= M_NAME= M_SHA= M_SIG= MISSIONS=0 DISK_OK=1 NEW_SUM=
  info "Une approbation est en attente pour $ST_DAEMON : reprise directe à l'étape d'approbation."
fi

if [ "$RESUME_PENDING" = 0 ]; then   # ===== sections 5 à 12 (sautées en reprise « pending ») =====
# --- 5. Y a-t-il une mise à jour ? (timon update check --json) ----------------
info "timon update check --json…"
if ! ucmd check 180 -- "$TB" update check --json; then
  show_err check
  die $E_CHECK "« timon update check » a échoué (liste des versions illisible ou non vérifiée : voir le journal du daemon)."
fi
jvalid "$RUN/check.out" || die $E_INTERFACE "« update check --json » ne renvoie pas un objet JSON."
CK_STATE=$(jget "$RUN/check.out" .state)
CK_INSTALLED=$(jget "$RUN/check.out" .installed)
CK_CHANNEL=$(jget "$RUN/check.out" .channel)
CK_VERSION=$(jget "$RUN/check.out" .available.version)
CK_PUBLISHED=$(jget "$RUN/check.out" .available.publishedAt)
CHANNEL=${WANT_CHANNEL:-$CK_CHANNEL}
case "$CHANNEL" in stable|beta) ;; *) die $E_INTERFACE "canal inconnu renvoyé par update check : « $CK_CHANNEL » (forcez --channel)." ;; esac
info "update check : state=$CK_STATE installed=$CK_INSTALLED channel=$CK_CHANNEL disponible=${CK_VERSION:-—}"

TARGET=
case "$CK_STATE" in
  available)
    case "$CK_VERSION" in [0-9]*) ;; *) die $E_INTERFACE "update check : available.version inattendu." ;; esac
    case "$CK_VERSION" in *[!A-Za-z0-9.+~-]*) die $E_INTERFACE "update check : version invalide." ;; esac
    TARGET=$CK_VERSION ;;
  up_to_date) TARGET= ;;
  off) die $E_CHECK "la vérification des mises à jour est désactivée (TIMON_UPDATES_CHECK) : réactivez-la pour utiliser ce script." ;;
  unchecked|failed) die $E_CHECK "update check : état « $CK_STATE » (pas de liste vérifiée). Réessayez plus tard." ;;
  *) die $E_INTERFACE "update check : état inconnu « $CK_STATE »." ;;
esac
if [ -n "$WANT_CHANNEL" ] && [ "$WANT_CHANNEL" != "$CK_CHANNEL" ]; then
  warn "canal forcé ($WANT_CHANNEL) différent de celui du daemon ($CK_CHANNEL) : la version visée viendra du manifeste d'install.sh."
fi

# Étapes nécessaires (idempotent : reprend une mise à jour interrompue).
NEED_INSTALL=0 NEED_APPLY=0 NEED_APPROVE=0
# Le daemon ne propose que des versions plus récentes que la sienne ; on installe si le paquet diffère.
[ -n "$TARGET" ] && vgt "$TARGET" "$PKG_VER" && NEED_INSTALL=1
vgt "$PKG_VER" "$ST_DAEMON" && NEED_APPLY=1
# Rien à installer : la version visée est celle du paquet déjà présent (jamais une offre plus ancienne).
[ "$NEED_INSTALL" = 1 ] || [ -z "$TARGET" ] || TARGET=$PKG_VER
if [ "$NEED_INSTALL$NEED_APPLY$NEED_APPROVE" = 000 ] && [ -z "$WANT_CHANNEL" -o "$WANT_CHANNEL" = "$CK_CHANNEL" ]; then
  info "Timon est à jour ($PKG_VER, service $ST_DAEMON, canal $CK_CHANNEL). Rien à faire."
  exit $E_OK
fi
[ "$NEED_INSTALL" = 1 ] || [ -z "$TARGET" ] || info "Le paquet $TARGET est déjà installé."
[ "$NEED_APPLY" = 1 ] && info "Le service ($ST_DAEMON) est en retard sur le paquet installé ($PKG_VER) : bascule à faire."
[ "$NEED_APPROVE" = 1 ] && info "Une approbation de migration est en attente pour $ST_DAEMON."

# --- 6. install.sh : téléchargement root et comparaison à la référence relue ---
INSTALLER_STATE=
fetch_installer() {
  local f="$RUN/install.sh.telecharge"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --max-time 120 -o "$f" -- "$INSTALLER_URL" \
    || die $E_INSTALLER "téléchargement de $INSTALLER_URL impossible."
  [ -s "$f" ] || die $E_INSTALLER "install.sh téléchargé vide."
  NEW_SUM=$(sha256sum -- "$f" | awk '{print $1}')
  if [ -e "$REF_INSTALLER" ]; then
    [ -f "$REF_INSTALLER" ] && path_is_root_safe "$REF_INSTALLER" || die $E_ENV "la référence $REF_INSTALLER n'est pas un fichier root non modifiable par d'autres."
    REF_SUM=$(sha256sum -- "$REF_INSTALLER" | awk '{print $1}')
    if [ -f "$REF_INSTALLER_SUM" ] && [ "$(cat "$REF_INSTALLER_SUM")" != "$REF_SUM" ]; then
      die $E_ENV "la référence $REF_INSTALLER ne correspond plus à son SHA-256 enregistré : modifiée hors du script ?"
    fi
    if [ "$NEW_SUM" = "$REF_SUM" ] && cmp -s -- "$f" "$REF_INSTALLER"; then
      INSTALLER_STATE=identique; return 0
    fi
    INSTALLER_STATE=modifie
  else
    INSTALLER_STATE=absent
  fi
  install -m 600 -- "$f" "$CAND_INSTALLER"
}
# install.sh n'est nécessaire que s'il faut installer un paquet (une reprise « bascule seule »
# ne dépend ni du réseau ni d'install.sh).
RUN_INSTALLER=$NEED_INSTALL
[ -z "$WANT_CHANNEL" ] || [ "$WANT_CHANNEL" = "$CK_CHANNEL" ] || RUN_INSTALLER=1
M_NAME= M_SHA= M_SIG= M_VERSION= M_CHANNEL= NEW_SUM= X_NAME= X_SIZE= X_SHA=
if [ "$RUN_INSTALLER" = 1 ]; then   # ===== sections 6 et 7 =====
  info "Téléchargement de $INSTALLER_URL (dossier root)…"
  fetch_installer
  case "$INSTALLER_STATE" in
    identique) info "install.sh identique à la référence relue (SHA-256 $NEW_SUM)." ;;
    absent|modifie)
      hr
      if [ "$INSTALLER_STATE" = absent ]; then
        say "Aucune référence d'install.sh relue : premier lancement. Contenu complet téléchargé :"
        hr; cat -v -- "$CAND_INSTALLER"; hr
      else
        say "install.sh A CHANGÉ depuis la dernière version relue."
        say "  référence : $REF_SUM"
        say "  nouveau   : $NEW_SUM"
        hr; diff -u --label "install.sh (référence)" --label "install.sh (nouveau)" -- "$REF_INSTALLER" "$CAND_INSTALLER" | cat -v || true; hr
      fi
      say "Fichier enregistré pour relecture : $CAND_INSTALLER (SHA-256 $NEW_SUM)"
      say "Relisez-le (en particulier les clés publiques, la vérification de signature et les commandes root),"
      say "puis enregistrez-le comme référence avec :  $SELF --accept-new-installer $NEW_SUM"
      [ "$MODE" = check ] && { say ""; say "(--check : la suite du plan ne peut pas être simulée sans install.sh relu.)"; }
      exit $E_INSTALLER_NEW ;;
  esac

# --- 7. install.sh (référence relue uniquement) : manifeste signé -------------
# install.sh n'est exécuté qu'à partir de la copie de référence root, avec un
# environnement minimal et un TMPDIR root (700) : le compte Timon ne peut ni lire
# ni modifier le paquet entre la vérification et l'installation.
run_installer() { # nom args… -> $RUN/nom.out ; code de sortie d'install.sh
  local name=$1; shift
  local rc=0
  mkdir -p -m 700 "$RUN/tmp"
  ( cd "$RUN" && exec /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root USER=root LOGNAME=root \
      LANG=C.UTF-8 TMPDIR="$RUN/tmp" /bin/sh "$REF_INSTALLER" "$@" </dev/null ) >"$RUN/$name.out" 2>&1 || rc=$?
  { printf '[%s] (root) sh install.sh %s -> code %s\n' "$(ts)" "$*" "$rc"; sed 's/^/    | /' "$RUN/$name.out"; } >>"$LOG"
  return "$rc"
}
parse_plan() { # $1 = sortie d'install.sh -> M_VERSION M_CHANNEL M_NAME M_SHA M_SIG
  local f=$1
  M_VERSION=$(sed -n 's/^Timon \([0-9][A-Za-z0-9.+~-]*\) (\([a-z]*\) channel) for [a-z0-9-]*$/\1/p' "$f" | head -n 1)
  M_CHANNEL=$(sed -n 's/^Timon [0-9][A-Za-z0-9.+~-]* (\([a-z]*\) channel) for [a-z0-9-]*$/\1/p' "$f" | head -n 1)
  M_NAME=$(sed -n 's/^  package:   \([A-Za-z0-9._+~-]*\) (.*$/\1/p' "$f" | head -n 1)
  M_SHA=$(sed -n 's/^  sha256:    \([0-9a-f]\{64\}\)$/\1/p' "$f" | head -n 1)
  M_SIG=$(sed -n 's/^  signature: \(.*\)$/\1/p' "$f" | head -n 1)
  [ -n "$M_VERSION" ] && [ -n "$M_CHANNEL" ] && [ -n "$M_NAME" ] && [ -n "$M_SHA" ] \
    || die $E_INTERFACE "sortie d'install.sh non reconnue (format du plan changé ?) : voir $LOG"
  [ "$M_SIG" = verified ] || die $E_INSTALLER "install.sh n'indique pas une signature vérifiée (« $M_SIG »)."
  case "$M_NAME" in .*|*/*) die $E_INSTALLER "nom de paquet invalide dans le manifeste : $M_NAME" ;; esac
}

info "install.sh --dry-run (vérification de la signature du manifeste)…"
if ! run_installer plan --dry-run --channel "$CHANNEL" --format deb --server --no-service --no-launch; then
  cat -v -- "$RUN/plan.out" | sed "s/^/    /" | tail -n 20 >&2
  die $E_INSTALLER "install.sh --dry-run a échoué (manifeste illisible, signature invalide, réseau ?) : rien n'a été installé."
fi
parse_plan "$RUN/plan.out"
info "Manifeste signé : Timon $M_VERSION (canal $M_CHANNEL), $M_NAME, sha256 $M_SHA, signature $M_SIG"
[ "$M_CHANNEL" = "$CHANNEL" ] || die $E_INSTALLER "install.sh annonce le canal $M_CHANNEL au lieu de $CHANNEL."

# Version visée : celle du manifeste vérifié en root, recoupée avec le daemon.
if [ -n "$TARGET" ] && [ "$CHANNEL" = "$CK_CHANNEL" ] && [ "$TARGET" != "$M_VERSION" ]; then
  die $E_INSTALLER "désaccord de version : daemon $TARGET, manifeste signé $M_VERSION. Réessayez plus tard (publication en cours ?)."
fi
if [ -n "$WANT_CHANNEL" ] && [ "$WANT_CHANNEL" != "$CK_CHANNEL" ]; then
  TARGET=$M_VERSION
  NEED_INSTALL=0; vgt "$TARGET" "$PKG_VER" && NEED_INSTALL=1
  if [ "$NEED_INSTALL$NEED_APPLY" = 00 ]; then
    info "Rien à faire : canal $CHANNEL en $M_VERSION, paquet installé $PKG_VER, service $ST_DAEMON."
    exit $E_OK
  fi
fi
# Recoupement indépendant : artefact .deb annoncé par le daemon (source non fiable, mais
# tout désaccord avec le manifeste vérifié en root arrête tout).
X_NAME= X_SIZE= X_SHA=
if [ "$CHANNEL" = "$CK_CHANNEL" ] && [ "$CK_STATE" = available ]; then
  IFS=$'\t' read -r X_NAME X_SIZE X_SHA < <(jdeb "$RUN/check.out" "$HOST_ARCH" || true) || true
  if [ -n "$X_SHA" ]; then
    [ "$X_SHA" = "$M_SHA" ] && [ "$X_NAME" = "$M_NAME" ] \
      || die $E_INSTALLER "désaccord entre le manifeste d'install.sh ($M_NAME $M_SHA) et le daemon ($X_NAME $X_SHA)."
    case "$X_SIZE" in ''|*[!0-9]*) X_SIZE= ;; esac
    info "Recoupement avec update check : nom et SHA-256 identiques."
  else
    warn "update check ne liste pas d'artefact deb linux-$HOST_ARCH : seul le manifeste d'install.sh fait foi."
  fi
fi
fi   # ===== fin des sections 6 et 7 =====
[ -n "$TARGET" ] || TARGET=$PKG_VER

# --- 8. Espace disque -----------------------------------------------------------
DEB_SIZE=${X_SIZE:-0}
if [ "$DEB_SIZE" -le 0 ]; then
  mb=$(sed -n 's/^  package:   .* (\([0-9]*\) MB)$/\1/p' "$RUN/plan.out" 2>/dev/null | head -n 1) || true; case "$mb" in ""|*[!0-9]*) mb=1024 ;; esac
  DEB_SIZE=$(( mb * 1048576 + 1048576 ))
fi
ISIZE=$(( PKG_ISIZE_KB * 1024 ))
BK_REQ=$ST_BK_REQ
case "$BK_REQ" in ''|*[!0-9]*)
  ucmd du 600 -- du -sb --exclude=backups -- "$T_DATA" || true
  BK_REQ=$(awk 'NR==1{print $1}' "$RUN/du.out"); case "$BK_REQ" in ''|*[!0-9]*) BK_REQ=0 ;; esac
  warn "taille de sauvegarde non fournie par update status : estimation par du = $(human "$BK_REQ")." ;;
esac
MARGIN=$(( 512 * 1048576 ))
NEED_DATA=$(( BK_REQ + BK_REQ / 10 + ISIZE + MARGIN ))          # sauvegarde pre-<version> + copie de la release
NEED_ROOT=$(( DEB_SIZE * 2 + MARGIN ))                            # téléchargement dans $BASE
NEED_OPT=$(( ISIZE + ISIZE / 5 + MARGIN ))                        # paquet déployé
FREE_DATA=$(free_bytes_user || echo 0); case "$FREE_DATA" in ''|*[!0-9]*) FREE_DATA=0 ;; esac
FREE_ROOT=$(free_bytes_root "$BASE") || die $E_DISK "df impossible sur $BASE"
OPT_DIR=$(dirname -- "$(dirname -- "$TIMON_CLI_REAL")")
FREE_OPT=$(free_bytes_root "$OPT_DIR") || die $E_DISK "df impossible sur $OPT_DIR"
info "Espace : données $(human "$FREE_DATA") libres (besoin ~$(human "$NEED_DATA")), $BASE $(human "$FREE_ROOT") (besoin ~$(human "$NEED_ROOT")), $OPT_DIR $(human "$FREE_OPT") (besoin ~$(human "$NEED_OPT"))"
DISK_OK=1
[ "$FREE_DATA" -ge "$NEED_DATA" ] || { warn "espace insuffisant pour la sauvegarde Timon dans $T_DATA."; DISK_OK=0; }
if [ "$NEED_INSTALL" = 1 ]; then
  [ "$FREE_ROOT" -ge "$NEED_ROOT" ] || { warn "espace insuffisant dans $BASE pour le téléchargement."; DISK_OK=0; }
  [ "$FREE_OPT" -ge "$NEED_OPT" ] || { warn "espace insuffisant dans $OPT_DIR pour le paquet."; DISK_OK=0; }
fi

# --- 9. Missions ---------------------------------------------------------------
MISSIONS=?
if [ "$MODE" = check ]; then
  MISSIONS=$(missions_running || echo '?')
else
  check_missions "avant installation"
fi

# --- 10. Plan ------------------------------------------------------------------
hr
say "PLAN DE MISE À JOUR"
say "  Compte Timon       : $T_USER (uid $T_UID) — unité $T_UNIT — données $T_DATA"
say "  Paquet installé    : $PKG_NAME $PKG_VER — service : $ST_DAEMON (status $ST_STATUS)"
say "  Version visée      : $TARGET (canal $CHANNEL${CK_PUBLISHED:+, publiée $CK_PUBLISHED})"
[ "$NEED_INSTALL" = 0 ] || say "  Paquet             : $M_NAME — sha256 $M_SHA — signature du manifeste : $M_SIG"
say "  Ports de l'unité   : ${PORTS_BEFORE:-?} — app web : ${APP_PORT_BEFORE:-?} — attendu par le proxy : ${EXPECTED_PORT:-?}"
say "  Missions vivantes  : $MISSIONS"
[ "$RUN_INSTALLER" = 0 ] || say "  install.sh         : identique à la référence (SHA-256 $NEW_SUM)"
say "  Espace disque      : $([ "$DISK_OK" = 1 ] && echo suffisant || echo INSUFFISANT)"
say "  Étapes :"
n=1
if [ "$NEED_INSTALL" = 1 ]; then
  say "   $n. install.sh --download-only (root, TMPDIR root 700) : manifeste signé, taille et SHA-256"; n=$((n+1))
  say "   $n. revérification root : SHA-256, taille, champs Package/Version/Architecture du .deb"; n=$((n+1))
  say "   $n. apt-get install -y --no-remove $PKG_DIR/$M_NAME (root)"; n=$((n+1))
fi
if [ "$NEED_INSTALL" = 1 ] || [ "$NEED_APPLY" = 1 ]; then
  say "   $n. (compte $T_USER) timon update apply — bascule du service sur $TARGET"; n=$((n+1))
fi
say "   $n. (compte $T_USER) timon update status ; si approbation requise : affichage + confirmation, puis timon update approve <daemonVersion lu>"; n=$((n+1))
say "   $n. vérifications : version du daemon, timon doctor, port d'écoute, résumé"
hr

if [ "$MODE" = check ]; then
  [ "$DISK_OK" = 1 ] || warn "l'espace disque est insuffisant : la mise à jour réelle s'arrêterait."
  case "$MISSIONS" in 0) ;; *) warn "missions vivantes : $MISSIONS — la mise à jour réelle s'arrêterait (sauf --force-missions)." ;; esac
  info "--check : rien n'a été modifié."
  exit $E_CHECK_AVAILABLE
fi
[ "$DISK_OK" = 1 ] || die $E_DISK "espace disque insuffisant (voir ci-dessus)."

# --- 11. Téléchargement et vérification du paquet -------------------------------
DEB=
if [ "$NEED_INSTALL" = 1 ]; then
  info "install.sh --download-only (téléchargement et vérification par install.sh)…"
  if ! run_installer dl --download-only --channel "$CHANNEL" --format deb --server --no-service --no-launch; then
    cat -v -- "$RUN/dl.out" | sed "s/^/    /" | tail -n 20 >&2
    die $E_INSTALLER "install.sh --download-only a échoué (signature, taille ou SHA-256 refusés, ou réseau) : rien n'a été installé."
  fi
  M1_SHA=$M_SHA M1_VERSION=$M_VERSION M1_NAME=$M_NAME
  parse_plan "$RUN/dl.out"
  [ "$M_SHA" = "$M1_SHA" ] && [ "$M_VERSION" = "$M1_VERSION" ] && [ "$M_NAME" = "$M1_NAME" ] \
    || die $E_INSTALLER "le manifeste a changé entre --dry-run et --download-only : relancez."
  grep -qx 'Package verified.' "$RUN/dl.out" || die $E_INTERFACE "install.sh n'a pas confirmé « Package verified. »"
  DL_PATH=$(tail -n 1 "$RUN/dl.out")
  case "$DL_PATH" in "$RUN/tmp/"*"/$M_NAME") ;; *) die $E_INTERFACE "chemin du paquet inattendu dans la sortie d'install.sh : $DL_PATH" ;; esac
  [ -f "$DL_PATH" ] && [ ! -L "$DL_PATH" ] || die $E_PACKAGE "paquet introuvable : $DL_PATH"
  DEB="$RUN/$M_NAME"
  mv -f -- "$DL_PATH" "$DEB"
  chmod 600 -- "$DEB"
fi

verify_deb() { # revérification root, juste avant l'installation
  local sum size pkg ver arch
  [ -f "$DEB" ] && [ ! -L "$DEB" ] && [ "$(stat -c %u -- "$DEB")" = 0 ] || die $E_PACKAGE "paquet absent ou pas à root : $DEB"
  path_is_root_safe "$(dirname -- "$DEB")" || die $E_PACKAGE "dossier du paquet non sûr : $(dirname -- "$DEB")"
  sum=$(sha256sum -- "$DEB" | awk '{print $1}')
  [ "$sum" = "$M_SHA" ] || die $E_PACKAGE "SHA-256 du paquet $sum != manifeste $M_SHA"
  size=$(stat -c %s -- "$DEB")
  [ -z "$X_SIZE" ] || [ "$size" = "$X_SIZE" ] || die $E_PACKAGE "taille du paquet $size != annoncée $X_SIZE"
  pkg=$(dpkg-deb -f "$DEB" Package) ver=$(dpkg-deb -f "$DEB" Version) arch=$(dpkg-deb -f "$DEB" Architecture)
  [ "$pkg" = "$PKG_NAME" ] || die $E_PACKAGE "le paquet s'appelle « $pkg », attendu « $PKG_NAME »"
  [ "$ver" = "$TARGET" ] || die $E_PACKAGE "le paquet est en version « $ver », attendu « $TARGET »"
  [ "$arch" = "$DEB_ARCH" ] || [ "$arch" = all ] || die $E_PACKAGE "architecture « $arch » != $DEB_ARCH"
  info "Paquet revérifié en root : $M_NAME, SHA-256 $sum, $(human "$size"), $pkg $ver $arch"
}
if [ -n "$DEB" ]; then
  verify_deb
  NEW_ISIZE=$(dpkg-deb -f "$DEB" Installed-Size 2>/dev/null || true)
  case "$NEW_ISIZE" in ''|*[!0-9]*) NEW_ISIZE=0 ;; esac
  NEW_ISIZE=$(( NEW_ISIZE * 1024 ))
  if [ "$NEW_ISIZE" -gt 0 ] && [ "$FREE_OPT" -lt $(( NEW_ISIZE + NEW_ISIZE / 5 + MARGIN )) ]; then
    die $E_DISK "espace insuffisant dans $OPT_DIR pour $(human "$NEW_ISIZE") déployés."
  fi
fi

# --- 12. Dry-run : simulation apt et arrêt --------------------------------------
if [ "$MODE" = dryrun ]; then
  if [ -n "$DEB" ]; then
    info "Simulation apt (apt-get -s install) :"
    apt-get -s install --no-remove "$DEB" </dev/null 2>&1 | sed 's/^/    /' || warn "la simulation apt signale un problème (voir ci-dessus)."
  fi
  say ""
  say "--dry-run : commandes qui seraient lancées ensuite :"
  [ -z "$DEB" ] || say "  (root)        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-remove $PKG_DIR/$M_NAME"
  say "  ($T_USER) timon update apply"
  say "  ($T_USER) timon update status   -> si approbation requise : timon update approve <daemonVersion>"
  say "  ($T_USER) timon doctor --json ; timon app status --json"
  info "--dry-run : rien n'a été installé ni basculé (le paquet téléchargé est supprimé)."
  exit $E_OK
fi
fi   # ===== fin des sections 5 à 12 =====

if [ "$RESUME_PENDING" = 1 ]; then
  hr
  say "REPRISE : APPROBATION EN ATTENTE"
  say "  Compte Timon       : $T_USER (uid $T_UID) — unité $T_UNIT — données $T_DATA"
  say "  Paquet installé    : $PKG_NAME $PKG_VER — service en attente d'approbation : $ST_DAEMON"
  say "  Étapes : affichage des migrations, confirmation, timon update approve $ST_DAEMON, vérifications"
  hr
  case "$MODE" in
    check) info "--check : rien n'a été modifié."; exit $E_CHECK_AVAILABLE ;;
    dryrun) info "--dry-run : rien n'a été approuvé."; exit $E_OK ;;
  esac
fi

# --- 13. Confirmations ----------------------------------------------------------
hr
say "AVANT DE CONTINUER (le script ne peut pas le faire lui-même) :"
say "  1. Snapshot de la VM fait et vérifié."
say "  2. Maintenance activée dans la supervision (le service va redémarrer)."
confirm "Snapshot de VM et maintenance de supervision faits ?" "oui"
[ "$RESUME_PENDING" = 1 ] || confirm "Installer Timon $TARGET pour le compte $T_USER (unité $T_UNIT) ?" "installer"

# --- 14. Installation (root) ----------------------------------------------------
if [ -n "$DEB" ]; then
  FINAL="$PKG_DIR/$M_NAME"
  mv -f -- "$DEB" "$FINAL"; DEB=$FINAL
  verify_deb   # dernière vérification, immédiatement avant apt (dossier root 700)
  info "apt-get install de $DEB…"
  # SIGHUP ignoré : une coupure SSH ne doit pas interrompre dpkg en plein milieu.
  if ! ( umask 022; trap "" HUP; exec env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-remove \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$DEB" </dev/null ); then
    die $E_APT "apt-get install a échoué : le paquet $PKG_VER reste en place, le service n'a pas été touché."
  fi
  NEWV=$(dpkg-query -W -f='${Version}' "$PKG_NAME")
  [ "$NEWV" = "$TARGET" ] || die $E_APT "après apt, dpkg indique $PKG_NAME $NEWV au lieu de $TARGET."
  info "Paquet installé : $PKG_NAME $NEWV"
  PKG_VER=$NEWV
  # On garde les 3 derniers paquets (retour arrière possible).
  ls -1t -- "$PKG_DIR"/*.deb 2>/dev/null | tail -n +4 | while read -r old; do rm -f -- "$old"; done || true
fi

# --- 15. Bascule du service (compte Timon) --------------------------------------
# `timon update apply` reprend le PATH de l'appelant dans l'unité réécrite : on lui
# donne le PATH actuel du service, sans les dossiers de la release précédente.
service_path() {
  local p
  ucmd showenv2 30 -- systemctl --user show -p Environment --value -- "$T_UNIT" || { printf '%s\n' "$STD_PATH"; return; }
  p=$(tr ' ' '\n' <"$RUN/showenv2.out" | sed -n 's/^PATH=//p' | tail -n 1)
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
else
  info "Le service tourne déjà sur $ST_DAEMON : pas de bascule."
fi

# --- 16. Approbation ------------------------------------------------------------
RC_FINAL=$E_OK
wait_status() { # attend que status quitte « applying » (max $1 s)
  local end=$(( $(date +%s) + $1 ))
  while :; do
    if read_status; then [ "$ST_STATUS" != applying ] && return 0; fi
    [ "$(date +%s)" -lt "$end" ] || return 1
    sleep 5
  done
}
wait_status 600 || die $E_APPLY "le daemon ne répond pas (ou reste en « applying ») après la bascule."
[ "$ST_DAEMON" = "$PKG_VER" ] || die $E_APPLY "le service tourne en $ST_DAEMON au lieu de $PKG_VER : la bascule n'a pas eu lieu (voir timon doctor)."
if [ "$ST_STATUS" = pending ]; then
  hr
  say "APPROBATION REQUISE par Timon"
  say "  Version demandée (daemonVersion lu dans update status) : $ST_DAEMON"
  say "  Version actuelle des données : ${ST_DATA:-inconnue}"
  NDM=$(jlen "$RUN/status.out" .destructiveMigrations)
  if [ "$NDM" = -1 ]; then die $E_INTERFACE "update status : destructiveMigrations n'est pas une liste."; fi
  if [ "$NDM" -gt 0 ]; then
    say "  MIGRATIONS DESTRUCTRICES ($NDM) :"
    jget "$RUN/status.out" .destructiveMigrations | sed 's/^/    /'
  else
    say "  Migrations destructrices : aucune"
  fi
  say "  Sauvegarde Timon : ${ST_BK_PATH:-?} — requis $( [ -n "$ST_BK_REQ" ] && human "$ST_BK_REQ" || echo '?') — disponible $( [ -n "$ST_BK_AVAIL" ] && human "$ST_BK_AVAIL" || echo '?')"
  case "$ST_BK_REQ$ST_BK_AVAIL" in *[!0-9]*|'') ;; *)
    [ "$ST_BK_AVAIL" -ge $(( ST_BK_REQ + ST_BK_REQ / 10 )) ] || die $E_DISK "espace insuffisant pour la sauvegarde avant migration : rien n'est approuvé." ;;
  esac
  hr
  confirm "Approuver la sauvegarde et la migration des données vers $ST_DAEMON ?" "$ST_DAEMON"
  APPROVE_VER=$ST_DAEMON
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
    warn "(migration additive faite sans copie complète ? voir $T_DATA/backups et la doc « Upgrading »)"
    RC_FINAL=$E_POSTCHECK
  fi
elif [ "$ST_STATUS" = ready ]; then
  info "Aucune approbation requise (status=ready)."
else
  die $E_APPROVE "status inattendu après la bascule : $ST_STATUS ${ST_ERROR:-}"
fi

# --- 17. Vérifications finales --------------------------------------------------
read_status || die $E_POSTCHECK "« update status » ne répond plus."
[ "$ST_DAEMON" = "$TARGET" ] || { warn "le daemon annonce $ST_DAEMON, attendu $TARGET."; RC_FINAL=$E_POSTCHECK; }

# Le port : on attend que l'app web réécoute (redémarrage), au plus 120 s.
APP_PORT_AFTER= PORTS_AFTER=
end=$(( $(date +%s) + 120 ))
while :; do
  # L'unité a pu changer de nom : on la relit pour ce compte.
  if ucmd units2 30 -- systemctl --user is-active -- "$T_UNIT" && [ "$(head -n 1 "$RUN/units2.out")" = active ]; then
    APP_PORT_AFTER=$(app_port || true); case "$APP_PORT_AFTER" in *[!0-9]*) APP_PORT_AFTER= ;; esac
    PORTS_AFTER=$(listening_ports || true)
    if [ -n "$APP_PORT_AFTER" ] && printf ' %s ' "$PORTS_AFTER" | grep -q " $APP_PORT_AFTER "; then break; fi
  fi
  [ "$(date +%s)" -lt "$end" ] || break
  sleep 5
done
if ! ucmd units3 30 -- systemctl --user is-active -- "$T_UNIT" || [ "$(head -n 1 "$RUN/units3.out")" != active ]; then
  ucmd units4 30 -- systemctl --user list-unit-files --no-legend --no-pager --type=service -- 'timon-*.service' || true
  warn "l'unité $T_UNIT n'est pas active. Unités timon du compte : $(clean <"$RUN/units4.out" | awk '{print $1}' | tr '\n' ' ')"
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

PORT_MSG="inchangé (app $APP_PORT_AFTER)"
MISSING_PORTS=
for p in $PORTS_BEFORE; do printf " %s " "$PORTS_AFTER" | grep -q " $p " || MISSING_PORTS="$MISSING_PORTS $p"; done
MISSING_PORTS=${MISSING_PORTS# }
in_ports() { printf " %s " "$2" | grep -q " $1 "; }
port_alert() { hr; say "!!! $1"; say "!!! Le reverse proxy doit être corrigé (ce script ne le modifie pas)."; hr; [ "$RC_FINAL" != 0 ] || RC_FINAL=$E_PORT; }
if [ -z "$APP_PORT_AFTER" ]; then
  PORT_MSG="INCONNU : l'app web ne répond pas"; [ "$RC_FINAL" != 0 ] || RC_FINAL=$E_POSTCHECK
elif [ -n "$EXPECTED_PORT" ] && ! in_ports "$EXPECTED_PORT" "$PORTS_AFTER"; then
  # Le port attendu par le proxy (app web par défaut, ou --port) n'est plus en écoute.
  PORT_MSG="CHANGÉ : $EXPECTED_PORT n'écoute plus (app web : $APP_PORT_AFTER)"
  port_alert "LE PORT ATTENDU $EXPECTED_PORT N'EST PLUS EN ÉCOUTE : l'app web écoute sur $APP_PORT_AFTER"
elif [ -n "$APP_PORT_BEFORE" ] && [ "$APP_PORT_AFTER" != "$APP_PORT_BEFORE" ]; then
  PORT_MSG="CHANGÉ : app web $APP_PORT_BEFORE -> $APP_PORT_AFTER"
  port_alert "LE PORT DE L'APP WEB A CHANGÉ : $APP_PORT_BEFORE -> $APP_PORT_AFTER"
elif [ "$RESUME_PENDING" = 0 ] && [ -n "$MISSING_PORTS" ]; then
  # Un port qui écoutait avant (ex. daemon) a disparu. Les ports AJOUTÉS (missions, navigateur
  # intégré…) ne sont qu'informatifs. En reprise « pending », l'app n'écoutait pas avant : non comparé.
  PORT_MSG="CHANGÉ : ports disparus « $MISSING_PORTS » (avant « $PORTS_BEFORE », après « $PORTS_AFTER »)"
  port_alert "DES PORTS DE L'UNITÉ N'ÉCOUTENT PLUS : « $MISSING_PORTS » (après : « $PORTS_AFTER »)"
elif [ -z "$EXPECTED_PORT" ] && [ -z "$APP_PORT_BEFORE" ]; then
  PORT_MSG="NON COMPARÉ (port d'avant inconnu ; précisez --port) — app $APP_PORT_AFTER"
  [ "$RC_FINAL" != 0 ] || RC_FINAL=$E_POSTCHECK
fi
[ "$PORTS_BEFORE" = "$PORTS_AFTER" ] || [ -n "$MISSING_PORTS" ] || info "Ports de l'unité : avant « $PORTS_BEFORE », après « $PORTS_AFTER » (ajouts seulement)."

hr
say "RÉSUMÉ"
say "  Compte / unité     : $T_USER (uid $T_UID) / $T_UNIT"
say "  Paquet             : $PKG_NAME $(dpkg-query -W -f='${Version}' "$PKG_NAME")"
say "  Daemon             : $ST_DAEMON (status $ST_STATUS, données ${ST_DATA:-?})"
say "  timon doctor       : ok=$DOC_OK, bloquants=$DOC_BLOCKERS"
say "  Port app web       : $PORT_MSG — ports de l'unité : ${PORTS_AFTER:-?}"
say "  Sauvegarde Timon   : ${ST_BK_PATH:-?}"
say "  Paquet conservé    : ${DEB:-—}"
say "  Code de sortie     : $RC_FINAL"
say "  Pensez à : vérifier l'interface web, lancer une petite mission, puis lever la maintenance de supervision."
hr
exit "$RC_FINAL"
