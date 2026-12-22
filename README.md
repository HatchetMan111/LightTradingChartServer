# 📈 LightweightCharts-Proxmox

One-Click-Installer für Proxmox VE: hostet die **offizielle Dokumentation und interaktiven Beispiele** von [TradingView Lightweight Charts™](https://github.com/tradingview/lightweight-charts) als statische Offline-Webseite in einem unprivilegierten LXC-Container.

> Lightweight Charts ist eine **clientseitige JavaScript-Charting-Bibliothek** (TypeScript, Apache-2.0) – kein Serverdienst. Das Upstream-Repo veröffentlicht auf dem Branch `gh-pages` aber die komplett gebaute Docusaurus-Website (Getting Started, Tutorials, interaktive Chart-Beispiele, API-Referenz, Plugin-Katalog). Genau dieser offizielle Build wird hier ausgeliefert – **ohne Node, pnpm oder Build im Container**.

## One-Liner (auf dem Proxmox-Host als root)

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LightTradingChartServer/main/install/lightweight-charts.sh)"
```

Mit Optionen (direkt hinter dem schließenden Anführungszeichen):

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LightTradingChartServer/main/install/lightweight-charts.sh)" -- --id 210 --port 8798
```

Das Script fragt nichts ab (non-interaktiv), legt einen Debian-LXC an, installiert `nginx`, klont den `gh-pages`-Branch flach nach `/var/www/lightweight-charts` und verifiziert Service + HTTP + Seitentitel.

## Was das Script tut

1. **Community-Check:** kein offizielles `community-scripts/ProxmoxVE`-Script für Lightweight Charts vorhanden (nur `chartdb`, `grafana` – andere Apps).
2. **LXC anlegen:** Debian 12/13 (arch-bewusst: `amd64`/`arm64`), unprivileged, `nesting=1,keyctl=1`, `onboot: 1`, Standard: **1 vCPU / 512 MB RAM / 4 GB Disk / 512 MB Swap**, DHCP auf `vmbr0`.
3. **Storage-Wahl:** Thin-Pools (`lvmthin`/`zfspool`/`btrfs`) nur mit Reserve (mind. 25 %, min. 5 GB frei), sonst `dir`/`lvm` mit genug Platz; sonst Abbruch vor `pct create`.
4. **DNS-Absicherung:** 3 erfolgreiche Auflösungen in Folge abwarten, sonst Fallback-Nameserver (`/etc/resolv.conf`, `dhclient`-Hook + `pct set --nameserver`).
5. **Site deployen:** `git clone --depth 1 --single-branch --branch gh-pages` mit 3 Retries, Validierung (`index.html`, `docs.html`, `assets/`, Größe ≥ 20 MB), `.git` entfernen, atomarer Verzeichnis-Swap nach `/var/www/lightweight-charts`.
6. **nginx (Port 8798):** `/` → `302 /lightweight-charts/`; statische Site mit `try_files` für Docusaurus-`trailingSlash: false`; gzip; Cache-Control; Dotfile-Deny; Markdown-Exporte als `text/markdown`.
7. **Mobile-Overlay `lwc-local.css`** (per nginx `sub_filter` in alle HTML-Seiten eingebunden, Upstream unangetastet):
   - `html, body { overflow-x: clip !important; overscroll-behavior-x: none !important; }`
   - `input, select, textarea { font-size: 16px !important; }` (verhindert iOS-Safari-Auto-Zoom)
   - Action-Leiste der Code-Blöcke auf Mobile ohne Tooltip-Überlauf
8. **Verifikation:** `systemctl is-active nginx`, HTTP `302` auf `/`, `200` auf `/lightweight-charts/` und `/lightweight-charts/docs`, Seitentitel, Overlay-Injektion; bei Fehlern Container-Diagnose (nginx -t, Status, journalctl, Verzeichnis) und Exit-Code ≠ 0.

## Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| leicht (statische Site, nginx) | 1 | 512 MB | 4 GB |

Die Site belegt ~160 MB (gh-pages-Clone ~151 MB + Debian/nginx). RAM und CPU sind bewusst minimal; `--memory`, `--cores`, `--rootfs` überschreiben die Defaults.

## Optionen

| Option | Bedeutung | Default |
|---|---|---|
| `--id ID` | Container-ID | `pvesh get /cluster/nextid` (CT- und VM-IDs beachtet) |
| `--hostname NAME` | Container-Hostname | `lightweight-charts` |
| `--storage NAME` | Storage für rootfs | automatisch (Thin-Pool nur mit Reserve, sonst dir/lvm) |
| `--rootfs GB` | Disk-Größe | `4` |
| `--cores N` | vCPUs | `1` |
| `--memory MB` | RAM | `512` |
| `--swap MB` | Swap | `512` |
| `--bridge BR` | Netzwerk-Bridge | `vmbr0` |
| `--ip CIDR` | statische IP statt DHCP | `dhcp` |
| `--gateway GW` | Gateway für statische IP | – |
| `--password PW` | Root-Passwort | automatisch generiert |
| `--port PORT` | nginx-Port | `8798` |
| `--non-interactive` | keine Rückfragen (Script läuft ohnehin ohne Prompts) | – |
| `--force` | bestehenden CT mit gleichem Hostname löschen + neu anlegen | – |
| `--yes` / `-y` | Rückfragen überspringen (nur `--uninstall`) | – |
| `--update` | Site im bestehenden CT aktualisieren (gh-pages neu klonen) | – |
| `--status` | Status anzeigen | – |
| `--uninstall` | CT stoppen + löschen (alle Daten im CT weg) | – |
| `--debug` | vollständiges `bash -x`-Trace | – |

## Update / Status / Deinstall

```bash
# Update (holt den aktuellen gh-pages-Build, übernimmt bestehenden Port)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LightTradingChartServer/main/install/lightweight-charts.sh)" -- --update

# Status
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LightTradingChartServer/main/install/lightweight-charts.sh)" -- --status

# Deinstall (fragt nach Bestätigung; nicht-interaktiv mit --yes)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LightTradingChartServer/main/install/lightweight-charts.sh)" -- --uninstall
```

Die Site ist eine 1:1-Kopie des offiziellen `gh-pages`-Builds. Ein Update ersetzt sie komplett (atomarer Swap); es gibt keine Nutzerdaten im Container.

## Nach dem Start

- Einstieg: `http://<CT-IP>:8798/` → leitet auf `/lightweight-charts/` weiter
- Doku: `http://<CT-IP>:8798/lightweight-charts/docs`
- Beispiele: `http://<CT-IP>:8798/lightweight-charts/examples`
- Tutorials: `http://<CT-IP>:8798/lightweight-charts/tutorials`
- Plugins: `http://<CT-IP>:8798/lightweight-charts/plugins`
- Terminal: `pct enter <CT-ID>`
- Site-Log: `/var/log/lightweight-charts-setup.log` (im CT)

## Hinweise & Stolpersteine

- **Kein Login:** Die Doku-Site ist offen im LAN erreichbar – nur intern betreiben (Firewall/Reverse-Proxy davor), keine Portfreigabe ins Internet.
- **Offline-Fähigkeit:** Doku, Tutorials und interaktive Chart-Beispiele funktionieren lokal. Web-Schriften (`fonts.cdnfonts.com`) und die Algolia-Suche der Upstream-Seite benötigen Internet; im Offline-Betrieb greifen die System-Fallbacks.
- **Base-Url:** Der Docusaurus-Build nutzt `/lightweight-charts/` als `baseUrl`. Deshalb liegt die Site unter genau diesem Präfix; `/` leitet dorthin um.
- **Warum `gh-pages`?** Der `master`-Branch enthält TypeScript-Quellen + Docusaurus-Quellen, die erst mit Node ≥ 22.3, pnpm-Workspace, Typedoc und riesigem `node_modules` gebaut werden müssten. Der offizielle `gh-pages`-Deploy ist der verifizierte, fertige Build derselben Doku.
- **Docusaurus-Besonderheiten:** `trailingSlash: false` → nginx braucht `try_files $uri $uri/index.html $uri.html =404`. Die Beispiele/Tutorials rendern Charts in `srcdoc`-iframes (Canvas) – der UI-Check prüft, dass dort tatsächlich ein Canvas entsteht.
- **Feedback/Requests an Upstream:** Der Plugin-Katalog/die Doku-Seiten verlinken auf GitHub/TradingView; solche externen Links brauchen Internet.
- **Storage-Reserve:** Auf Hosts mit fast vollem Thin-Pool wählt der Installer automatisch `local` (dir), wenn dort genug Platz ist – wie von der Skill-Konvention gefordert.
- **Sicherheit:** Vorher Backup/Snapshot der bestehenden CTs/VMs bzw. PVE-Konfiguration machen. Der Installer fasst keine fremden CTs/VMs an; `--uninstall` löscht nur CTs mit passendem Hostnamen.

## Tests / Verifikation

- `bash -n install/lightweight-charts.sh` und `shellcheck -S warning install/lightweight-charts.sh`: sauber.
- Mock-Harness (`bash harness/run.sh`): **185 PASS, 0 FAIL** – Argument-/Fehlerpfade, Storage-/Template-Wahl, Install/Update/Status/Uninstall, DNS-Fallback, git-Retry, Release-Fallback, Host-Verifikation, Sicherheitsnetz beim Löschen.
- Mobile-/UI-Check (`harness/ui_check.py`, Playwright/Chromium): 320/360/375/390/414/430 px über Startseite, Docs, Examples, Candlestick-Beispiel, Moving-Average-Tutorial, Plugins, API-Referenz; **0 Probleme**, Chart-Canvas in Hauptseite und iframes gerendert. Externe Ressourcen (Web-Fonts, Algolia) werden im Check leer beantwortet – die Site muss auch ohne Internet vollständig funktionieren.

**Real auf Proxmox VE 9.1.1 getestet (2026-12-22, ProxSmartHome 10.120.1.11):**
- Veröffentlichter One-Liner (`raw.githubusercontent.com/HatchetMan111/LightTradingChartServer/main/install/lightweight-charts.sh`) = HTTP 200; SHA-256 lokal = remote (`89d1277708174e645d511fddf540f6ce221788c924b5ab0aa13d00c9f9974ded`), Installer-Commit `ab648a7`
- **Kompletter User-Durchlauf** exakt wie oben beschrieben: bestehenden CT per veröffentlichtem `-- --uninstall --yes` entfernt (**EXIT=0**), danach den nackten README-One-Liner (ohne Optionen) frisch ausgeführt → **EXIT=0**
  - CT `109` `lightweight-charts` @ `10.120.1.129:8798`, Storage `local` (Thin-Pool-Reserve nicht erfüllt → `dir`, 14,9 GB frei), `unprivileged: 1`, `onboot: 1`, `features: nesting=1,keyctl=1`, 1 vCPU / 512 MB RAM / 4 GB Disk
  - Upstream-Site: `gh-pages`-Commit `46857110898f087e91ceec4b7510d0479f72d48a`, Library `v5.4.0`, 150 MB, `deployed_at` `2026-12-22T15:06:19Z`
  - `systemctl is-active nginx` = `active`
  - HTTP vom Host: `/` = `302`, `/lightweight-charts/` = `200`, `/lightweight-charts/docs` = `200`; Dotfile `.lwc-version` = `403`; `docs.md` = `200` (`text/markdown; charset=utf-8`); `lwc-local.css` im HTML eingebunden (`sub_filter`)
- **Reboot-Test** (`pct reboot 109`): Service wieder `active`, IP `10.120.1.129` unverändert, `onboot: 1`, HTTP wieder `302`/`200`/`200`, Overlay aktiv
- **Update-Test** (derselbe veröffentlichte One-Liner mit `-- --update`): **EXIT=0**, bestehender Port `8798` übernommen, Site neu geklont, `deployed_at` neu (`2026-12-22T15:08:44Z`), Service + HTTP grün
- **Status-Test** (`-- --status`): **EXIT=0** – CT `109 (running)`, IP `10.120.1.129`, Port `8798`, nginx läuft, Redirect `302`, Doku-Site `200`, Docs `200`
- **UI-Mobile-Check** gegen die Live-Instanz: **61 OK, 0 Probleme** bei 320/360/375/390/414/430 px (Root-Redirect, 7 Routen × 6 Breiten inkl. Chart-iframes); keine Console-Errors, keine same-origin 404er; Screenshots bei 320/390 px gesichert

## Lizenz

- Installer-Script, nginx-Konfiguration und Harness: **MIT** (siehe [LICENSE](LICENSE)).
- Ausgelieferte Doku-/Beispiel-Website: **Apache-2.0** (TradingView Lightweight Charts™, https://github.com/tradingview/lightweight-charts).
