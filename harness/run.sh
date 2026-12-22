#!/usr/bin/env bash
# =============================================================================
#  📈 LightweightCharts-Proxmox – Mock-Harness
#  Testet install/lightweight-charts.sh End-to-End gegen gemockte Proxmox-/
#  Container-Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/pveam/pvesm/pvesh/qm/curl/systemctl/nginx/git/apt-get/getent als
#     Mocks (Fakebin), Inner-Script läuft ECHT (Pfade auf Mock-Root umgeschrieben)
#  Usage: bash harness/run.sh     (Exit 0 = alle Cases grün)
# =============================================================================
set -u
SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/install/lightweight-charts.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }

MK=$(mktemp -d /tmp/lwc-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
trap 'if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi' EXIT
HS="$MK/state"
HOSTBIN="$MK/bin-host"
INNERBIN="$MK/bin-inner"
CASES="$MK/cases"
mkdir -p "$HS" "$HOSTBIN" "$INNERBIN" "$CASES" "$MK/etc" "$MK/var/log" "$MK/tmp" "$MK/root" "$MK/var/www"
CT_IP="10.120.5.42"
TMPL="debian-13-standard_13.6-1_amd64.tar.zst"
SHA_NEW="2222222222222222222222222222222222222222"
SHA_SEED="9999999999999999999999999999999999999999"
echo "$CT_IP" > "$HS/ct_ip"
echo "$SHA_NEW" > "$HS/upstream_sha"
: > "$HS/ct_list"
: > "$HS/qm_list"
echo "getent_mode=ok" > "$HS/getent_mode"

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""

pass() { PASSED=$((PASSED+1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED+1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }

t()    { CUR_NAME="$1"; CUR_DIR=$(mktemp -d "$CASES/case.XXXXXX"); }
assert_exit() {
    local want="$1" got="$2"
    if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"
    else fail "exit=$got, erwartet $want"; fi
}
assert_not_exit() {
    local bad="$1" got="$2"
    if [[ "$got" != "$bad" ]]; then pass "exit=$got (nicht $bad)"
    else fail "exit=$got (unerwartet $bad)"; fi
}
assert_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
    else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_no_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
    else pass "Ausgabe enthält nicht (korrekt): $1"; fi
}
assert_file() {
    if [[ -f "$1" ]]; then pass "Datei: ${1#"$MK"}"
    else fail "Datei fehlt: ${1#"$MK"}"; fi
}
assert_no_file() {
    if [[ -e "$1" ]]; then fail "Datei existiert (sollte nicht): ${1#"$MK"}"
    else pass "Datei fehlt (korrekt): ${1#"$MK"}"; fi
}
assert_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"
    else fail "$(basename "$1") enthält NICHT: $2"; fi
}
assert_no_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "$(basename "$1") enthält (sollte nicht): $2"
    else pass "$(basename "$1") enthält nicht (korrekt): $2"; fi
}
assert_calls() {
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
    else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_no_calls() {
    if /bin/grep -qF -- "$1" "$HS/calls.log" 2>/dev/null; then fail "Call vorhanden (sollte nicht): $1"
    else pass "Call fehlt (korrekt): $1"; fi
}

# ── Mock-Umgebung bauen (env -i: Profil-Funktionen wie grep→ugrep meiden) ──
realbin() { env -i /bin/sh -c "command -v $1" || { echo "✘ real binary fehlt: $1"; exit 1; }; }
link_real() {
    local dest="$1"; shift
    local b
    for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
    seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
    stat id uname hostname
ln -sf "$MK/mock-curl"  "$HOSTBIN/curl"
ln -sf "$MK/mock-pct"   "$HOSTBIN/pct"
ln -sf "$MK/mock-pvesh" "$HOSTBIN/pvesh"
ln -sf "$MK/mock-pveam" "$HOSTBIN/pveam"
ln -sf "$MK/mock-pvesm" "$HOSTBIN/pvesm"
ln -sf "$MK/mock-qm"    "$HOSTBIN/qm"
ln -sf "$MK/mock-sleep" "$HOSTBIN/sleep"

# Inner-Fakebin: NUR $INNERBIN als PATH (kein /usr/bin!) – nacktes Debian simulieren.
link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od seq cat mv cp rm \
    mkdir chmod dirname basename sort uniq printf ls touch readlink stat uname \
    tee openssl wc ln base64
ln -sf "$MK/mock-aptget"      "$INNERBIN/apt-get"
ln -sf "$MK/mock-systemctl"   "$INNERBIN/systemctl"
ln -sf "$MK/mock-hostname"    "$INNERBIN/hostname"
ln -sf "$MK/mock-getent"      "$INNERBIN/getent"
ln -sf "$MK/mock-sleep"       "$INNERBIN/sleep"
ln -sf "$MK/mock-du"          "$INNERBIN/du"
ln -sf "$MK/mock-journalctl"  "$INNERBIN/journalctl"
# git/nginx/curl werden vom apt-Mock "installiert" (Bootstrap-Reihenfolge)
seed_inner_tools() {
    ln -sf "$MK/mock-git"   "$INNERBIN/git"
    ln -sf "$MK/mock-nginx" "$INNERBIN/nginx"
    ln -sf "$MK/mock-curl"  "$INNERBIN/curl"
}
unseed_inner_tools() {
    rm -f "$INNERBIN/git" "$INNERBIN/nginx" "$INNERBIN/curl"
}

# ══════════════════════════ Mock-Binaries ══════════════════════════════════
cat > "$MK/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-du" <<'EOF'
#!/usr/bin/env bash
# Stage-Verzeichnis ist im Mock klein – für die Site-Größenprüfung 151 MB melden.
echo "151"
exit 0
EOF

cat > "$MK/mock-journalctl" <<'EOF'
#!/usr/bin/env bash
echo "mock-journalctl: $*"
exit 0
EOF

cat > "$MK/mock-pct" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?HARNESS_STATE fehlt}"
MK="$(dirname "$HS")"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
if [[ $# -gt 0 ]]; then shift; fi
if [[ $# -gt 0 ]]; then shift; fi

case "$cmd" in
    list)
        printf 'VMID       Status     Lock Name\n'
        [[ -s "$HS/ct_list" ]] && cat "$HS/ct_list"
        exit 0 ;;
    status)
        f="$HS/ct_${id}.status"
        [[ -f "$f" ]] || exit 2
        echo "status: $(cat "$f")"; exit 0 ;;
    config)
        [[ -f "$HS/ct_${id}.hostname" ]] || exit 2
        echo "hostname: $(cat "$HS/ct_${id}.hostname")"
        echo "unprivileged: 1"
        echo "onboot: 1"
        exit 0 ;;
    create)
        echo "pct create $id $*" >> "$HS/calls.log"
        if [[ -f "$HS/create_fail" ]]; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
        tmpl="$1"; shift
        { echo "TEMPLATE=$tmpl"; echo "ARGS=$*"; } > "$HS/ct_${id}.create"
        hostname="ct-$id"
        prev=""
        for a in "$@"; do
            if [[ "$prev" == "--hostname" ]]; then hostname="$a"; fi
            prev="$a"
        done
        echo "$hostname" > "$HS/ct_${id}.hostname"
        echo "running" > "$HS/ct_${id}.status"
        echo "$id running $hostname" >> "$HS/ct_list"
        if [[ -f "$HS/spawn_fail" ]]; then
            echo "sync_wait: 34 An error occurred in another process (expected sequence number 7)" >&2
            /bin/sed -i "s|^$id .*|$id stopped $hostname|" "$HS/ct_list"
            echo "stopped" > "$HS/ct_${id}.status"
            exit 0
        fi
        exit 0 ;;
    start)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "running" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id running $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    stop)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "stopped" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id stopped $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    destroy)
        /bin/sed -i "/^$id /d" "$HS/ct_list"
        rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}.hostname"
        exit 0 ;;
    push)
        src="$1"; dst="$2"; shift 2
        mkdir -p "$MK$(dirname "$dst")"
        # Reihenfolge WICHTIG: /tmp zuerst – spätere Ersetzungen injizieren $MK (/tmp/...)
        /bin/sed -e "s|/tmp/|$MK/tmp/|g" -e "s|/etc/|$MK/etc/|g" \
            -e "s|/var/www/|$MK/var/www/|g" -e "s|/var/log/|$MK/var/log/|g" \
            -e "s|/root/|$MK/root/|g" "$src" > "$MK$dst"
        exit 0 ;;
    exec)
        [[ "${1:-}" == "--" ]] && shift
        envs=()
        if [[ "${1:-}" == "env" ]]; then
            shift
            while [[ "${1:-}" == *=* && "${1:-}" != -* ]]; do envs+=("$1"); shift; done
        fi
        if [[ ! -f "$HS/ct_${id}.status" || "$(cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
            echo "mock: CT $id läuft nicht" >&2
            echo "pct exec $id (ABGELEHNT – CT gestoppt)" >> "$HS/calls.log"
            exit 255
        fi
        if [[ -f "$HS/exec_fail" ]]; then
            echo "mock: exec erzwingt Fehler" >&2
            exit 255
        fi
        INNERBIN="$MK/bin-inner"
        rewrite_path() {
            local a="$1"
            a="${a//\/tmp\//$MK/tmp/}"
            a="${a//\/etc\//$MK/etc/}"
            a="${a//\/var\/www\//$MK/var/www/}"
            a="${a//\/var\/log\//$MK/var/log/}"
            a="${a//\/root\//$MK/root/}"
            printf '%s' "$a"
        }
        newargs=()
        for a in "$@"; do
            newargs+=("$(rewrite_path "$a")")
        done
        newenvs=()
        for a in ${envs[@]+"${envs[@]}"}; do
            newenvs+=("$(rewrite_path "$a")")
        done
        exec /usr/bin/env -i PATH="$INNERBIN" \
            HARNESS_STATE="$HS" MKROOT="$MK" \
            HOME=/root TERM=dumb LANG=C.UTF-8 LC_ALL=C \
            ${newenvs[@]+"${newenvs[@]}"} \
            "${newargs[@]}"
        ;;
    set)
        exit 0 ;;
    enter|rollback|clone|resume|suspend|reboot|snapshot|delvolume|mount|resize|move|reindex)
        exit 0 ;;
    *)
        echo "mock-pct: unbekannter Befehl $cmd" >&2; exit 1 ;;
esac
EOF

cat > "$MK/mock-qm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "qm $*" >> "$HS/calls.log"
case "${1:-}" in
    list)
        printf '      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID\n'
        [[ -s "$HS/qm_list" ]] && cat "$HS/qm_list"
        exit 0 ;;
    status)
        if [[ -f "$HS/qm_${2:-}.status" ]]; then exit 0; else exit 2; fi ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-pvesh" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesh $*" >> "$HS/calls.log"
if [[ "${1:-}" == "get" && "${2:-}" == "/cluster/nextid" ]]; then
    [[ -f "$HS/nextid_fail" ]] && exit 1
    cat "$HS/nextid" 2>/dev/null || echo "130"
    exit 0
fi
exit 0
EOF

cat > "$MK/mock-pvesm" <<'EOF'
#!/usr/bin/env bash
# pvesm-Mock: KiB-Tabelle wie PVE 9. Default entspricht ProxSmartHome 2026-12-22:
# local (dir) 19.5 GiB frei; local-lvm (lvmthin) 35.6 GiB frei von 157.5 GiB
# → 25-%-Reserve (39.4 GiB) nicht erfüllt → Auto-Wahl muss local (dir) nehmen.
set -u
HS="${HARNESS_STATE:?}"
echo "pvesm $*" >> "$HS/calls.log"
printf 'Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %%\n'
if [[ -f "$HS/pvesm_rows" ]]; then
    cat "$HS/pvesm_rows"
else
    printf 'local             dir     active        71126168        50709800        20416368   71.50%%\n'
    printf 'local-lvm     lvmthin     active       165195776       127845012        37350764   77.42%%\n'
fi
EOF

cat > "$MK/mock-pveam" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
TMPL="debian-13-standard_13.6-1_amd64.tar.zst"
case "${1:-}" in
    list)
        if [[ -f "$HS/template_downloaded" ]]; then
            printf 'NAME                                                         SIZE\n'
            echo "local:vztmpl/$TMPL  123.93MB"
        fi
        exit 0 ;;
    available)
        echo "system          local:vztmpl/$TMPL  123.93MB"
        exit 0 ;;
    update) exit 0 ;;
    download)
        mkdir -p "$HS/templates"
        touch "$HS/templates/$3" "$HS/template_downloaded"
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-curl" <<'EOF'
#!/usr/bin/env bash
# curl-Mock: Release-API + statische Site/HTTP-Checks. Inner-Ebene trägt MKROOT.
set -u
HS="${HARNESS_STATE:?}"
url=""; outfile=""; writefmt=""
prev=""
for a in "$@"; do
    if [[ "$prev" == "-o" ]]; then outfile="$a"; fi
    if [[ "$prev" == "-w" ]]; then writefmt="$a"; fi
    case "$a" in http://*|https://*) url="$a" ;; esac
    prev="$a"
done
echo "curl $*" >> "$HS/calls.log" 2>/dev/null || true

case "$url" in
    https://api.github.com/repos/tradingview/lightweight-charts/releases/latest)
        [[ -f "$HS/gh_api_fail" ]] && exit 22
        tag="v5.4.0"
        [[ -f "$HS/gh_release_tag" ]] && tag=$(cat "$HS/gh_release_tag")
        body="{\"tag_name\":\"${tag}\"}"
        code=200
        ;;
    http://*)
        code=200
        body=""
        case "$url" in
            */lightweight-charts/lwc-local.css)
                body='html, body { overflow-x: clip; overscroll-behavior-x: none; }' ;;
            */lightweight-charts/docs)
                body='<html><head><title>Docs | Lightweight Charts</title></head><body>Docs</body></html>' ;;
            */lightweight-charts/)
                body='<!doctype html><html><head><title>Lightweight Charts</title><link rel="stylesheet" href="/lightweight-charts/lwc-local.css"></head><body>Lightweight Charts</body></html>' ;;
            */lightweight-charts/*)
                body='<html><head><title>Lightweight Charts</title></head><body>Lightweight Charts</body></html>' ;;
            *)
                code=302; body='' ;;
        esac
        # Host-Ebene (kein MKROOT): Fehler-Flags nur für die Host-Verifikation
        if [[ -z "${MKROOT:-}" ]]; then
            if [[ -f "$HS/host_fail_site" && "$url" == */lightweight-charts/ ]]; then code=503; fi
            if [[ -f "$HS/host_fail_root" && "$url" =~ ^http://[^/]+:[0-9]+/$ ]]; then code="000"; fi
            if [[ -f "$HS/host_fail_docs" && "$url" == */lightweight-charts/docs ]]; then code="000"; fi
        fi
        ;;
    *)
        code=200; body='' ;;
esac

if [[ -n "$writefmt" ]]; then
    printf '%s' "${writefmt//\%\{http_code\}/$code}"
else
    if [[ -n "$outfile" ]]; then
        [[ "$outfile" != /dev/null ]] && printf '%s' "$body" > "$outfile"
    else
        printf '%s' "$body"
    fi
fi
[[ "$code" == "000" ]] && exit 7
if [[ "$code" =~ ^[0-9]+$ ]] && (( code >= 400 )); then exit 22; fi
exit 0
EOF

cat > "$MK/mock-aptget" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "apt-get $*" >> "$HS/calls.log"
if [[ "${1:-}" == "install" ]]; then
    for a in "$@"; do
        case "$a" in
            git)   [[ -e "$MK/bin-inner/git" ]]   || ln -sf "$MK/mock-git"   "$MK/bin-inner/git" ;;
            nginx) [[ -e "$MK/bin-inner/nginx" ]] || ln -sf "$MK/mock-nginx" "$MK/bin-inner/nginx" ;;
            curl)  [[ -e "$MK/bin-inner/curl" ]]  || ln -sf "$MK/mock-curl"  "$MK/bin-inner/curl" ;;
        esac
    done
fi
exit 0
EOF

cat > "$MK/mock-git" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "git $*" >> "$HS/calls.log"
case "${1:-}" in
    --version) echo "git version 2.39.5"; exit 0 ;;
    -C)
        # git -C <dir> rev-parse HEAD
        if [[ "${3:-}" == "rev-parse" ]]; then
            cat "$HS/upstream_sha" 2>/dev/null || echo "1111111111111111111111111111111111111111"
            exit 0
        fi
        exit 0 ;;
    clone)
        if [[ -f "$HS/git_fail_always" ]]; then
            echo "fatal: mock clone failure" >&2; exit 128
        fi
        if [[ -f "$HS/git_fail_once" && ! -f "$HS/git_fail_marker" ]]; then
            touch "$HS/git_fail_marker"
            echo "fatal: transient mock failure" >&2; exit 128
        fi
        dest="${!#}"
        mkdir -p "$dest/assets/js" "$dest/docs" "$dest/.git"
        printf '<!doctype html><html><head><title>Lightweight Charts</title></head><body>Lightweight Charts</body></html>\n' > "$dest/index.html"
        printf '<!doctype html><html><head><title>Docs | Lightweight Charts</title></head></html>\n' > "$dest/docs.html"
        printf 'console.log("mock chart bundle");\n' > "$dest/assets/js/main.js"
        exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-nginx" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "nginx $*" >> "$HS/calls.log"
case "${1:-}" in
    -v) echo "nginx version: nginx/1.26.3 (mock)" >&2; exit 0 ;;
    -t)
        conf="$MK/etc/nginx/sites-available/lightweight-charts"
        if [[ -f "$conf" ]] && /bin/grep -qF 'sub_filter' "$conf" && /bin/grep -qF 'listen' "$conf"; then
            echo "nginx: configuration file /etc/nginx/nginx.conf test is successful" >&2
            exit 0
        fi
        echo "nginx: configuration file test failed" >&2
        exit 1 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "systemctl $*" >> "$HS/calls.log"
sub="${1:-}"; shift || true
svc=""
for a in "$@"; do
    case "$a" in nginx|lightweight-charts) svc="$a" ;; esac
done
case "$sub" in
    daemon-reload) exit 0 ;;
    enable) echo "${svc:-?}" >> "$HS/enabled_units"; exit 0 ;;
    start|restart)
        if [[ "$svc" == "nginx" ]]; then
            [[ -f "$HS/nginx_fail_start" ]] && exit 1
            touch "$HS/nginx_active"
        fi
        exit 0 ;;
    stop)
        [[ "$svc" == "nginx" ]] && rm -f "$HS/nginx_active"
        exit 0 ;;
    is-active)
        if [[ "$svc" == "nginx" && -f "$HS/nginx_active" ]]; then exit 0; fi
        exit 3 ;;
    status) echo "mock: ${svc:-service} active-ish"; exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-hostname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ -f "$HS/no_ip" ]]; then exit 0; fi
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
if [[ "${1:-}" == "-I" ]]; then printf '%s 2601:db8::1 \n' "$IP"; exit 0; fi
echo "lightweight-charts"; exit 0
EOF

cat > "$MK/mock-getent" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
mode="ok"
[[ -f "$HS/getent_mode" ]] && mode=$(/bin/sed -n 's/^getent_mode=//p' "$HS/getent_mode")
case "$mode" in
    ok) exit 0 ;;
    fail) exit 2 ;;
    fail_then_ok)
        n=$(cat "$HS/getent_count" 2>/dev/null || echo 0)
        n=$((n+1)); echo "$n" > "$HS/getent_count"
        # 12x fail (erste Schleife komplett) → Fallback → danach Erfolg (3x)
        [[ "$n" -le 12 ]] && exit 2
        exit 0 ;;
esac
exit 0
EOF

chmod +x "$MK"/mock-* 2>/dev/null || true

# ── Runner ─────────────────────────────────────────────────────────────────
reset_state() {
    rm -rf "$HS" "${MK:?}/var/www" "${MK:?}/etc" "${MK:?}/var/log" "${MK:?}/tmp" "${MK:?}/root" \
        "$MK/bin-inner/git" "$MK/bin-inner/nginx" "$MK/bin-inner/curl"
    mkdir -p "$HS" "$HS/templates" "$MK/etc" "$MK/var/log" "$MK/tmp" "$MK/root" "$MK/var/www"
    echo "$CT_IP" > "$HS/ct_ip"
    echo "$SHA_NEW" > "$HS/upstream_sha"
    : > "$HS/ct_list"
    : > "$HS/qm_list"
    echo "getent_mode=ok" > "$HS/getent_mode"
    unseed_inner_tools
}

run_installer() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 LC_ALL=C \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_devnull() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 LC_ALL=C \
        bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_bash_c() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 LC_ALL=C \
        bash -c "$(cat "$SCRIPT")" "--status" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_bash_c_dashdash() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 LC_ALL=C \
        bash -c "$(cat "$SCRIPT")" "--" "--status" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}

seed_ct() { # seed_ct [port] – laufender CT 200 mit bestehender Installation
    local port="${1:-8798}"
    reset_state
    echo "200 running lightweight-charts" > "$HS/ct_list"
    echo "running" > "$HS/ct_200.status"
    echo "lightweight-charts" > "$HS/ct_200.hostname"
    seed_inner_tools
    touch "$HS/template_downloaded" "$HS/templates/$TMPL" "$HS/nginx_active"
    mkdir -p "$MK/var/www/lightweight-charts/assets" "$MK/etc/nginx/sites-available" \
        "$MK/etc/systemd/system/nginx.service.d"
    printf '<!doctype html><html><head><title>Lightweight Charts</title></head><body>Lightweight Charts</body></html>\n' \
        > "$MK/var/www/lightweight-charts/index.html"
    printf 'html, body { overflow-x: clip; }\n' > "$MK/var/www/lightweight-charts/lwc-local.css"
    printf 'site_commit=%s\nlibrary_version=v5.3.0\nbranch=gh-pages\ndeployed_at=2026-01-01T00:00:00Z\n' \
        "$SHA_SEED" > "$MK/var/www/lightweight-charts/.lwc-version"
    cat > "$MK/etc/nginx/sites-available/lightweight-charts" <<NGINXSEED
server {
    listen ${port} default_server;
    listen [::]:${port} default_server;
    location /lightweight-charts/ { sub_filter '</head>' 'x'; }
}
NGINXSEED
}

SITE_DIR="$MK/var/www/lightweight-charts"
VHOST="$MK/etc/nginx/sites-available/lightweight-charts"
CT_CREATE="$HS/ct_130.create"

echo "════════════════════════════════════════════════════════════"
echo " 📈 LightweightCharts-Proxmox Harness – $(date +%H:%M:%S)"
echo "════════════════════════════════════════════════════════════"

# ════════════════ A. Argumente & Grundlagen ════════════════
echo "── A. Argumente & Grundlagen"
t "--help: Optionen und Exit 0"
reset_state
ec=$(run_installer --help); assert_exit 0 "$ec"
assert_out "Lightweight Charts – Proxmox-Installer"
assert_out "--update"
assert_out "--port"
assert_out "gh-pages"

t "Unbekannte Option → die()"
reset_state
ec=$(run_installer --schnulli); assert_exit 1 "$ec"
assert_out "Unbekannte Option: --schnulli"

t "Ungültiger --port → die()"
reset_state
ec=$(run_installer --port abc); assert_exit 1 "$ec"
assert_out "Ungültiger Port: 'abc'"

t "--port 0 → die()"
reset_state
ec=$(run_installer --port 0); assert_exit 1 "$ec"
assert_out "Ungültiger Port: '0'"

t "Ungültige --id → die()"
reset_state
ec=$(run_installer --id abc); assert_exit 1 "$ec"
assert_out "Ungültige Container-ID: 'abc'"

t "--rootfs 0 → die()"
reset_state
ec=$(run_installer --rootfs 0); assert_exit 1 "$ec"
assert_out "Ungültiger Wert für --rootfs"

t "--memory 0 → die()"
reset_state
ec=$(run_installer --memory 0); assert_exit 1 "$ec"
assert_out "Ungültiger Wert für --memory"

t "--hostname ungültig → die()"
reset_state
ec=$(run_installer --hostname 'Bad_Name'); assert_exit 1 "$ec"
assert_out "Ungültiger --hostname"

t "--ip ungültig → die()"
reset_state
ec=$(run_installer --ip 'nonsense'); assert_exit 1 "$ec"
assert_out "Ungültige --ip"

t "bash -c-Muster: Option landet in \$0 (--status)"
reset_state
ec=$(run_installer_bash_c); assert_exit 0 "$ec"
assert_out "Status Lightweight Charts"
assert_out "Kein Container mit Hostname 'lightweight-charts' gefunden"

t "bash -c mit -- Trenner: Option landet in \$1 (--status)"
reset_state
ec=$(run_installer_bash_c_dashdash); assert_exit 0 "$ec"
assert_out "Status Lightweight Charts"

t "--status ohne CT: Exit 0 + Hinweis"
reset_state
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Kein Container mit Hostname 'lightweight-charts' gefunden"
assert_out "Installieren:"

# ════════════════ B. Storage & Template ════════════════
echo "── B. Storage & Template"
t "Storage: Thin-Pool mit Reserve wird bevorzugt"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
local             dir     active        71126168        50709800        20416368   71.50%
local-lvm     lvmthin     active       209715200        52428800       157286400   25.00%
ROWS
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local-lvm (Thin-Pool, 150.0 GB frei)"
assert_fcontains "$CT_CREATE" "ARGS="
assert_fcontains "$CT_CREATE" "--rootfs local-lvm:4"

t "Storage: kein Storage hat genug Platz → Abbruch VOR pct create"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
local             dir     active         1048576          524288          524288   50.00%
local-lvm     lvmthin     active        10485760         9437184         1048576   90.00%
ROWS
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Kein Storage hat genug freien Platz für 4 GB"
assert_no_calls "pct create"

t "Template: fehlt lokal → pveam update + download"
reset_state
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Template: $TMPL (arch amd64)"
assert_calls 1 "pveam update"
assert_calls 1 "pveam download local $TMPL"

t "nextid: pvesh nextid 130 wird genutzt"
reset_state
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Nächste freie CT-ID: 130"

t "nextid: pvesh liefert nichts → Scan ab 100"
reset_state
touch "$HS/nextid_fail"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Nächste freie CT-ID: 100"

# ════════════════ C. Install End-to-End ════════════════
echo "── C. Install"
t "Install Default: voller Durchlauf"
reset_state
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local (19.5 GB frei)"
assert_out "Host-Architektur: amd64"
assert_out "Template: $TMPL (arch amd64)"
assert_out "Nächste freie CT-ID: 130"
assert_out "Container-IP: $CT_IP"
assert_out "Aktuelle Upstream-Release: v5.4.0"
assert_out "Site geladen: Commit $SHA_NEW (151 MB)"
assert_out "Site deployed: $SITE_DIR (151 MB"
assert_out "Mobile-Overlay ist in die HTML-Seiten eingebunden"
assert_out "nginx-vHost aktiv (Port 8798)"
assert_out "Lightweight Charts ist bereit!"
assert_out "http://${CT_IP}:8798/  → 302 /lightweight-charts/"
assert_fcontains "$CT_CREATE" "--hostname lightweight-charts"
assert_fcontains "$CT_CREATE" "--unprivileged 1"
assert_fcontains "$CT_CREATE" "--features nesting=1,keyctl=1"
assert_fcontains "$CT_CREATE" "--onboot 1"
assert_fcontains "$CT_CREATE" "--start 1"
assert_fcontains "$CT_CREATE" "--rootfs local:4"
assert_fcontains "$CT_CREATE" "--description Lightweight Charts – https://github.com/tradingview/lightweight-charts"
assert_file "$SITE_DIR/index.html"
assert_file "$SITE_DIR/lwc-local.css"
assert_no_file "$SITE_DIR/.git"
assert_fcontains "$SITE_DIR/.lwc-version" "site_commit=$SHA_NEW"
assert_fcontains "$SITE_DIR/.lwc-version" "library_version=v5.4.0"
assert_fcontains "$SITE_DIR/lwc-local.css" "overflow-x: clip"
assert_fcontains "$SITE_DIR/lwc-local.css" "font-size: 16px"
assert_fcontains "$VHOST" "listen 8798 default_server;"
assert_fcontains "$VHOST" "return 302 /lightweight-charts/;"
assert_fcontains "$VHOST" "sub_filter '</head>' '<link rel=\"stylesheet\" href=\"/lightweight-charts/lwc-local.css\"></head>';"
assert_fcontains "$VHOST" "location ~ /\\. {"
assert_fcontains "$VHOST" "try_files \$uri \$uri/index.html \$uri.html =404;"
assert_file "$MK/etc/systemd/system/nginx.service.d/lightweight-charts.conf"
assert_fcontains "$MK/etc/systemd/system/nginx.service.d/lightweight-charts.conf" "Restart=on-failure"
assert_file "$MK/root/lwc-setup.sh"
assert_file "$HS/nginx_active"
assert_calls 1 "systemctl enable nginx"
assert_calls 1 "systemctl restart nginx"

t "Custom-Optionen: --id --port --cores --memory --rootfs --ip --gateway --password"
reset_state
ec=$(run_installer --id 177 --port 8808 --cores 2 --memory 1024 --rootfs 8 \
    --hostname lwc-custom --ip 10.0.0.5/24 --gateway 10.0.0.1 \
    --password 'TopSecret123' --storage local); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_177.create" "--hostname lwc-custom"
assert_fcontains "$HS/ct_177.create" "--cores 2"
assert_fcontains "$HS/ct_177.create" "--memory 1024"
assert_fcontains "$HS/ct_177.create" "--swap 512"
assert_fcontains "$HS/ct_177.create" "--rootfs local:8"
assert_fcontains "$HS/ct_177.create" "--net0 name=eth0,bridge=vmbr0,ip=10.0.0.5/24,gw=10.0.0.1"
assert_fcontains "$HS/ct_177.create" "--password TopSecret123"
assert_fcontains "$VHOST" "listen 8808 default_server;"
assert_out "http://${CT_IP}:8808/  → 302 /lightweight-charts/"
assert_out "CT 177 (lwc-custom) – 2 vCPU, 1024 MB RAM, 8 GB Disk"
assert_out "Root-PW:     TopSecret123"
assert_out "Storage 'local' explizit vorgegeben"

t "Belegte --id (CT) → Abbruch vor pct create"
reset_state
echo "150 stopped anderer-ct" > "$HS/ct_list"
echo stopped > "$HS/ct_150.status"
echo anderer-ct > "$HS/ct_150.hostname"
ec=$(run_installer --id 150); assert_exit 1 "$ec"
assert_out "ID 150 ist bereits belegt (CT oder VM)"
assert_no_calls "pct create 150"

t "Belegte --id (VM) → Abbruch vor pct create"
reset_state
echo "151 vm-test" >> "$HS/qm_list"
touch "$HS/qm_151.status"
ec=$(run_installer --id 151); assert_exit 1 "$ec"
assert_out "ID 151 ist bereits belegt (CT oder VM)"
assert_no_calls "pct create 151"

t "Bestehender CT mit Hostname → Hinweis auf --update"
reset_state
seed_ct
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Container 200 mit Hostname 'lightweight-charts' existiert bereits"
assert_out "--update"
assert_no_calls "pct create"

t "--force: bestehenden CT löschen und neu anlegen"
seed_ct
ec=$(run_installer --force); assert_exit 0 "$ec"
assert_calls 1 "pct destroy 200 --purge"
assert_calls 1 "pct create 130"
assert_out "Container 200 (lightweight-charts) existiert – --force"

t "pct create --start meldet Erfolg, CT bleibt gestoppt → Abbruch"
reset_state
touch "$HS/spawn_fail"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Container 130 startet nicht"
assert_no_out "Site geladen"

t "DNS fail_then_ok: Fallback + pct set --nameserver"
reset_state
echo "getent_mode=fail_then_ok" > "$HS/getent_mode"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "DNS-Fallback aktiv – Auflösung funktioniert (3x bestätigt)"
assert_calls 1 "pct set 130 --nameserver"
assert_fcontains "$MK/etc/resolv.conf" "nameserver 1.1.1.1"
assert_fcontains "$MK/etc/dhcp/dhclient-enter-hooks.d/no-dns" "make_resolv_conf() { :; }"

t "DNS dauerhaft defekt → Abbruch mit Diagnose"
reset_state
echo "getent_mode=fail" > "$HS/getent_mode"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "DNS im Container weiterhin ohne Funktion (auch mit Fallback)."
assert_no_out "Site geladen"

t "git clone: transienter Fehler → Retry klappt"
reset_state
touch "$HS/git_fail_once"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "git clone fehlgeschlagen (Versuch 1/3)"
assert_out "Site geladen: Commit $SHA_NEW"

t "git clone: dauerhaft defekt → Abbruch"
reset_state
touch "$HS/git_fail_always"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "git clone fehlgeschlagen (Versuch 3/3)"
assert_out "schlug 3x fehl"

t "Release-API down → Fallback v5.4.0"
reset_state
touch "$HS/gh_api_fail"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "nutze gepinnten Fallback v5.4.0"
assert_fcontains "$SITE_DIR/.lwc-version" "library_version=v5.4.0"

t "Host-Verifikation: Site antwortet nicht → Abbruch mit Diagnose"
reset_state
touch "$HS/host_fail_site"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Doku-Site antwortet nicht mit HTTP 200"
assert_out "Container-Diagnose (CT 130)"

t "Host-Verifikation: / liefert keinen Redirect → Abbruch"
reset_state
touch "$HS/host_fail_root"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Startseite liefert keinen Redirect"

t "Host-Verifikation: Docs-Seite nicht erreichbar → Abbruch"
reset_state
# docs.asp: Host-Mock liefert OK, aber inner/localhost-curl für /docs scheitert nur wenn URL /docs – nutze eigenes Flag
# (mock-curl behandelt /docs auf beiden Ebenen gleich; host_fail_docs wirkt nur Host-Ebene)
touch "$HS/host_fail_docs"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Docs-Seite antwortet nicht mit HTTP 200"

# ════════════════ D. Update ════════════════
echo "── D. Update"
t "Update nach frischem Install: Port übernommen, Site neu deployed"
reset_state
ec=$(run_installer); assert_exit 0 "$ec"
echo "$SHA_SEED" > "$HS/upstream_sha"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_out "Update Lightweight Charts (Doku-Site)"
assert_out "Bestehender nginx-Port übernommen: 8798"
assert_out "Update abgeschlossen"
assert_fcontains "$SITE_DIR/.lwc-version" "site_commit=$SHA_SEED"
assert_fcontains "$VHOST" "listen 8798 default_server;"

t "Update: bestehenden Custom-Port 8801 übernehmen"
seed_ct 8801
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_out "Bestehender nginx-Port übernommen: 8801"
assert_fcontains "$VHOST" "listen 8801 default_server;"
assert_fcontains "$VHOST" "listen [::]:8801 default_server;"
assert_fcontains "$SITE_DIR/.lwc-version" "site_commit=$SHA_NEW"
assert_out "http://${CT_IP}:8801/  → 302 /lightweight-charts/"
assert_calls 1 "systemctl restart nginx"

t "Update: gestoppter CT wird gestartet"
seed_ct
echo stopped > "$HS/ct_200.status"
echo "200 stopped lightweight-charts" > "$HS/ct_list"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_out "Container 200 läuft nicht"
assert_calls 1 "pct start 200"
assert_out "Update abgeschlossen"

t "Update: --port überschreibt bestehenden Port"
seed_ct 8801
ec=$(run_installer --update --port 8811); assert_exit 0 "$ec"
assert_no_out "Bestehender nginx-Port übernommen"
assert_fcontains "$VHOST" "listen 8811 default_server;"
assert_out "http://${CT_IP}:8811/  → 302 /lightweight-charts/"

t "Update ohne CT → Fehler"
reset_state
ec=$(run_installer --update); assert_exit 1 "$ec"
assert_out "Kein Container mit Hostname 'lightweight-charts' gefunden"

# ════════════════ E. Status ════════════════
echo "── E. Status"
t "Status: laufender CT mit gesunder Site"
seed_ct
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Container:  200 (running) – lightweight-charts"
assert_out "Service:    nginx läuft"
assert_out "Commit $SHA_SEED (Library v5.3.0)"
assert_out "Einstieg:   http://${CT_IP}:8798/ → Redirect /lightweight-charts/ (HTTP 302)"
assert_out "Doku-Site:  http://${CT_IP}:8798/lightweight-charts/ (HTTP 200)"
assert_out "Docs:       http://${CT_IP}:8798/lightweight-charts/docs (HTTP 200)"

t "Status: gestoppter CT → Hinweis, Exit 0"
seed_ct
echo stopped > "$HS/ct_200.status"
echo "200 stopped lightweight-charts" > "$HS/ct_list"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Container 200 ist nicht gestartet (stopped)"
assert_no_out "Service:    nginx läuft"

# ════════════════ F. Uninstall ════════════════
echo "── F. Uninstall"
t "Uninstall --yes: CT stoppen + löschen"
seed_ct
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_out "Container 200 entfernt."
assert_calls 1 "pct stop 200"
assert_calls 1 "pct destroy 200 --purge"
assert_no_file "$HS/ct_200.status"

t "Uninstall ohne Bestätigung (kein TTY) → Abbruch, CT bleibt"
seed_ct
ec=$(run_installer_devnull --uninstall); assert_exit 1 "$ec"
assert_out "Keine Bestätigung erhalten"
assert_file "$HS/ct_200.status"
assert_no_calls "pct destroy 200"

t "Uninstall Sicherheitsnetz: falscher Hostname → Abbruch"
seed_ct
echo "anderer-ct" > "$HS/ct_200.hostname"
ec=$(run_installer --uninstall --id 200 --yes); assert_exit 1 "$ec"
assert_out "CT 200 trägt nicht den Hostnamen 'lightweight-charts'"
assert_file "$HS/ct_200.status"
assert_no_calls "pct destroy 200"

t "Uninstall ohne CT → Fehler"
reset_state
ec=$(run_installer --uninstall --yes); assert_exit 1 "$ec"
assert_out "Kein Container mit Hostname 'lightweight-charts' gefunden"

echo ""
echo "════════════════════════════════════════════════════════════"
echo " Ergebnis: ${PASSED} PASS, ${FAILED} FAIL"
echo "════════════════════════════════════════════════════════════"
[[ "$FAILED" -eq 0 ]]
