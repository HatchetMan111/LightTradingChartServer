#!/usr/bin/env bash
# =============================================================================
#  📈 Lightweight Charts – Offline-Doku & Beispiele für Proxmox VE (LXC)
#  Upstream: https://github.com/tradingview/lightweight-charts (Apache-2.0)
#
#  Erstellt einen unprivilegierten Debian-LXC und liefert die OFFIZIELLE,
#  fertig gebaute Doku-/Beispiel-Website von TradingView aus dem gh-pages-
#  Branch des Upstream-Repos über nginx aus (Docusaurus-Build: Getting Started,
#  Tutorials, interaktive Chart-Beispiele, API-Referenz, Plugin-Katalog).
#  Kein Node/Build im Container – die statische Site wird nur geklont und
#  atomar nach /var/www/lightweight-charts deployt.
#
#  Architektur im Container:
#    - nginx auf Port 8798 (Default): / → 302 /lightweight-charts/
#      Die Site nutzt baseUrl /lightweight-charts/ (Docusaurus-Build).
#    - /lightweight-charts/ ... statische Site (root /var/www)
#    - Kleines lokales CSS-Overlay (lwc-local.css, per nginx sub_filter
#      eingebunden): overflow-x-Schutz + Inputs ≥ 16px (iOS-Safari-Zoom).
#    - Update = erneuter gh-pages-Clone + atomarer Verzeichnis-Swap.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LightweightCharts-Proxmox/main/install/lightweight-charts.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 210 --port 8798 --ip 192.168.1.50/24 --gateway 192.168.1.1
#
#  Update / Status / Deinstall / Debug:
#    ... " --update  |  ... " --status  |  ... " --uninstall  |  ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="Lightweight Charts"
UPSTREAM_OWNER="tradingview"
UPSTREAM_REPO="lightweight-charts"
UPSTREAM_BRANCH="gh-pages"       # fertig gebaute Docusaurus-Site (offizieller gh-pages-Deploy)
UPSTREAM_URL="https://github.com/tradingview/lightweight-charts"
RELEASE_FALLBACK="v5.4.0"        # Fallback, falls GitHub-Release-API nicht antwortet
RELEASE_VERSION=""               # wird per resolve_release() gesetzt
APP_DIR="/var/www/lightweight-charts"
CT_ID=""                         # leer = nächste freie ID (pvesh nextid)
CT_HOSTNAME="lightweight-charts"
CT_STORAGE=""                    # leer = automatische Wahl (Thin-Pool nur mit Reserve)
CT_ROOTFS=4                      # GB – statische Site (~160 MB) + Debian + nginx
CT_CORES=1                       # vCPU – reine statische Auslieferung
CT_MEMORY=512                    # MB – nginx + statische Dateien
CT_SWAP=512                      # MB
CT_BRIDGE="vmbr0"
CT_IP="dhcp"                     # dhcp oder CIDR, z. B. 192.168.1.50/24
CT_GATEWAY=""                    # nur bei statischer IP nötig
CT_PASSWORD=""                   # leer = automatisch generieren
HTTP_PORT=8798                   # nginx-Einstieg (/ → 302 /lightweight-charts/)
PORT_EXPLICIT=false
UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
FORCE_RECREATE=false
ASSUME_YES=false
TMP_DIR=""
TEMPLATE_VOLID=""
LOG_FILE="/tmp/lightweight-charts-installer-$(date +%Y%m%d-%H%M%S).log"
# Der fertige Einzeiler für Hinweise/Fehlerausgaben – exakt kopierbar (Optionen
# hinter dem schließenden Anführungszeichen; der Installer erkennt sie via $0-Fallback)
# shellcheck disable=SC2016  # Absicht: Literal, das zum Ausgeben gedacht ist
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LightweightCharts-Proxmox/main/install/lightweight-charts.sh)"'

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Vollständiges Log mitschneiden ─────────────────────────────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

dump_ct_diagnostics() {
    local ct_id="$1"
    info "Container-Diagnose (CT $ct_id):"
    pct exec "$ct_id" -- sh -c '
        echo "--- systemctl status nginx ---"
        systemctl status nginx --no-pager -l 2>&1 | tail -n 20
        echo "--- nginx -t ---"
        nginx -t 2>&1 || true
        echo "--- journalctl -u nginx ---"
        journalctl -u nginx -n 25 --no-pager 2>&1 | tail -n 25 || true
        echo "--- Site-Verzeichnis ---"
        ls -la /var/www/lightweight-charts 2>/dev/null | head -n 20 || true
    ' 2>/dev/null | sed 's/^/    /' || true
}

on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 20 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
        dump_ct_diagnostics "$CT_ID"
        info "Container $CT_ID wurde NICHT gelöscht – Inspektion: pct enter $CT_ID"
        info "Aufräumen: pct stop $CT_ID && pct destroy $CT_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Debug-Modus (voller bash -x-Trace) ─────────────────────────────────────
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
ct_exists() {
    # Der Name ist in `pct list` IMMER die letzte Spalte (Lock kann leer sein).
    if pct list 2>/dev/null | awk 'NR>1 {print $NF}' | grep -qx "${1:-}"; then
        return 0
    fi
    return 1
}

find_ct_id_by_hostname() {
    pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" 'NR>1 && $NF==h {print $1; exit}'
}

# Nach Passwort/ID suchen, wenn der CT über eine andere ID gefunden werden muss.
resolve_ct_id() {
    local id="${CT_ID:-}"
    if [[ -n "$id" ]]; then
        pct status "$id" &>/dev/null || die "Container ${id} existiert nicht (CT-ID --id prüfen)."
        printf '%s\n' "$id"
        return 0
    fi
    id=$(find_ct_id_by_hostname || true)
    [[ -n "$id" ]] || die "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden.\n  Installieren:  ${ONE_LINER}\n  Anderer Hostname: --hostname <name>"
    printf '%s\n' "$id"
}

find_free_id() {
    local id="" used=""
    # PVE bevorzugt selbst die nächste freie ID – CT- und VM-Belegung berücksichtigen.
    id=$(pvesh get /cluster/nextid 2>/dev/null | tr -d '"\r\n' | head -c 20 || true)
    if [[ ! "$id" =~ ^[0-9]+$ ]] || (( 10#$id < 100 )); then
        id=100
        used=$(
            {
                pct list 2>/dev/null | awk 'NR>1 {print $1}' || true
                qm list 2>/dev/null | awk 'NR>1 {print $1}' || true
            } | grep -E '^[0-9]+$' || true
        )
        while printf '%s\n' "$used" | grep -qx "$id"; do
            id=$((id + 1))
        done
    fi
    while pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; do
        id=$((id + 1))
    done
    echo "$id"
}

get_ct_ip() {
    local ct_id="$1" ip=""
    ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
    if [[ -z "$ip" && "$CT_IP" != "dhcp" ]]; then
        ip="${CT_IP%%/*}"
    fi
    printf '%s\n' "$ip"
}

detect_ct_port() {
    # Port aus der bestehenden nginx-Konfiguration lesen (Update/Status ohne --port).
    local ct_id="$1" port=""
    port=$(pct exec "$ct_id" -- sed -n \
        's/^[[:space:]]*listen[[:space:]][[:space:]]*\([0-9][0-9]*\).*/\1/p' \
        /etc/nginx/sites-available/lightweight-charts 2>/dev/null | head -n 1 || true)
    if [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 )); then
        printf '%s\n' "$port"
    else
        printf '%s\n' "$HTTP_PORT"
    fi
}

read_ct_version() {
    local ct_id="$1" key="$2"
    pct exec "$ct_id" -- sed -n "s/^${key}=//p" "${APP_DIR}/.lwc-version" 2>/dev/null | head -n 1 || true
}

wait_for_ct_network() {
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ip" ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IP bekommen."
            info "Prüfe: pct exec $id -- ip a und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_dns() {
    # DHCP-DNS im LXC ist erfahrungsgemäß flaky: 3 Erfolge in Folge verlangen.
    local id="$1" ok_count=0 tries=0 host_ns=""
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 12 ]]; then
            break
        fi
        sleep 2
    done
    host_ns=$(awk '/^nameserver[[:space:]]/{print $2}' /etc/resolv.conf 2>/dev/null \
        | grep -v '^127\.' | head -n 1 || true)
    [[ "$host_ns" =~ ^[0-9a-fA-F:.]+$ ]] || host_ns="1.1.1.1"
    warn "DNS im Container defekt – schreibe Fallback-Nameserver (${host_ns}, 1.1.1.1, 8.8.8.8, 9.9.9.9)"
    pct exec "$id" -- bash -c "printf 'nameserver %s\nnameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 9.9.9.9\n' '${host_ns}' > /etc/resolv.conf && chmod 0644 /etc/resolv.conf"
    # PVE schreibt resolv.conf bei Start/Renew neu → dhclient-Hook + pct set --nameserver
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns' || true
    pct set "$id" --nameserver "${host_ns},1.1.1.1,8.8.8.8,9.9.9.9" >/dev/null 2>&1 || true
    ok_count=0
    tries=0
    while true; do
        if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS-Fallback aktiv – Auflösung funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 9 ]]; then
            break
        fi
        sleep 2
    done
    pct exec "$id" -- sh -c 'cat /etc/resolv.conf; echo "---"; getent hosts github.com || echo "getent: github.com NICHT auflösbar"; ip -4 addr show eth0 2>/dev/null || true' >&2 2>/dev/null || true
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback)."
}

ensure_ct_running() {
    local ct_id="$1" state ip=""
    state=$(pct status "$ct_id" 2>/dev/null || echo "unknown")
    state="${state#status: }"
    if [[ "$state" == "running" ]]; then
        return 0
    fi
    warn "Container $ct_id läuft nicht (Status: ${state}) – starte ihn ..."
    pct start "$ct_id" || die "Container $ct_id konnte nicht gestartet werden.\n  Manuell prüfen: pct start $ct_id && pct status $ct_id"
    local i
    for i in $(seq 1 60); do
        ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ip" ]]; then
            ok "Container läuft (IP: $ip)"
            return 0
        fi
        sleep 1
    done
    die "Container $ct_id hat nach 60 s keine IP (Bridge/Netz prüfen: pct exec $ct_id -- ip a)"
}

# ── Storage-Wahl: Thin-Pools zuerst, aber nur mit Reserve ──────────────────
select_storage() {
    if [[ -n "$CT_STORAGE" ]]; then
        if ! pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' \
            | grep -qx "$CT_STORAGE"; then
            die "Storage '$CT_STORAGE' existiert nicht oder unterstützt kein rootdir."
        fi
        warn "Storage '${CT_STORAGE}' explizit vorgegeben – Platz/Reserve selbst geprüft?"
        return 0
    fi

    # pvesm status: Name Type Status Total Used Available %; PVE 9 druckt KiB
    # (Header enthält "KiB"), ältere Versionen Bytes – der Header verrät die Einheit.
    local -a rows=()
    mapfile -t rows < <(pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
        NR==1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
        $3 != "active" { next }
        {
            total = $4
            avail = $(NF-1)
            div = kib ? 1048576 : 1073741824
            printf "%s %s %.1f %.1f\n", $1, $2, total / div, avail / div
        }')

    local thin_pick="" thin_pick_avail="" other_pick="" other_pick_avail=""
    local row name type total_gb avail_gb reserve_gb fits
    for row in "${rows[@]}"; do
        read -r name type total_gb avail_gb <<< "$row"
        case "$type" in
            lvmthin|zfspool|btrfs)
                # Thin-Pool nur wählen, wenn nach der Disk mind. 25 % (min. 5 GB) frei bleiben.
                reserve_gb=$(LC_ALL=C awk -v t="$total_gb" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
                fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$CT_ROOTFS" -v r="$reserve_gb" \
                    'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
                if ((fits)); then
                    [[ -z "$thin_pick" ]] && { thin_pick="$name"; thin_pick_avail="$avail_gb"; }
                fi
                ;;
            dir|lvm)
                fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$CT_ROOTFS" 'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
                if ((fits)); then
                    [[ -z "$other_pick" ]] && { other_pick="$name"; other_pick_avail="$avail_gb"; }
                fi
                ;;
        esac
    done

    if [[ -n "$thin_pick" ]]; then
        CT_STORAGE="$thin_pick"
        info "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool, ${thin_pick_avail} GB frei)"
    elif [[ -n "$other_pick" ]]; then
        CT_STORAGE="$other_pick"
        info "Storage automatisch gewählt: ${CT_STORAGE} (${other_pick_avail} GB frei)"
        info "Hinweis: Thin-Pool hatte nicht genug Platz/Reserve – daher ${CT_STORAGE}."
    else
        err "Kein Storage hat genug freien Platz für ${CT_ROOTFS} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve)."
        info "pvesm status prüfen, aufräumen, kleinere Disk wählen oder --storage explizit setzen."
        exit 1
    fi
}

# ── Template (arch-bewusst) ────────────────────────────────────────────────
select_template() {
    header "🧱 Container-Template"
    local host_arch=""
    host_arch=$(uname -m 2>/dev/null || true)
    case "$host_arch" in
        x86_64|amd64)   host_arch="amd64" ;;
        aarch64|arm64)  host_arch="arm64" ;;
        *) die "Nicht unterstützte Host-Architektur: '${host_arch}' (amd64/arm64 erwartet)" ;;
    esac
    info "Host-Architektur: ${host_arch}"
    local template=""
    template=$(pveam list local 2>/dev/null | awk '{print $1}' \
        | grep -oE "debian-1[23]-standard[^ ]*_${host_arch}\.tar\.zst" \
        | sort -rV | head -n 1 || true)
    if [[ -z "$template" ]]; then
        info "Kein Debian-12/13-${host_arch}-Template vorhanden – lade es herunter ..."
        pveam update >/dev/null 2>&1 || true
        template=$(pveam available --section system 2>/dev/null \
            | grep -oE "debian-1[23]-standard[^ ]*_${host_arch}\.tar\.zst" \
            | sort -rV | head -n 1 || true)
        if [[ -z "$template" ]]; then
            die "Kein debian-12/13-standard_${host_arch}-Template gefunden (pveam available leer?)."
        fi
        pveam download local "$template"
    fi
    TEMPLATE_VOLID="local:vztmpl/${template}"
    ok "Template: $template (arch ${host_arch})"
}

# ── Release-Version von der offiziellen Upstream-Quelle ─────────────────────
resolve_release() {
    local tag=""
    tag=$(curl -fsSL --max-time 20 \
        "https://api.github.com/repos/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases/latest" 2>/dev/null \
        | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 || true)
    if [[ ! "$tag" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; then
        tag="$RELEASE_FALLBACK"
        warn "Release-Abfrage fehlgeschlagen – nutze gepinnten Fallback ${tag}"
    else
        ok "Aktuelle Upstream-Release: ${tag}"
    fi
    RELEASE_VERSION="$tag"
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): `bash -c "$(wget -qLO - URL)" --id 5` belegt das ERSTE
    # Argument nach dem Script-String mit $0, nicht $1 – die Option würde
    # still geschluckt. Fallback: startet $0 mit "-", ist es eine Option.
    local args=("$@")
    if [[ "$0" == -* && "$0" != "--" ]]; then
        args=("$0" "$@")
    fi
    local i=0
    while [[ $i -lt ${#args[@]} ]]; do
        case "${args[$i]}" in
            --)                i=$((i+1)) ;;
            --id)              CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)        CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)         CT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs)          CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)           CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)          CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)            CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)          CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)              CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)         CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)        CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)            HTTP_PORT="${args[$((i+1))]:-}"; PORT_EXPLICIT=true; i=$((i+2)) ;;
            --non-interactive) i=$((i+1)) ;;   # Skript ist ohnehin non-interaktiv
            --force)           FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)          ASSUME_YES=true; i=$((i+1)) ;;
            --update)          UPDATE=true; i=$((i+1)) ;;
            --uninstall)       UNINSTALL=true; i=$((i+1)) ;;
            --status)          STATUS_CHECK=true; i=$((i+1)) ;;
            --debug)           set -x; i=$((i+1)) ;;
            --help|-h)         print_help; exit 0 ;;
            *) die "Unbekannte Option: ${args[$i]}  (--help zeigt alle Optionen)" ;;
        esac
    done
    # Werte validieren, bevor sie in pct create / nginx-Konfiguration landen.
    if ! [[ "$HTTP_PORT" =~ ^[0-9]+$ ]] || (( 10#$HTTP_PORT < 1 || 10#$HTTP_PORT > 65535 )); then
        die "Ungültiger Port: '$HTTP_PORT' (1–65535 erwartet, z. B. --port 8798)"
    fi
    if [[ -n "$CT_ID" ]]; then
        if ! [[ "$CT_ID" =~ ^[0-9]+$ ]] || (( 10#$CT_ID < 100 || 10#$CT_ID > 999999999 )); then
            die "Ungültige Container-ID: '$CT_ID' (numerisch, 100–999999999 erwartet)"
        fi
    fi
    if ! [[ "$CT_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
        die "Ungültiger --hostname: '$CT_HOSTNAME' (nur a–z, 0–9, Bindestrich; max. 63 Zeichen)"
    fi
    local pair var val
    for pair in "CT_ROOTFS:--rootfs" "CT_CORES:--cores" "CT_MEMORY:--memory" "CT_SWAP:--swap"; do
        var="${pair%%:*}"
        val="${!var}"
        if ! [[ "$val" =~ ^[0-9]+$ ]] || (( 10#$val < 1 )); then
            die "Ungültiger Wert für ${pair##*:}: '${val}' (positive Zahl erwartet)"
        fi
    done
    if [[ "$CT_IP" != "dhcp" ]] && ! [[ "$CT_IP" =~ ^[0-9.]+/[0-9]{1,2}$ ]]; then
        die "Ungültige --ip: '$CT_IP' (erwartet 'dhcp' oder CIDR wie 192.168.1.50/24)"
    fi
    if [[ -n "$CT_GATEWAY" ]] && ! [[ "$CT_GATEWAY" =~ ^[0-9.]+$ ]]; then
        die "Ungültiges --gateway: '$CT_GATEWAY' (IPv4-Adresse erwartet)"
    fi
    if ! [[ "$CT_BRIDGE" =~ ^[A-Za-z0-9._-]+$ ]]; then
        die "Ungültige --bridge: '$CT_BRIDGE'"
    fi
    if [[ "$CT_PASSWORD" == *$'\n'* ]]; then
        die "--password darf keine Zeilenumbrüche enthalten."
    fi
}

print_help() {
    cat <<EOF
📈 ${APP_NAME} – Proxmox-Installer (Offline-Doku & Beispiele, tradingview/lightweight-charts)

Installation:   ${ONE_LINER}

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 210):
  --id ID            Container-ID (Default: pvesh nextid, CT- und VM-IDs beachtet)
  --hostname NAME    Container-Hostname (Default: lightweight-charts)
  --storage NAME     Storage für rootfs (Default: automatisch – Thin-Pool nur mit
                     25 %/min. 5 GB Reserve, sonst dir/lvm mit genug Platz)
  --rootfs GB        Disk-Größe (Default: 4)
  --cores N          vCPUs (Default: 1)
  --memory MB        RAM (Default: 512)
  --swap MB          Swap (Default: 512)
  --bridge BR        Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR          Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW       Gateway für statische IP
  --password PW      Root-Passwort (Default: automatisch generiert)
  --port PORT        nginx-Port (Default: 8798; / → 302 /lightweight-charts/)
  --non-interactive  Keine Rückfragen (Skript läuft ohnehin ohne Prompts)
  --force            Vorhandenen Container mit gleichem Hostname löschen und neu anlegen
  --yes / -y         Rückfragen überspringen (nur --uninstall)
  --update           Site im bestehenden Container aktualisieren (gh-pages neu klonen)
  --uninstall        Container stoppen und löschen (ALLE Daten im CT gehen verloren)
  --status           Status anzeigen
  --debug            Vollständiges bash -x-Trace

Inhalt: offizielle Docusaurus-Site (Docs, Tutorials, Beispiele, API-Referenz,
Plugin-Katalog) aus dem gh-pages-Branch von ${UPSTREAM_URL}; nginx liefert sie
unter /lightweight-charts/ aus. Kein Node/Build im Container.
EOF
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# ACHTUNG: QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST-Script expandiert.
# Alle Werte kommen als Umgebungsvariablen via `pct exec -- env …` in den Container.
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# Lightweight Charts In-Container-Setup (idempotent – safe für Update & Re-Run)
# Variablen via env: APP_DIR, LWC_PORT, LWC_REPO_URL, LWC_REPO_BRANCH,
#                    LWC_RELEASE_VERSION
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C   # verhindert perl/locale-Warnungen im frischen Debian-CT

err(){ echo "✘ $1" >&2; }
ok(){ echo "✔ $1"; }
warn(){ echo "⚠ $1"; }
die(){ err "$1"; exit 1; }

APP_DIR="${APP_DIR:-/var/www/lightweight-charts}"
PORT="${LWC_PORT:-8798}"
REPO_URL="${LWC_REPO_URL:-https://github.com/tradingview/lightweight-charts.git}"
REPO_BRANCH="${LWC_REPO_BRANCH:-gh-pages}"
RELEASE="${LWC_RELEASE_VERSION:-unbekannt}"
VHOST="/etc/nginx/sites-available/lightweight-charts"

echo ">>> In-Container-Setup (Port ${PORT}, Branch ${REPO_BRANCH}, Release ${RELEASE}) ..."

# resolv.conf LESBAR für alle halten (apt-Sandbox-Benutzer _apt braucht das).
chmod 0644 /etc/resolv.conf 2>/dev/null || true

echo ">>> Abhängigkeiten prüfen/installieren (ca-certificates, git, nginx, curl) ..."
if ! command -v git >/dev/null 2>&1 || ! command -v nginx >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
    mkdir -p /etc/apt/apt.conf.d
    printf 'APT::Sandbox::User "root";\n' > /etc/apt/apt.conf.d/99-lwc-sandbox-root
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends ca-certificates git nginx curl >/dev/null
fi
command -v git   >/dev/null 2>&1 || die "git fehlt nach apt-Installation"
command -v nginx >/dev/null 2>&1 || die "nginx fehlt nach apt-Installation"
command -v curl  >/dev/null 2>&1 || die "curl fehlt nach apt-Installation"
ok "Abhängigkeiten vorhanden (git: $(git --version 2>/dev/null | head -1), nginx: $(nginx -v 2>&1))"

echo ">>> Lade offizielle Doku-/Beispiel-Website (${REPO_URL}, Branch ${REPO_BRANCH}, flach) ..."
STAGE="/tmp/lwc-stage.$$"
rm -rf "$STAGE"
CLONED=0
for try in 1 2 3; do
    if GIT_TERMINAL_PROMPT=0 git clone --depth 1 --single-branch --branch "$REPO_BRANCH" \
            "$REPO_URL" "$STAGE" >/dev/null 2>&1; then
        CLONED=1
        break
    fi
    warn "git clone fehlgeschlagen (Versuch ${try}/3) – neuer Versuch in 5 s"
    rm -rf "$STAGE"
    sleep 5
done
if [[ "$CLONED" -ne 1 ]]; then
    die "git clone von ${REPO_URL} (Branch ${REPO_BRANCH}) schlug 3x fehl.
  Diagnose: git ls-remote ${REPO_URL} ${REPO_BRANCH} && curl -I https://github.com"
fi
[[ -f "$STAGE/index.html" ]] || die "index.html fehlt im gh-pages-Clone – unerwarteter Build"
[[ -f "$STAGE/docs.html" ]] || die "docs.html fehlt im gh-pages-Clone – unerwarteter Build"
[[ -d "$STAGE/assets" ]] || die "assets/ fehlt im gh-pages-Clone – unerwarteter Build"
SITE_COMMIT=$(git -C "$STAGE" rev-parse HEAD 2>/dev/null || true)
[[ "$SITE_COMMIT" =~ ^[0-9a-f]{7,40}$ ]] || die "Site-Commit nicht lesbar (git rev-parse HEAD)"
SITE_MB=$(du -sm "$STAGE" | cut -f1)
if (( SITE_MB < 20 )); then
    die "Site-Clone unerwartet klein (${SITE_MB} MB) – abgebrochen (Branch/Build prüfen)."
fi
ok "Site geladen: Commit ${SITE_COMMIT} (${SITE_MB} MB)"

# Git-Metadaten entfernen – sie gehören nicht ins Web-Root und werden nicht gebraucht.
rm -rf "$STAGE/.git"

# Lokales CSS-Overlay: mobile Härtung (ohne Upstream-Dateien zu ändern).
cat > "$STAGE/lwc-local.css" <<'CSSEOF'
/* Lokales Overlay (Proxmox-Installer): iOS-Zoom & horizontales Wischen verhindern */
html, body { overflow-x: clip !important; overscroll-behavior-x: none !important; }
input, select, textarea { font-size: 16px !important; }
.markdown pre,
.markdown .tableContainer,
.theme-doc-markdown table { overscroll-behavior-x: contain; }
/* Docusaurus-Action-Leiste: Tooltip-Pseudoelemente blähen die Scrollbreite auf Mobile auf */
@media (max-width: 768px) {
  [class*="actions_"] { overflow: hidden; max-width: 100%; }
}
CSSEOF

# Version/Deploy-Metadaten (nicht über HTTP erreichbar, weil Dotfile-Deny).
printf 'site_commit=%s\nlibrary_version=%s\nbranch=%s\ndeployed_at=%s\n' \
    "$SITE_COMMIT" "$RELEASE" "$REPO_BRANCH" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    > "$STAGE/.lwc-version"

echo ">>> Deploye Site atomar nach ${APP_DIR} (Swap) ..."
mkdir -p "$(dirname "$APP_DIR")"
BAK="${APP_DIR}.bak.$$"
if [[ -d "$APP_DIR" ]]; then
    mv "$APP_DIR" "$BAK"
fi
mv "$STAGE" "$APP_DIR"
rm -rf "$BAK"
chmod -R u+rwX,go+rX "$APP_DIR"
ok "Site deployed: ${APP_DIR} (${SITE_MB} MB, Commit ${SITE_COMMIT})"

echo ">>> nginx-vHost schreiben (Port ${PORT}) ..."
mkdir -p "$(dirname "$VHOST")" /etc/nginx/sites-enabled
cat > "$VHOST" <<'NGINXEOF'
# Lightweight Charts – Offline-Doku & Beispiele
# Statische, offizielle Docusaurus-Site (tradingview/lightweight-charts, Branch gh-pages).
# __LWC_PORT__ wird vom Installer ersetzt.
server {
    listen __LWC_PORT__ default_server;
    listen [::]:__LWC_PORT__ default_server;
    server_name _;
    server_tokens off;

    root /var/www;
    index index.html;

    gzip on;
    gzip_comp_level 5;
    gzip_min_length 256;
    gzip_proxied any;
    gzip_vary on;
    gzip_types
        application/javascript
        application/json
        application/xml
        image/svg+xml
        text/css
        text/plain
        text/markdown;

    include /etc/nginx/mime.types;

    # Einstieg: / → 302 /lightweight-charts/
    location = / {
        return 302 /lightweight-charts/;
    }
    location = /lightweight-charts {
        return 301 /lightweight-charts/;
    }

    location /lightweight-charts/ {
        # trailingSlash: false → Docusaurus schreibt route.html neben route/.
        try_files $uri $uri/index.html $uri.html =404;

        # Mobile-Overlay einbinden (Inputs ≥ 16px, overflow-x-Schutz).
        sub_filter_once on;
        sub_filter '</head>' '<link rel="stylesheet" href="/lightweight-charts/lwc-local.css"></head>';

        add_header Cache-Control "no-cache";
        add_header X-Content-Type-Options "nosniff" always;
    }

    # Hash-Assets unveränderlich cachen (Dateinamen enthalten Content-Hashes).
    location /lightweight-charts/assets/ {
        try_files $uri =404;
        add_header Cache-Control "public, max-age=31536000, immutable";
        add_header X-Content-Type-Options "nosniff" always;
    }

    # Dotfiles (.lwc-version, .nojekyll, entferntes .git) niemals ausliefern.
    location ~ /\. {
        deny all;
    }

    # Markdown-Exporte ("View as Markdown") direkt als Text anzeigen.
    location ~* ^/lightweight-charts/.*\.md$ {
        types { }
        default_type "text/markdown; charset=utf-8";
        add_header Cache-Control "no-cache";
    }
}
NGINXEOF
sed -i "s/__LWC_PORT__/${PORT}/g" "$VHOST"

# Default-Site aushängen (belegt sonst Port 80 und ist Rauschen)
if [[ -L /etc/nginx/sites-enabled/default ]]; then
    rm -f /etc/nginx/sites-enabled/default
fi
mkdir -p /etc/nginx/sites-enabled
ln -sf "$VHOST" /etc/nginx/sites-enabled/lightweight-charts
nginx -t || die "nginx-Konfiguration ungültig (nginx -t)"
ok "nginx-vHost aktiv (Port ${PORT})"

echo ">>> systemd-Drop-in für nginx (Restart=on-failure, network-online) ..."
mkdir -p /etc/systemd/system/nginx.service.d
cat > /etc/systemd/system/nginx.service.d/lightweight-charts.conf <<'DROPINEOF'
[Unit]
Wants=network-online.target
After=network-online.target

[Service]
Restart=on-failure
RestartSec=3
DROPINEOF
systemctl daemon-reload
systemctl enable nginx >/dev/null 2>&1 || true
systemctl restart nginx

echo ">>> Warte auf nginx (systemctl is-active) ..."
ACTIVE=0
for _ in $(seq 1 30); do
    if systemctl is-active --quiet nginx; then
        ACTIVE=1
        break
    fi
    sleep 1
done
if [[ "$ACTIVE" -ne 1 ]]; then
    err "nginx ist nach dem Start nicht aktiv."
    systemctl status nginx --no-pager -l 2>&1 | tail -n 20 >&2 || true
    journalctl -u nginx -n 25 --no-pager 2>&1 | tail -n 25 >&2 || true
    exit 1
fi
ok "nginx aktiv"

echo ">>> Verifiziere Site im Container (localhost:${PORT}) ..."
wait_http() {
    local url="$1" want="$2" code="000"
    for _ in $(seq 1 30); do
        code=$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' "$url" || true)
        [[ "$code" == "$want" ]] && return 0
        sleep 1
    done
    return 1
}
wait_http "http://127.0.0.1:${PORT}/lightweight-charts/" "200" || die "Site antwortet nicht mit HTTP 200 (http://127.0.0.1:${PORT}/lightweight-charts/)"
BODY=$(curl -fsS --max-time 5 "http://127.0.0.1:${PORT}/lightweight-charts/" 2>/dev/null || true)
case "$BODY" in
    *"Lightweight Charts"*) ok "Startseite enthält 'Lightweight Charts'" ;;
    *) die "Startseite enthält nicht den erwarteten Titel (Site-Deploy prüfen: ls -la ${APP_DIR})" ;;
esac
case "$BODY" in
    *"lwc-local.css"*) ok "Mobile-Overlay ist in die HTML-Seiten eingebunden (sub_filter)" ;;
    *) die "lwc-local.css wurde nicht in die Startseite injiziert (nginx sub_filter prüfen)" ;;
esac
CSS=$(curl -fsS --max-time 5 "http://127.0.0.1:${PORT}/lightweight-charts/lwc-local.css" 2>/dev/null || true)
case "$CSS" in
    *"overflow-x"*) ok "Overlay-CSS wird ausgeliefert" ;;
    *) die "Overlay-CSS lwc-local.css wird nicht korrekt ausgeliefert" ;;
esac
RCODE=$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' "http://127.0.0.1:${PORT}/" || true)
if [[ "$RCODE" =~ ^30[12378]$ ]]; then
    ok "Startseite / leitet auf /lightweight-charts/ weiter (HTTP ${RCODE})"
else
    die "Startseite / liefert keinen Redirect auf /lightweight-charts/ (HTTP ${RCODE:-keiner})"
fi
DCODE=$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' "http://127.0.0.1:${PORT}/lightweight-charts/docs" || true)
[[ "$DCODE" == "200" ]] || die "Docs-Seite antwortet nicht mit HTTP 200 (HTTP ${DCODE:-keiner})"
ok "Docs-Seite antwortet (HTTP 200)"

echo ">>> Setup abgeschlossen."
INNEREOF
}

run_inner_setup() {
    local ct_id="$1"
    header "⚙️  Installiere Doku-Site im Container $ct_id"
    write_inner_script
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/lwc-setup.sh
    # Variablen via env in den Container (kein Expansion-Heredoc → keine Escaping-Gruben).
    pct exec "$ct_id" -- env \
        APP_DIR="$APP_DIR" \
        LWC_PORT="$HTTP_PORT" \
        LWC_REPO_URL="https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}.git" \
        LWC_REPO_BRANCH="$UPSTREAM_BRANCH" \
        LWC_RELEASE_VERSION="$RELEASE_VERSION" \
        bash -c 'set -o pipefail; bash /root/lwc-setup.sh 2>&1 | tee /var/log/lightweight-charts-setup.log'
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ct_id="$1" tries=0 code="" rcode="" dcode="" body="" ip=""

    header "✅ Verifikation"

    while true; do
        if pct exec "$ct_id" -- systemctl is-active --quiet nginx 2>/dev/null; then
            ok "Service nginx läuft (systemctl is-active)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            err "Service nginx läuft nicht."
            pct exec "$ct_id" -- systemctl status nginx --no-pager -l 2>&1 | tail -n 25 >&2 || true
            pct exec "$ct_id" -- journalctl -u nginx -n 50 --no-pager 2>&1 | tail -n 50 >&2 || true
            die "Installation unvollständig – nginx startet nicht."
        fi
        sleep 1
    done

    ip=$(get_ct_ip "$ct_id")
    [[ -n "$ip" ]] || die "Container-IP nicht ermittelbar."

    # Startseite / → Redirect auf /lightweight-charts/
    rcode=$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' "http://${ip}:${HTTP_PORT}/" || true)
    if [[ "$rcode" =~ ^30[12378]$ ]]; then
        ok "Startseite / leitet weiter (HTTP ${rcode} → /lightweight-charts/)"
    else
        dump_ct_diagnostics "$ct_id"
        die "Startseite liefert keinen Redirect (HTTP ${rcode:-keiner}).\n  Debug: pct exec $ct_id -- nginx -t && pct exec $ct_id -- systemctl status nginx"
    fi

    # Site erreichbar vom Proxmox-Host
    code=$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' "http://${ip}:${HTTP_PORT}/lightweight-charts/" || true)
    if [[ "$code" == "200" ]]; then
        ok "Doku-Site erreichbar: http://${ip}:${HTTP_PORT}/lightweight-charts/ (HTTP 200)"
    else
        dump_ct_diagnostics "$ct_id"
        die "Doku-Site antwortet nicht mit HTTP 200 (HTTP ${code:-keiner} auf Port ${HTTP_PORT})."
    fi
    body=$(curl -fsS --max-time 5 "http://${ip}:${HTTP_PORT}/lightweight-charts/" 2>/dev/null || true)
    case "$body" in
        *"Lightweight Charts"*) ok "Seitentitel 'Lightweight Charts' gefunden" ;;
        *)
            dump_ct_diagnostics "$ct_id"
            die "Startseite enthält nicht den erwarteten Titel – Deploy/nginx prüfen."
            ;;
    esac
    case "$body" in
        *"lwc-local.css"*) ok "Mobile-Overlay eingebunden (sub_filter aktiv)" ;;
        *)
            dump_ct_diagnostics "$ct_id"
            die "Mobile-Overlay lwc-local.css fehlt im HTML – sub_filter prüfen."
            ;;
    esac
    dcode=$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' "http://${ip}:${HTTP_PORT}/lightweight-charts/docs" || true)
    if [[ "$dcode" == "200" ]]; then
        ok "Docs-Seite erreichbar (HTTP 200)"
    else
        dump_ct_diagnostics "$ct_id"
        die "Docs-Seite antwortet nicht mit HTTP 200 (HTTP ${dcode:-keiner})."
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    local mode="${1:-install}"
    local ct_ip="" commit="" libver=""
    ct_ip=$(get_ct_ip "$CT_ID")
    [[ -n "$ct_ip" ]] || ct_ip="<IP-ADRESSE>"
    commit=$(read_ct_version "$CT_ID" site_commit)
    libver=$(read_ct_version "$CT_ID" library_version)

    header "📈 Lightweight Charts ist bereit!"
    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🌐 Einstieg:    http://${ct_ip}:${HTTP_PORT}/  → 302 /lightweight-charts/${NC}"
    echo -e "  ${GREEN}  📚 Doku:        http://${ct_ip}:${HTTP_PORT}/lightweight-charts/docs${NC}"
    echo -e "  ${GREEN}  📊 Beispiele:   http://${ct_ip}:${HTTP_PORT}/lightweight-charts/examples${NC}"
    echo -e "  ${GREEN}  🎓 Tutorials:   http://${ct_ip}:${HTTP_PORT}/lightweight-charts/tutorials${NC}"
    echo -e "  ${GREEN}  🔌 Plugins:     http://${ct_ip}:${HTTP_PORT}/lightweight-charts/plugins${NC}"
    echo -e "  ${GREEN}  🐚 Terminal:    pct enter ${CT_ID}${NC}"
    echo -e "  ${GREEN}  🏷️  Site:        Branch ${UPSTREAM_BRANCH}, Commit ${commit:-unbekannt} (Library ${libver:-${RELEASE_VERSION:-unbekannt}})${NC}"
    if [[ "$mode" == "install" ]]; then
        echo -e "  ${GREEN}  📦 Container:   CT ${CT_ID} (${CT_HOSTNAME}) – ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB Disk (${CT_STORAGE})${NC}"
        if [[ -n "$CT_PASSWORD" ]]; then
            echo -e "  ${GREEN}  🔐 Root-PW:     ${CT_PASSWORD}${NC}"
        fi
    else
        echo -e "  ${GREEN}  📦 Container:   CT ${CT_ID} (${CT_HOSTNAME})${NC}"
    fi
    echo -e "  ${GREEN}  🔧 Installer:   v${INSTALLER_VERSION} (upstream ${UPSTREAM_OWNER}/${UPSTREAM_REPO})${NC}"
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status"
    echo "  Update:    ${ONE_LINER} --update"
    echo "  Deinstall: ${ONE_LINER} --uninstall"
    echo "  Site-Logs: pct exec ${CT_ID} -- tail -n 50 /var/log/lightweight-charts-setup.log"
    echo ""
    warn "Statische Offline-Site ohne Login – nur im LAN/VPN erreichbar lassen (Firewall/Reverse-Proxy davor)."
    warn "Die Upstream-Doku nutzt Web-Schriften (fonts.cdnfonts.com) und die Algolia-Suche – beides braucht Internet; Doku, Tutorials und interaktive Chart-Beispiele funktionieren lokal."
    warn "Ein --update ersetzt die Site komplett durch den aktuellen gh-pages-Build (keine Nutzerdaten im CT)."
    if [[ "$CT_IP" == "dhcp" && "$mode" == "install" ]]; then
        warn "CT hat DHCP – bei IP-Wechsel URL neu ablesen; DHCP-Reservierung im Router empfohlen (oder --ip)."
    fi
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "📈 Installiere Lightweight Charts (LXC)"
    info "Installer-Version: v${INSTALLER_VERSION}"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    # Bereits vorhanden?
    local existing
    existing=$(find_ct_id_by_hostname || true)
    if [[ -n "$existing" ]]; then
        if $FORCE_RECREATE; then
            warn "Container $existing ($CT_HOSTNAME) existiert – --force: lösche und lege neu an."
            pct stop "$existing" || true
            pct destroy "$existing" --purge
        else
            die "Container $existing mit Hostname '$CT_HOSTNAME' existiert bereits.\n  Update:  ${ONE_LINER} --update\n  Neu aufsetzen:  ${ONE_LINER} --force"
        fi
    fi

    select_storage
    select_template

    if [[ -z "$CT_ID" ]]; then
        CT_ID=$(find_free_id)
        info "Nächste freie CT-ID: $CT_ID"
    fi
    if pct status "$CT_ID" >/dev/null 2>&1 || qm status "$CT_ID" >/dev/null 2>&1; then
        die "ID $CT_ID ist bereits belegt (CT oder VM).\n  Andere ID wählen: --id <frei>"
    fi
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD=$(openssl rand -base64 12 2>/dev/null || true)
        if [[ -z "$CT_PASSWORD" ]]; then
            CT_PASSWORD="lwc-$(date +%s)"
        fi
    fi

    header "🚀 Erzeuge Container $CT_ID ($CT_HOSTNAME)"
    local net0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP}"
    if [[ "$CT_IP" != "dhcp" && -n "$CT_GATEWAY" ]]; then
        net0+=",gw=${CT_GATEWAY}"
    fi
    pct create "$CT_ID" "$TEMPLATE_VOLID" \
        --hostname "$CT_HOSTNAME" \
        --cores "$CT_CORES" \
        --memory "$CT_MEMORY" \
        --swap "$CT_SWAP" \
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}" \
        --net0 "$net0" \
        --unprivileged 1 \
        --features nesting=1,keyctl=1 \
        --onboot 1 \
        --start 1 \
        --password "$CT_PASSWORD" \
        --description "${APP_NAME} – ${UPSTREAM_URL}"

    # STARTVERIFIKATION: pct create --start 1 meldet gescheiterten Spawn NICHT über
    # den Exit-Code (sync_wait-Fehler nur auf stderr) – Status aktiv verifizieren.
    local start_ok="" i
    for i in $(seq 1 15); do
        if [[ "$(pct status "$CT_ID" 2>/dev/null | awk '{print $2}')" == "running" ]]; then
            start_ok=1
            break
        fi
        sleep 1
    done
    if [[ -z "$start_ok" ]]; then
        die "Container $CT_ID startet nicht (pct create --start lief trotzdem Exit 0).\n\n  Häufigste Ursache: Template-Architektur passt nicht zum Host.\n  Prüfe: pct config $CT_ID | grep arch && uname -m\n  Aufräumen: pct destroy $CT_ID --purge\n  Neu: ${ONE_LINER} --force"
    fi
    ok "Container $CT_ID erstellt und gestartet"

    wait_for_ct_network "$CT_ID"
    verify_ct_dns "$CT_ID"

    resolve_release
    info "Ziel: gh-pages-Build (${UPSTREAM_BRANCH}) – Library ${RELEASE_VERSION}"

    run_inner_setup "$CT_ID"
    verify_installation "$CT_ID"
    print_summary install
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Update Lightweight Charts (Doku-Site)"

    local ct_id
    ct_id=$(resolve_ct_id)
    CT_ID="$ct_id"
    ensure_ct_running "$ct_id"
    verify_ct_dns "$ct_id"

    # Bestehenden Port erhalten, falls --port nicht explizit angegeben wurde.
    if ! $PORT_EXPLICIT; then
        HTTP_PORT=$(detect_ct_port "$ct_id")
        info "Bestehender nginx-Port übernommen: ${HTTP_PORT}"
    fi

    resolve_release
    info "Ziel: gh-pages-Build (${UPSTREAM_BRANCH}) – Library ${RELEASE_VERSION}"

    run_inner_setup "$ct_id"
    verify_installation "$ct_id"

    ok "Update abgeschlossen – Site durch aktuellen gh-pages-Build ersetzt (nginx-Konfiguration neu geschrieben)."
    print_summary update
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    header "📊 Status Lightweight Charts"
    info "Installer-Version: v${INSTALLER_VERSION}"

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" && -n "${CT_ID:-}" ]]; then
        ct_id="$CT_ID"
    fi
    if [[ -z "$ct_id" ]] || ! pct status "$ct_id" &>/dev/null; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    CT_ID="$ct_id"

    pct list 2>/dev/null | awk -v id="$ct_id" 'NR>1 && $1==id {print "Container:  " $1 " (" $2 ") – " $NF}'

    local state
    state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" != "running" ]]; then
        warn "Container $ct_id ist nicht gestartet (${state:-unbekannt}) – Service/HTTP ohne Start nicht prüfbar."
        info "Starten:    pct start $ct_id"
        return 0
    fi

    local ip port
    ip=$(get_ct_ip "$ct_id")
    port=$(detect_ct_port "$ct_id")
    info "IP:         ${ip:-unbekannt}"
    info "Port:       ${port}"

    if pct exec "$ct_id" -- systemctl is-active --quiet nginx 2>/dev/null; then
        ok "Service:    nginx läuft (systemctl is-active)"
    else
        err "Service:    nginx läuft NICHT"
        info "Logs:       pct exec $ct_id -- journalctl -u nginx -e"
    fi

    local commit libver rcode code dcode
    commit=$(read_ct_version "$ct_id" site_commit)
    libver=$(read_ct_version "$ct_id" library_version)
    info "Site:       Branch ${UPSTREAM_BRANCH}, Commit ${commit:-unbekannt} (Library ${libver:-unbekannt})"

    if [[ -n "$ip" ]]; then
        rcode=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ip}:${port}/" || true)
        if [[ "$rcode" =~ ^30[12378]$ ]]; then
            ok "Einstieg:   http://${ip}:${port}/ → Redirect /lightweight-charts/ (HTTP ${rcode})"
        else
            warn "Einstieg:   HTTP-Code ${rcode:-unbekannt} von http://${ip}:${port}/"
        fi
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ip}:${port}/lightweight-charts/" || true)
        if [[ "$code" == "200" ]]; then
            ok "Doku-Site:  http://${ip}:${port}/lightweight-charts/ (HTTP 200)"
        else
            warn "Doku-Site:  HTTP-Code ${code:-unbekannt} von http://${ip}:${port}/lightweight-charts/"
        fi
        dcode=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ip}:${port}/lightweight-charts/docs" || true)
        if [[ "$dcode" == "200" ]]; then
            ok "Docs:       http://${ip}:${port}/lightweight-charts/docs (HTTP 200)"
        else
            warn "Docs:       HTTP-Code ${dcode:-unbekannt}"
        fi
    else
        warn "Container hat keine IP (läuft er?)."
    fi
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere Lightweight Charts"

    local ct_id
    ct_id=$(resolve_ct_id)
    CT_ID="$ct_id"

    # Sicherheitsnetz: nur unseren CT löschen (Hostname muss passen).
    if ! pct config "$ct_id" 2>/dev/null | grep -q "hostname: ${CT_HOSTNAME}"; then
        die "CT $ct_id trägt nicht den Hostnamen '${CT_HOSTNAME}' – NICHT löschen (Sicherheitsnetz)."
    fi

    warn "Container $ct_id ($CT_HOSTNAME) wird GESTOPPT und GELÖSCHT."
    warn "ALLE Daten im CT gehen verloren (Site, nginx-Konfiguration, Root-Passwort)."
    if ! $ASSUME_YES; then
        local answer=""
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        if [[ "$answer" != "ja" ]]; then
            info "Abgebrochen – nichts gelöscht."
            return 0
        fi
    fi
    pct stop "$ct_id" || true
    pct destroy "$ct_id" --purge
    ok "Container $ct_id entfernt."
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"

TMP_DIR=$(mktemp -d)

if $UNINSTALL; then
    do_uninstall
elif $UPDATE; then
    do_update
elif $STATUS_CHECK; then
    do_status
else
    do_install
fi
