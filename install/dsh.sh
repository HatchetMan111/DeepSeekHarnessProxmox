#!/usr/bin/env bash
# ============================================================================
#  DeepSeek Harness (dsh) – Proxmox LXC Installer
#  Stil: Proxmox VE Community Scripts – läuft auf dem Proxmox-Host (PVE 8.x)
#
#  Einzeiler:
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DeepSeekHarnessProxmox/main/install/dsh.sh)"
#
#  Mit eigener CT-ID / angepassten Ressourcen (Umgebungsvariablen):
#    CTID=150 CORES=4 MEM_MB=4096 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DeepSeekHarnessProxmox/main/install/dsh.sh)"
#
#  Existiert die CT-ID bereits, wird das Script im Update-Modus ausgeführt.
# ============================================================================

# -E: ERR-Trap auch in Funktionen/Subshells | -e: bei Fehler abbrechen
# -u: ungesetzte Variablen sind Fehler      | -o pipefail: Pipeline-Fehler zählen
set -Eeuo pipefail

# ── Sprache / Language: INSTALLER_LANG=auto|de|en ──────────────────────────
# auto: de_* locale → Deutsch, alles andere → English. Override: INSTALLER_LANG=de|en
INSTALLER_LANG="${INSTALLER_LANG:-auto}"
if [[ "$INSTALLER_LANG" == "auto" ]]; then
  case "${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}" in
    de*) INSTALLER_LANG="de" ;;
    *)   INSTALLER_LANG="en" ;;
  esac
fi
case "$INSTALLER_LANG" in de|en) ;; *) INSTALLER_LANG="en" ;; esac
t() { if [[ "$INSTALLER_LANG" == "en" ]]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }

# WICHTIG: Kein globales 'umask 077' – pct create legt den Rootfs-Mountpunkt
# damit als 0700 root:root an, und die Userns-Extraktion des Templates
# scheitert mit "tar: .../rootfs: Cannot open: Permission denied".
# Das Host-Log (enthält den Token-Link) wird stattdessen gezielt mit 0600 angelegt.

# ───────────────────────────── Variablen ────────────────────────────────────
REPO_USER="HatchetMan111"
REPO_NAME="DeepSeekHarnessProxmox"
BRANCH="main"
RAW_BASE="https://raw.githubusercontent.com/${REPO_USER}/${REPO_NAME}/${BRANCH}"

APP="dsh"
APP_NAME="DeepSeek Harness"

CTID="${CTID:-}"                    # leer → automatisch die nächste freie ID
HOST_NAME="${HOST_NAME:-DeepSeekHarness}"   # Hostname des Containers
STORAGE="${STORAGE:-auto}"          # "auto" → erste aktive Storage mit rootdir
VZTMP_STORAGE="${VZTMP_STORAGE:-auto}"   # "auto" → erste aktive Storage mit vztmpl
NET_BRIDGE="${NET_BRIDGE:-vmbr0}"

PCT_OSVERSION="${PCT_OSVERSION:-12}"
CORES="${CORES:-2}"
MEM_MB="${MEM_MB:-4096}"            # npm/dsh + Agent-Sessions brauchen Luft
SWAP_MB="${SWAP_MB:-1024}"
DISK_GB="${DISK_GB:-16}"

PUBLIC_PORT="${PUBLIC_PORT:-8080}"  # extern erreichbarer Port (nginx)
DSH_PORT="${DSH_PORT:-3080}"        # interner dsh-Port (nur 127.0.0.1)
DSH_VERSION="${DSH_VERSION:-0.2.1-rc.2}"  # getestet; "latest" für Auto-Update
PNPM_VERSION="${PNPM_VERSION:-12.15.0}"   # pnpm für den dsh-Plugin-Manager

# FileBrowser: Dateizugriff auf den dsh-Workspace (optional, standardmäßig an)
INSTALL_FILEBROWSER="${INSTALL_FILEBROWSER:-1}"
FILEBROWSER_PORT="${FILEBROWSER_PORT:-8081}"
FILEBROWSER_USER="${FILEBROWSER_USER:-admin}"
FILEBROWSER_PASSWORD="${FILEBROWSER_PASSWORD:-admin}"
FILEBROWSER_ROOT="${FILEBROWSER_ROOT:-/opt/dsh}"
FILEBROWSER_VERSION="${FILEBROWSER_VERSION:-2.63.23}"

INNER_FILE="dsh-inner.sh"
INNER_URL="${INNER_URL:-${RAW_BASE}/install/${INNER_FILE}}"
HOST_LOG="/tmp/${APP}-install-$(date +%Y%m%d-%H%M%S).log"
# Log enthält den Token-Link → von Anfang an nur für root lesbar (tee behält
# die Rechte einer bestehenden Datei bei). Fallback über umask nur fürs Anlegen.
( umask 077; : > "$HOST_LOG" ) 2>/dev/null || true

# Update-Modus für bestehende CTs erzwingen (nur nötig, wenn der CT umbenannt
# wurde und weder Beschreibung noch dsh-Marker im Container passen).
FORCE_UPDATE="${FORCE_UPDATE:-0}"

# DeepSeek-API-Key: optional per Umgebungsvariable setzen (Automatisierung),
# sonst wird bei interaktivem Lauf danach gefragt. Leer = überspringen
# (Key kann jederzeit in der Web UI unter Settings → Models eingetragen werden).
DEEPSEEK_API_KEY="${DEEPSEEK_API_KEY:-}"
KEY_FILE_HOST=""
KEY_FILE_CT=""
cleanup() {
  if [[ -n "${KEY_FILE_HOST:-}" ]]; then rm -f "$KEY_FILE_HOST"; fi
  # Key-Datei auch im Container entfernen, falls das Inner-Script sie nicht
  # mehr einlesen konnte (z. B. Abbruch vor dem Lesen).
  if [[ -n "${KEY_FILE_CT:-}" ]]; then
    pct exec "$CTID" -- rm -f "$KEY_FILE_CT" >/dev/null 2>&1 || true
  fi
  return 0
}
trap cleanup EXIT

# ───────────────────────────── Ausgabe-Helfer ───────────────────────────────
YW='\033[33m'; GN='\033[1;92m'; RD='\033[01;31m'; BL='\033[36m'; CL='\033[m'
CM="${GN}✔${CL}"; CROSS="${RD}✘${CL}"; INFO="${BL}ℹ${CL}"
msg_info()  { echo -e " ${INFO} ${1}"; }
msg_ok()    { echo -e " ${CM} ${1}"; }
msg_fatal() { echo -e " ${CROSS} ${1}" >&2; exit 1; }

validate_port() {
  local name="$1" val="$2"
  if [[ ! "$val" =~ ^[0-9]+$ ]] || (( val < 1 || val > 65535 )); then
    msg_fatal "$(t "${name} muss eine Portnummer (1-65535) sein (ist: '${val}')." "Port number must be between 1-65535 for ${name} (got: '${val}').")"
  fi
}

[[ "$DSH_VERSION" =~ ^[A-Za-z0-9._-]+$ ]] \
  || msg_fatal "$(t "DSH_VERSION enthält unerwartete Zeichen (erlaubt: [A-Za-z0-9._-])." "DSH_VERSION contains unexpected characters (allowed: [A-Za-z0-9._-]).")"
[[ "$PNPM_VERSION" =~ ^[A-Za-z0-9._-]+$ ]] \
  || msg_fatal "$(t "PNPM_VERSION enthält unerwartete Zeichen (erlaubt: [A-Za-z0-9._-])." "PNPM_VERSION contains unexpected characters (allowed: [A-Za-z0-9._-]).")"

case "$INSTALL_FILEBROWSER" in
  0|1) ;;
  *) msg_fatal "$(t "INSTALL_FILEBROWSER muss 0 oder 1 sein." "INSTALL_FILEBROWSER must be 0 or 1.")" ;;
esac
if [[ "$INSTALL_FILEBROWSER" == "1" ]]; then
  validate_port "FILEBROWSER_PORT" "$FILEBROWSER_PORT"
  [[ "$FILEBROWSER_USER" =~ ^[A-Za-z0-9._-]{1,32}$ ]] \
    || msg_fatal "$(t "FILEBROWSER_USER: erlaubt sind 1-32 Zeichen aus [A-Za-z0-9._-]." "FILEBROWSER_USER: allowed are 1-32 characters from [A-Za-z0-9._-].")"
  [[ "$FILEBROWSER_PASSWORD" =~ ^[A-Za-z0-9._!@#%^\&*+=-]{1,64}$ ]] \
    || msg_fatal "$(t "FILEBROWSER_PASSWORD: erlaubt sind 1-64 Zeichen aus [A-Za-z0-9._!@#%^&*+=-]." "FILEBROWSER_PASSWORD: allowed are 1-64 characters from [A-Za-z0-9._!@#%^&*+=-].")"
  [[ "$FILEBROWSER_ROOT" =~ ^/[A-Za-z0-9._/-]+$ ]] \
    || msg_fatal "$(t "FILEBROWSER_ROOT muss ein absoluter Pfad ohne Leerzeichen/Sonderzeichen sein." "FILEBROWSER_ROOT must be an absolute path without spaces/special characters.")"
  [[ "$FILEBROWSER_VERSION" =~ ^[A-Za-z0-9._-]+$ ]] \
    || msg_fatal "$(t "FILEBROWSER_VERSION enthält unerwartete Zeichen." "FILEBROWSER_VERSION contains unexpected characters.")"
  FILEBROWSER_VERSION="${FILEBROWSER_VERSION#v}"
fi

# ── Ports / Container-Parameter / Ressourcen validieren ─────────────────────
validate_port "PUBLIC_PORT" "$PUBLIC_PORT"
validate_port "DSH_PORT" "$DSH_PORT"
[[ "$PUBLIC_PORT" != "$DSH_PORT" ]] \
  || msg_fatal "$(t "PUBLIC_PORT und DSH_PORT müssen unterschiedlich sein (beide ${PUBLIC_PORT})." "PUBLIC_PORT and DSH_PORT must be different (both ${PUBLIC_PORT}).")"
if [[ "$INSTALL_FILEBROWSER" == "1" ]] \
  && [[ "$FILEBROWSER_PORT" == "$PUBLIC_PORT" || "$FILEBROWSER_PORT" == "$DSH_PORT" ]]; then
  msg_fatal "$(t "FILEBROWSER_PORT (${FILEBROWSER_PORT}) kollidiert mit PUBLIC_PORT/DSH_PORT." "FILEBROWSER_PORT (${FILEBROWSER_PORT}) collides with PUBLIC_PORT/DSH_PORT.")"
fi

if [[ -n "$CTID" ]]; then
  if [[ ! "$CTID" =~ ^[0-9]+$ ]] || (( CTID < 100 || CTID > 999999999 )); then
    msg_fatal "$(t "CTID muss eine numerische Container-ID sein (ist: '${CTID}')." "CTID must be a numeric container ID (got: '${CTID}').")"
  fi
fi
[[ "$PCT_OSVERSION" =~ ^[0-9]+$ ]] \
  || msg_fatal "$(t "PCT_OSVERSION muss eine Debian-Hauptversion sein (z. B. 12)." "PCT_OSVERSION must be a Debian major version (e.g. 12).")"
if [[ ! "$CORES" =~ ^[0-9]+$ ]] || (( CORES < 1 || CORES > 128 )); then
  msg_fatal "$(t "CORES muss eine Zahl zwischen 1 und 128 sein (ist: '${CORES}')." "CORES must be a number between 1 and 128 (got: '${CORES}').")"
fi
if [[ ! "$MEM_MB" =~ ^[0-9]+$ ]] || (( MEM_MB < 512 )); then
  msg_fatal "$(t "MEM_MB muss eine Zahl >= 512 sein (ist: '${MEM_MB}')." "MEM_MB must be a number >= 512 (got: '${MEM_MB}').")"
fi
[[ "$SWAP_MB" =~ ^[0-9]+$ ]] \
  || msg_fatal "$(t "SWAP_MB muss eine Zahl >= 0 sein (ist: '${SWAP_MB}')." "SWAP_MB must be a number >= 0 (got: '${SWAP_MB}').")"
if [[ ! "$DISK_GB" =~ ^[0-9]+$ ]] || (( DISK_GB < 4 )); then
  msg_fatal "$(t "DISK_GB muss eine Zahl >= 4 sein (ist: '${DISK_GB}')." "DISK_GB must be a number >= 4 (got: '${DISK_GB}').")"
fi
[[ "$HOST_NAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] \
  || msg_fatal "$(t "HOST_NAME: erlaubt sind 1-63 Zeichen aus [A-Za-z0-9-] (ist: '${HOST_NAME}')." "HOST_NAME: allowed are 1-63 characters from [A-Za-z0-9-] (got: '${HOST_NAME}').")"
[[ "$NET_BRIDGE" =~ ^[A-Za-z0-9._-]{1,32}$ ]] \
  || msg_fatal "$(t "NET_BRIDGE enthält unerwartete Zeichen (ist: '${NET_BRIDGE}')." "NET_BRIDGE contains unexpected characters (got: '${NET_BRIDGE}').")"
[[ "$STORAGE" == "auto" || "$STORAGE" =~ ^[A-Za-z0-9._-]+$ ]] \
  || msg_fatal "$(t "STORAGE enthält unerwartete Zeichen (ist: '${STORAGE}')." "STORAGE contains unexpected characters (got: '${STORAGE}').")"
[[ "$VZTMP_STORAGE" =~ ^[A-Za-z0-9._-]+$ ]] \
  || msg_fatal "$(t "VZTMP_STORAGE enthält unerwartete Zeichen (ist: '${VZTMP_STORAGE}')." "VZTMP_STORAGE contains unexpected characters (got: '${VZTMP_STORAGE}').")"

# ───────────────────── Vollständige Fehlermeldungskette ─────────────────────
on_error() {
  local ec="$1" ln="$2" cmd="$3"
  echo "" >&2
  echo -e "$(t "${RD}━━━━━━━━ FEHLERKETTE ━━━━━━━━${CL}" "${RD}━━━━━━━━ ERROR CHAIN ━━━━━━━━${CL}")" >&2
  echo -e " Exit-Code : ${ec}" >&2
  echo -e "$(t " Zeile     : ${ln}" " Line      : ${ln}")" >&2
  echo -e " Befehl    : ${cmd}" >&2
  if [[ -s "$HOST_LOG" ]]; then
    echo -e "$(t "${RD}── letzte 40 Zeilen des Installationslogs (${HOST_LOG}) ──${CL}" "${RD}── last 40 lines of the install log (${HOST_LOG}) ──${CL}")" >&2
    tail -n 40 "$HOST_LOG" >&2 || true
  fi
  echo -e "$(t "${YW} Debug-Tipps:${CL}" "${YW} Debug tips:${CL}")" >&2
  echo -e "$(t "  • Kompletten Ablauf verfolgen : bash -x <(wget -qLO - ${RAW_BASE}/install/dsh.sh)" "  • Trace the full run : bash -x <(wget -qLO - ${RAW_BASE}/install/dsh.sh)")" >&2
  echo -e "$(t "  · Im Container nachschauen   : pct enter <CTID>  →  Log: journalctl -u ${APP} -e" "  · Inspect inside container  : pct enter <CTID>  →  log: journalctl -u ${APP} -e")" >&2
  echo -e "${RD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${CL}" >&2
  exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ───────────────────────── 1. Host-Voraussetzungen ──────────────────────────
[[ $EUID -eq 0 ]] || msg_fatal "$(t "Bitte als root ausführen (z. B. via 'bash -c \"\$(wget ...)\"' auf der PVE-Shell)." "Please run as root (e.g. via 'bash -c \"\$(wget ...)\"' on the PVE shell).")"
command -v pct   >/dev/null || msg_fatal "$(t "'pct' nicht gefunden – bitte auf einem Proxmox-VE-Host ausführen." "'pct' not found – please run on a Proxmox VE host.")"
command -v pveam >/dev/null || msg_fatal "$(t "'pveam' nicht gefunden – bitte auf einem Proxmox-VE-Host ausführen." "'pveam' not found – please run on a Proxmox VE host.")"

echo -e "${GN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${CL}"
echo -e "$(t "${GN} ${APP_NAME} – LXC Installer (Community-Scripts-Stil)${CL}" "${GN} ${APP_NAME} – LXC installer (community-scripts style)${CL}")"
echo -e "${GN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${CL}"

# ─────────────────── Optional: DeepSeek-API-Key beschaffen ──────────────────
if [[ -z "$DEEPSEEK_API_KEY" ]]; then
  # Auch bei "curl | bash" funktioniert die Abfrage über das Terminal.
  TTY_IN=""
  if [[ -t 0 ]]; then
    TTY_IN="/dev/stdin"
  elif (exec 3</dev/tty) 2>/dev/null; then
    TTY_IN="/dev/tty"
  fi
  if [[ -n "$TTY_IN" ]]; then
    echo ""
    echo -e "$(t " ${YW}Optional: DeepSeek-API-Key hinterlegen${CL}" " ${YW}Optional: store DeepSeek API key${CL}")"
    echo -e "$(t " Der Key wird nur lokal im Container gespeichert (${YW}/var/lib/dsh/.credentials.yaml${CL}, Modus 600)." " The key is stored only locally in the container (${YW}/var/lib/dsh/.credentials.yaml${CL}, mode 600).")"
    echo -e "$(t " Überspringen mit Enter – konfigurierbar jederzeit in der Web UI (Settings → Models)." " Press Enter to skip – can be configured anytime in the Web UI (Settings → Models).")"
    if ! read -rs -p "$(t " API-Key [Enter = überspringen]: " " API key [Enter = skip]: ")" DEEPSEEK_API_KEY < "$TTY_IN"; then
      DEEPSEEK_API_KEY=""
    fi
    echo ""
  else
    msg_info "$(t "Kein Terminal für die Key-Abfrage – übersprungen (später in Settings → Models)." "No terminal for the API key prompt – skipped (can be set later in Settings → Models).")"
  fi
fi
# Erst Leerzeichen an den Rändern trimmen, dann "Bearer "-Präfix entfernen.
# Reihenfolge wichtig: ein Whitespace-Strip vor dem Präfix würde aus
# "Bearer sk-..." ein "Bearersk-..." machen (besteht die Regex, ist aber kaputt).
DEEPSEEK_API_KEY="${DEEPSEEK_API_KEY#"${DEEPSEEK_API_KEY%%[![:space:]]*}"}"
DEEPSEEK_API_KEY="${DEEPSEEK_API_KEY%"${DEEPSEEK_API_KEY##*[![:space:]]}"}"
DEEPSEEK_API_KEY="${DEEPSEEK_API_KEY#Bearer }"
DEEPSEEK_API_KEY="${DEEPSEEK_API_KEY#bearer }"
DEEPSEEK_API_KEY="${DEEPSEEK_API_KEY//[[:space:]]/}"
if [[ -n "$DEEPSEEK_API_KEY" ]]; then
  if [[ ! "$DEEPSEEK_API_KEY" =~ ^[A-Za-z0-9_.-]{20,}$ ]]; then
    msg_fatal "$(t "API-Key hat unerwartetes Format (mind. 20 Zeichen aus [A-Za-z0-9_.-] erwartet)." "API key has unexpected format (expected at least 20 characters from [A-Za-z0-9_.-]).")"
  fi
  [[ "$DEEPSEEK_API_KEY" == sk-* ]] \
    || msg_info "$(t "Hinweis: DeepSeek-API-Keys beginnen üblicherweise mit 'sk-' (Format wird trotzdem akzeptiert)." "Note: DeepSeek API keys usually start with 'sk-' (format is still accepted).")"
  KEY_FILE_HOST="$(mktemp /tmp/.dsh-apikey.XXXXXX)"
  printf '%s' "$DEEPSEEK_API_KEY" > "$KEY_FILE_HOST"
  chmod 600 "$KEY_FILE_HOST"
fi

# ───────────────────────────── 2. CT-ID wählen ──────────────────────────────
if [[ -z "$CTID" ]]; then
  CTID="$(pvesh get /cluster/nextid)"
  msg_info "$(t "Keine CT-ID angegeben – verwende nächste freie ID: ${CTID}" "No CT ID given – using next free ID: ${CTID}")"
fi
[[ "$CTID" =~ ^[0-9]+$ ]] \
  || msg_fatal "$(t "CT-ID '${CTID}' ist nicht numerisch (pvesh get /cluster/nextid lieferte Unerwartetes)." "CT ID '${CTID}' is not numeric (pvesh get /cluster/nextid returned something unexpected).")"
if pct status "$CTID" >/dev/null 2>&1; then
  UPDATE_MODE=1
  # Sicherheitsnetz: nicht versehentlich einen fremden Container umkonfigurieren.
  CT_HOSTNAME="$(pct config "$CTID" 2>/dev/null | awk -F': ' '/^hostname:/ {print $2}')"
  CT_DESC="$(pct config "$CTID" 2>/dev/null | awk -F': ' '/^description:/ {print $2}')"
  if [[ "$CT_HOSTNAME" == "$HOST_NAME" ]] \
    || [[ "$CT_DESC" == *"${APP_NAME}"* ]] \
    || pct exec "$CTID" -- test -f /usr/local/bin/dsh-start.sh 2>/dev/null; then
    msg_info "$(t "CT ${CTID} existiert bereits → Update-Modus (idempotente Neuinstallation)" "CT ${CTID} already exists → update mode (idempotent reinstall)")"
  elif [[ "$FORCE_UPDATE" == "1" ]]; then
    msg_info "$(t "CT ${CTID} existiert, sieht aber nicht nach ${APP_NAME} aus → Update-Modus erzwungen (FORCE_UPDATE=1)" "CT ${CTID} exists but does not look like ${APP_NAME} → update mode forced (FORCE_UPDATE=1)")"
  else
    msg_fatal "$(t "CT ${CTID} existiert, ist aber offenbar kein ${APP_NAME}-Container (Hostname: '${CT_HOSTNAME:-?}'). Abbruch, um fremde Container nicht umzukonfigurieren. Wenn das Absicht ist: FORCE_UPDATE=1 setzen." "CT ${CTID} exists but is apparently not a ${APP_NAME} container (hostname: '${CT_HOSTNAME:-?}'). Aborting to avoid reconfiguring a foreign container. If this is intended, set FORCE_UPDATE=1.")"
  fi
else
  UPDATE_MODE=0
fi

# ────────────────────── 3. Container erzeugen (nur neu) ─────────────────────
if [[ "$UPDATE_MODE" -eq 0 ]]; then
  msg_info "$(t "Storage wird ermittelt" "Detecting storage")"
  NEED_KIB=$(( DISK_GB * 1024 * 1024 ))
  if [[ "$STORAGE" == "auto" ]]; then
    # Erste aktive rootdir-Storage mit ausreichend freiem Platz wählen
    # (funktioniert für dir, lvmthin, zfspool … – pvesm listet alle rootdir-fähigen Typen).
    STORAGE="$(pvesm status -content rootdir \
      | awk -v need="$NEED_KIB" 'NR>1 && $3 == "active" && $6 ~ /^[0-9]+$/ && $6 >= need && !seen {print $1; seen=1}')"
    [[ -n "$STORAGE" ]] || msg_fatal "$(t "Keine aktive Storage mit Inhaltstyp 'rootdir' und mindestens ${DISK_GB} GB frei gefunden (pvesm status prüfen). STORAGE=<name> setzen oder Platz schaffen." "No active storage with content type 'rootdir' and at least ${DISK_GB} GB free found (check pvesm status). Set STORAGE=<name> or free up space.")"
    msg_ok "$(t "Rootfs-Storage: ${STORAGE} (auto)" "Rootfs storage: ${STORAGE} (auto)")"
  else
    STORAGE_AVAIL_KIB="$(pvesm status -content rootdir | awk -v s="$STORAGE" 'NR>1 && $1 == s && $3 == "active" {print $6}')"
    if [[ -z "$STORAGE_AVAIL_KIB" ]]; then
      msg_fatal "$(t "Storage '${STORAGE}' ist nicht aktiv oder unterstützt keinen Inhaltstyp 'rootdir' (pvesm status -content rootdir)." "Storage '${STORAGE}' is not active or does not support content type 'rootdir' (pvesm status -content rootdir).")"
    fi
    if [[ "$STORAGE_AVAIL_KIB" =~ ^[0-9]+$ ]] && (( STORAGE_AVAIL_KIB < NEED_KIB )); then
      msg_fatal "$(t "Storage '${STORAGE}' hat zu wenig freien Platz: ${STORAGE_AVAIL_KIB} KiB frei, ${NEED_KIB} KiB (${DISK_GB} GB) nötig. STORAGE=<name> setzen oder Platz schaffen." "Storage '${STORAGE}' has too little free space: ${STORAGE_AVAIL_KIB} KiB free, ${NEED_KIB} KiB (${DISK_GB} GB) needed. Set STORAGE=<name> or free up space.")"
    fi
    msg_ok "$(t "Rootfs-Storage: ${STORAGE}" "Rootfs storage: ${STORAGE}")"
  fi

  if [[ "$VZTMP_STORAGE" == "auto" ]]; then
    VZTMP_STORAGE="$(pvesm status -content vztmpl | awk 'NR>1 && $3 == "active" && !seen {print $1; seen=1}')"
    [[ -n "$VZTMP_STORAGE" ]] || msg_fatal "$(t "Keine aktive Storage für Container-Templates (vztmpl) gefunden. VZTMP_STORAGE=<name> setzen." "No active storage for container templates (vztmpl) found. Set VZTMP_STORAGE=<name>.")"
  fi
  pvesm status -content vztmpl | awk 'NR>1 && $3 == "active" {print $1}' | grep -x "$VZTMP_STORAGE" >/dev/null \
    || msg_fatal "$(t "Storage '${VZTMP_STORAGE}' ist nicht aktiv oder unterstützt keine Container-Templates (vztmpl). VZTMP_STORAGE=<name> setzen." "Storage '${VZTMP_STORAGE}' is not active or does not support container templates (vztmpl). Set VZTMP_STORAGE=<name>.")"
  msg_info "$(t "Template-Storage: ${VZTMP_STORAGE}" "Template storage: ${VZTMP_STORAGE}")"

  msg_info "$(t "Debian-${PCT_OSVERSION}-Template wird gesucht" "Looking for Debian ${PCT_OSVERSION} template")"
  pveam update >/dev/null
  HOST_ARCH="$(dpkg --print-architecture)"
  TEMPLATE="$(pveam available --section system \
              | awk -v ver="$PCT_OSVERSION" -v arch="$HOST_ARCH" \
                  '$1 == "system" && $2 ~ ("^debian-" ver "-standard_.*_" arch "\\.tar\\.") {print $2}' \
              | sort -V | tail -n1)"
  [[ -n "$TEMPLATE" ]] || msg_fatal "$(t "Kein debian-${PCT_OSVERSION}-standard-Template für ${HOST_ARCH} gefunden (pveam update/Netz prüfen)." "No debian-${PCT_OSVERSION}-standard template found for ${HOST_ARCH} (check pveam update/network).")"
  if ! pveam list "$VZTMP_STORAGE" | grep -F "$TEMPLATE" >/dev/null; then
    pveam download "$VZTMP_STORAGE" "$TEMPLATE" >/dev/null
  fi
  msg_ok "Template: ${TEMPLATE}"

  ROOT_PW="$(openssl rand -base64 15)"
  msg_info "$(t "LXC-Container ${CTID} wird erstellt (${CORES} vCPU / ${MEM_MB} MB RAM / ${DISK_GB} GB)" "Creating LXC container ${CTID} (${CORES} vCPU / ${MEM_MB} MB RAM / ${DISK_GB} GB)")"
  # stderr von pct create auffangen und im Fehlerfall vollständig zeigen –
  # sonst steht in der Fehlerkette nur der Befehl ohne die eigentliche Ursache.
  if ! PCT_CREATE_ERR="$(pct create "$CTID" "${VZTMP_STORAGE}:vztmpl/${TEMPLATE}" \
    --hostname "$HOST_NAME" \
    --cores "$CORES" \
    --memory "$MEM_MB" \
    --swap "$SWAP_MB" \
    --rootfs "${STORAGE}:${DISK_GB}" \
    --net0 "name=eth0,bridge=${NET_BRIDGE},ip=dhcp" \
    --features nesting=1 \
    --unprivileged 1 \
    --onboot 1 \
    --start 1 \
    --password "$ROOT_PW" \
    --description "DeepSeek Harness Web UI – http://<IP>:${PUBLIC_PORT}<br>Installiert am $(date '+%Y-%m-%d %H:%M')" \
    2>&1 >/dev/null)"; then
    echo "" >&2
    echo -e "$(t "${RD}pct create meldete:${CL}" "${RD}pct create reported:${CL}")" >&2
    printf '%s\n' "${PCT_CREATE_ERR:-unbekannter Fehler}" >&2
    msg_fatal "$(t "Container ${CTID} konnte nicht erstellt werden (Details oben). Prüfen: pvesm status · pveam list ${VZTMP_STORAGE} · Bridge '${NET_BRIDGE}' · freier Platz auf '${STORAGE}'. Reste ggf. entfernen: pct destroy ${CTID} --force" "Container ${CTID} could not be created (details above). Check: pvesm status · pveam list ${VZTMP_STORAGE} · bridge '${NET_BRIDGE}' · free space on '${STORAGE}'. Remove leftovers if needed: pct destroy ${CTID} --force")"
  fi
  printf '%s\n' "CT ${CTID} (${APP_NAME}) – Root-Passwort: ${ROOT_PW}" > "/root/${APP}-ct${CTID}.credentials"
  chmod 600 "/root/${APP}-ct${CTID}.credentials"
  msg_ok "$(t "Container erstellt – onboot aktiv, Root-PW in /root/${APP}-ct${CTID}.credentials" "Container created – onboot enabled, root password in /root/${APP}-ct${CTID}.credentials")"
else
  msg_info "$(t "Container wird gestartet (falls gestoppt)" "Starting container (if stopped)")"
  pct start "$CTID" 2>/dev/null || true
  # Auch bei bestehenden CTs Reboot-Sicherheit erzwingen.
  pct set "$CTID" --onboot 1 >/dev/null
fi

# ─────────────── 4. Auf Netzwerk im Container warten ────────────────────────
msg_info "$(t "Warte auf Netzwerk im Container" "Waiting for network in container")"
NET_OK=0
for _ in $(seq 1 30); do
  if pct exec "$CTID" -- getent hosts deb.debian.org >/dev/null 2>&1; then NET_OK=1; break; fi
  sleep 2
done
[[ "$NET_OK" -eq 1 ]] || msg_fatal "$(t "Container ${CTID} hat kein Netzwerk (DNS/Route prüfen: pct exec ${CTID} -- ip a)." "Container ${CTID} has no network (check DNS/route: pct exec ${CTID} -- ip a).")"
msg_ok "$(t "Netzwerk bereit" "Network ready")"

# ───────────── 5. Bootstrap (wget/ca-certs) + Inner-Script laden ────────────
msg_info "$(t "Bootstrap-Pakete im Container" "Bootstrap packages in container")"
pct exec "$CTID" -- env LANG=C.UTF-8 LC_ALL=C.UTF-8 bash -c \
  "export DEBIAN_FRONTEND=noninteractive; apt-get update -qq && apt-get install -y -qq ca-certificates wget >/dev/null"

msg_info "$(t "Lade Installations-Script: ${INNER_URL}" "Downloading install script: ${INNER_URL}")"
pct exec "$CTID" -- wget -qO "/tmp/${INNER_FILE}" "${INNER_URL}"

# API-Key (falls gesetzt) ohne Prozesslisten-Exposition in den CT pushen.
# Das Inner-Script liest die Datei und löscht sie sofort wieder.
if [[ -n "${DEEPSEEK_API_KEY:-}" && -f "${KEY_FILE_HOST:-}" ]]; then
  KEY_FILE_CT="/tmp/.dsh-apikey"
  pct push "$CTID" "$KEY_FILE_HOST" "$KEY_FILE_CT" >/dev/null
  pct exec "$CTID" -- chmod 600 "$KEY_FILE_CT"
  rm -f "$KEY_FILE_HOST"
  KEY_FILE_HOST=""
else
  # Keine Altlasten von abgebrochenen Läufen im Container.
  pct exec "$CTID" -- rm -f /tmp/.dsh-apikey
fi

# ──────────────── 6. Installation im Container ausführen ────────────────────
# Vollständige Ausgabe (stdout+stderr) parallel ins Host-Log schreiben;
# pipefail stellt sicher, dass ein Fehler des Inner-Scripts hier ankommt.
set -o pipefail
msg_info "$(t "Installiere ${APP_NAME} im Container (Log: ${HOST_LOG})" "Installing ${APP_NAME} in container (log: ${HOST_LOG})")"
INNER_ENV=(
  "DSH_VERSION=${DSH_VERSION}"
  "PNPM_VERSION=${PNPM_VERSION}"
  "INSTALLER_LANG=${INSTALLER_LANG}"
  "LANG=C.UTF-8"
  "LC_ALL=C.UTF-8"
  "NPM_CONFIG_UPDATE_NOTIFIER=false"
  "INSTALL_FILEBROWSER=${INSTALL_FILEBROWSER}"
  "FILEBROWSER_PORT=${FILEBROWSER_PORT}"
  "FILEBROWSER_USER=${FILEBROWSER_USER}"
  "FILEBROWSER_PASSWORD=${FILEBROWSER_PASSWORD}"
  "FILEBROWSER_ROOT=${FILEBROWSER_ROOT}"
  "FILEBROWSER_VERSION=${FILEBROWSER_VERSION}"
)
if [[ -n "$KEY_FILE_CT" ]]; then
  pct exec "$CTID" -- env "DSH_API_KEY_FILE=${KEY_FILE_CT}" "${INNER_ENV[@]}" \
    bash "/tmp/${INNER_FILE}" "$PUBLIC_PORT" "$DSH_PORT" 2>&1 | tee "$HOST_LOG"
else
  pct exec "$CTID" -- env "${INNER_ENV[@]}" \
    bash "/tmp/${INNER_FILE}" "$PUBLIC_PORT" "$DSH_PORT" 2>&1 | tee "$HOST_LOG"
fi

# ──────────────────────────── 7. Abschlussbox ───────────────────────────────
CT_IP="$(pct exec "$CTID" -- hostname -I | tr ' ' '\n' \
  | grep -E '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' | grep -v '^127\.' | head -n1 || true)"
# Absoluter Pfad: 'pct exec' hat nicht immer /usr/local/bin im PATH.
WEB_URL="$(pct exec "$CTID" -- /usr/local/bin/dsh-url 2>/dev/null || true)"
# Fallback: der Token-Link steht auch in der Installationsausgabe auf dem Host.
if [[ -z "$WEB_URL" ]]; then
  WEB_URL="$(grep -oE 'https?://[^[:space:]]+\?token=[A-Za-z0-9_-]+' "$HOST_LOG" 2>/dev/null | tail -n1 || true)"
fi

FB_CRED_FILE="/root/${APP}-ct${CTID}.filebrowser"
FB_CRED_NEW=0
if [[ "$INSTALL_FILEBROWSER" == "1" && ! -f "$FB_CRED_FILE" ]]; then
  printf 'FileBrowser: http://%s:%s\nIP: %s\nPort: %s\nLogin: %s / %s\nRoot: %s\n' \
    "$CT_IP" "$FILEBROWSER_PORT" "$CT_IP" "$FILEBROWSER_PORT" \
    "$FILEBROWSER_USER" "$FILEBROWSER_PASSWORD" "$FILEBROWSER_ROOT" \
    > "$FB_CRED_FILE"
  chmod 600 "$FB_CRED_FILE"
  FB_CRED_NEW=1
fi

echo ""
echo -e "${GN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${CL}"
echo -e "$(t "${GN} ${APP_NAME} erfolgreich installiert!${CL}" "${GN} ${APP_NAME} installed successfully!${CL}")"
echo -e "${GN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${CL}"
echo -e " ${YW}Web UI:${CL}      http://${CT_IP}:${PUBLIC_PORT}"
if [[ -n "$WEB_URL" ]]; then
  echo -e "$(t " ${YW}Jetzt öffnen:${CL} ${WEB_URL}" " ${YW}Open now:${CL} ${WEB_URL}")"
else
  echo -e "$(t " ${YW}Jetzt öffnen:${CL} pct exec ${CTID} -- /usr/local/bin/dsh-url" " ${YW}Open now:${CL} pct exec ${CTID} -- /usr/local/bin/dsh-url")"
fi
echo -e "$(t "                  ${BL}URL mit ?token=... öffnen – ohne Token erscheint 'authentication required'.${CL}" "                  ${BL}Open the URL with ?token=... – without a token you will see 'authentication required'.${CL}")"
echo -e "$(t "                  Einmal-Login; danach gilt das Cookie 30 Tage." "                  One-time login; the cookie is valid for 30 days afterwards.")"
echo -e "$(t " ${YW}Neuer Login:${CL} pct exec ${CTID} -- /usr/local/bin/dsh-url" " ${YW}New login:${CL} pct exec ${CTID} -- /usr/local/bin/dsh-url")"
if [[ "$INSTALL_FILEBROWSER" == "1" ]]; then
  echo -e " ${YW}FileBrowser:${CL} http://${CT_IP}:${FILEBROWSER_PORT}"
  echo -e " ${YW}FB-IP:${CL}       ${CT_IP}"
  echo -e " ${YW}FB-Port:${CL}     ${FILEBROWSER_PORT}"
  if [[ "$FB_CRED_NEW" == "1" ]]; then
    echo -e " ${YW}FB-Login:${CL}    ${FILEBROWSER_USER} / ${FILEBROWSER_PASSWORD}"
  else
    echo -e "$(t " ${YW}FB-Login:${CL}    ${FILEBROWSER_USER} / ${FILEBROWSER_PASSWORD}  (Initial-Login, ggf. in FileBrowser geändert)" " ${YW}FB login:${CL}    ${FILEBROWSER_USER} / ${FILEBROWSER_PASSWORD}  (initial login, may have been changed in FileBrowser)")"
  fi
  echo -e "$(t " ${YW}FB-Root:${CL}     ${FILEBROWSER_ROOT} (dsh-Workspace)" " ${YW}FB root:${CL}     ${FILEBROWSER_ROOT} (dsh workspace)")"
  if [[ "$FILEBROWSER_PASSWORD" == "admin" && "$FB_CRED_NEW" == "1" ]]; then
    echo -e "$(t "                  ${RD}Bitte admin/admin ändern – nicht ins Internet stellen.${CL}" "                  ${RD}Please change admin/admin – do not expose to the internet.${CL}")"
  fi
fi
echo -e "$(t " ${YW}Container:${CL}  CTID ${CTID} (autostart aktiv, reboot-sicher)" " ${YW}Container:${CL}  CTID ${CTID} (autostart enabled, reboot-safe)")"
if [[ "$INSTALL_FILEBROWSER" == "1" ]]; then
  echo -e "$(t " ${YW}Services:${CL}   systemctl status ${APP}  ·  systemctl status nginx  ·  systemctl status filebrowser  (im CT)" " ${YW}Services:${CL}   systemctl status ${APP}  ·  systemctl status nginx  ·  systemctl status filebrowser  (inside CT)")"
else
  echo -e "$(t " ${YW}Services:${CL}   systemctl status ${APP}  ·  systemctl status nginx  (im CT)" " ${YW}Services:${CL}   systemctl status ${APP}  ·  systemctl status nginx  (inside CT)")"
fi
echo -e "$(t " ${YW}Logs:${CL}       journalctl -u ${APP} -e (im CT) · ${HOST_LOG} (Host)" " ${YW}Logs:${CL}       journalctl -u ${APP} -e (inside CT) · ${HOST_LOG} (host)")"
if [[ "$UPDATE_MODE" -eq 0 ]]; then
  echo -e "$(t " ${YW}Login-Daten:${CL} /root/${APP}-ct${CTID}.credentials" " ${YW}Login data:${CL} /root/${APP}-ct${CTID}.credentials")"
fi
if [[ "$INSTALL_FILEBROWSER" == "1" && -f "$FB_CRED_FILE" ]]; then
  echo -e " ${YW}FB-Credentials:${CL} ${FB_CRED_FILE}"
fi
echo -e ""
if [[ -n "${DEEPSEEK_API_KEY:-}" ]]; then
  echo -e "$(t " ${YW}API-Key:${CL}     hinterlegt (Settings → Models zeigt ihn als konfiguriert)" " ${YW}API key:${CL}     stored (Settings → Models shows it as configured)")"
else
  echo -e "$(t " ${YW}Falls nötig:${CL}   Web UI → Settings → Models → DeepSeek-API-Key" " ${YW}If needed:${CL}   Web UI → Settings → Models → DeepSeek API key")"
fi
echo -e "$(t " Erste Session: Workspace wählen (z. B. /opt/dsh), dann loslegen." " First session: choose a workspace (e.g. /opt/dsh), then get started.")"
echo -e "$(t " Update = Einzeiler einfach erneut ausführen (idempotent)." " Update = just run the one-liner again (idempotent).")"
echo -e "${GN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${CL}"
