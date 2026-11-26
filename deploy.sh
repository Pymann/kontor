#!/usr/bin/env bash
#
# deploy.sh — kontor per SSH auf einen Server bringen (HTTPS, eigene CA, keine Domain).
#
# Lokal:  Paket schnüren (kontor + alle benötigten .so außer dem glibc-Kern),
#         beim ersten Lauf eine eigene CA und ein Server-Zertifikat mit IP-SAN
#         erzeugen (tls/, bleibt lokal — die CA ist das, was Clients vertrauen).
# Remote: Paket per rsync hochladen, kontor.yaml und ein Geheimnis-Env schreiben,
#         systemd-Unit installieren und den Dienst (neu) starten.  Berührt nichts
#         außerhalb von REMOTE_DIR; data/ wird nie überschrieben.
#
# Nutzung:
#   ./deploy.sh --check      nur prüfen (lokal, SSH, Remote-System), nichts ändern
#   ./deploy.sh --dry-run    Paket schnüren + rsync-Probelauf, Server unverändert
#   ./deploy.sh              ausliefern und starten
#   ./deploy.sh --verify     nur den laufenden Dienst von hier aus prüfen
#   ./deploy.sh --remove     Dienst stoppen und Unit entfernen (data/ bleibt)
#
# Voraussetzungen lokal: ein gebautes ./kontor (exodus build), ssh, rsync, openssl.
# Remote: Ubuntu/Debian mit sudo, gleiche oder neuere glibc als lokal.
set -euo pipefail

# ╔══════════════════════════════════════════════════════════════════════════╗
# ║ CONFIG                                                                    ║
# ╚══════════════════════════════════════════════════════════════════════════╝
SERVER_HOST="${KONTOR_HOST:-151.80.143.81}"   # IP oder Hostname (SSH-Ziel)
SERVER_USER="${KONTOR_USER:-ubuntu}"          # Login-Benutzer, braucht sudo
SSH_PORT="${KONTOR_SSH_PORT:-22}"
SSH_KEY="${KONTOR_SSH_KEY:-}"                 # leer = ssh-Standard/ssh-agent
REMOTE_DIR="${KONTOR_REMOTE_DIR:-}"           # leer = /home/<user>/kontor
PORT="${KONTOR_PORT:-8443}"                   # ufw muss ihn offen haben
SERVICE="${KONTOR_SERVICE:-kontor}"           # systemd-Unit-Name

# Zertifikat: die IP ist der Name, unter dem kontor erreichbar ist.  Der
# DNS-Name steht vorsorglich mit drin, damit dasselbe Zertifikat weiterläuft,
# sobald es einen A-Record gibt (aiml spec/32_2 §2.1: IP-Literale werden gegen
# die iPAddress-SAN geprüft, Namen gegen die DNS-Einträge).
CERT_SANS="${KONTOR_CERT_SANS:-IP:151.80.143.81,DNS:kontor.datacreatures.net}"
CERT_DAYS="${KONTOR_CERT_DAYS:-825}"

# Deckel (kontor README, „TLS and limits") — abgestimmt auf eine kleine Platte.
MAX_BODY_MB="${KONTOR_MAX_BODY_MB:-512}"
SPOOL_MAX_MB="${KONTOR_SPOOL_MAX_MB:-512}"
MAX_CONNECTIONS="${KONTOR_MAX_CONNECTIONS:-32}"
RATE_MAX="${KONTOR_RATE_MAX:-600}"            # Verbindungen je IP ...
RATE_WINDOW="${KONTOR_RATE_WINDOW:-60}"       # ... in diesem Fenster (s)
ANON_ROLE="${KONTOR_ANON_ROLE:-none}"         # „none" = nichts ohne Anmeldung
MIN_FREE_GB="${KONTOR_MIN_FREE_GB:-5}"

# ╔══════════════════════════════════════════════════════════════════════════╗
# ║ AB HIER NICHTS ÄNDERN                                                     ║
# ╚══════════════════════════════════════════════════════════════════════════╝
MODE="${1:-deploy}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"
STAGE="$SCRIPT_DIR/out/deploy_stage"
TLS_DIR="$SCRIPT_DIR/tls"
REMOTE_DIR="${REMOTE_DIR:-/home/$SERVER_USER/kontor}"
TARGET="$SERVER_USER@$SERVER_HOST"
BASE="https://$SERVER_HOST:$PORT"

die()  { echo "[deploy] FEHLER: $*" >&2; exit 1; }
# Beide nach stderr: admin_token() gibt das Token ueber STDOUT zurueck, und
# eine Meldung auf demselben Kanal landete im Token.  Genau das ist passiert
# (2026-11-24): das Bootstrap-Token der ersten Instanz war der Meldungstext.
info() { echo "[deploy] $*" >&2; }

# Eine SSH-Verbindung für alles (ssh UND rsync) — viele kurz aufeinander
# folgende Verbindungen hat dieser Server schon einmal geblockt.
SSH_MUX=(-o ControlMaster=auto -o "ControlPath=$HOME/.ssh/kontor-%r@%h:%p" -o ControlPersist=5m)
SSH_OPTS=(-p "$SSH_PORT" -o ServerAliveInterval=30 -o ConnectTimeout=20 "${SSH_MUX[@]}")
[[ -n "$SSH_KEY" ]] && SSH_OPTS+=(-i "$SSH_KEY")
rsh()  { ssh "${SSH_OPTS[@]}" "$TARGET" "$@"; }
rsht() { ssh -t "${SSH_OPTS[@]}" "$TARGET" "$@"; }
RSYNC_SSH="ssh ${SSH_OPTS[*]}"

# ── 1. lokale Voraussetzungen ─────────────────────────────────────────────────
check_local() {
    command -v rsync  >/dev/null || die "rsync fehlt (sudo apt install rsync)"
    command -v openssl >/dev/null || die "openssl fehlt"
    [[ -x ./kontor ]] || die "./kontor fehlt — erst bauen: . <venv>/env && exodus build"
    local missing; missing=$(ldd ./kontor | grep 'not found' || true)
    [[ -z "$missing" ]] || die "lokal fehlende Bibliotheken:\n$missing"
    info "lokal ok: ./kontor $(stat -c %y ./kontor | cut -d. -f1), $(ldd ./kontor | grep -c '=> /') Bibliotheken"
}

# ── 2. CA + Server-Zertifikat (einmal; danach wiederverwendet) ────────────────
make_certs() {
    mkdir -p "$TLS_DIR"; chmod 700 "$TLS_DIR"
    if [[ -f "$TLS_DIR/server.crt" && -f "$TLS_DIR/ca.crt" ]]; then
        local ends; ends=$(openssl x509 -in "$TLS_DIR/server.crt" -noout -enddate | cut -d= -f2)
        info "Zertifikate vorhanden (Server-Cert läuft bis $ends) — unverändert"
        return 0
    fi
    info "erzeuge eigene CA und Server-Zertifikat für $CERT_SANS …"
    openssl req -x509 -newkey rsa:4096 -nodes -days 3650 -subj "/CN=kontor-ca" \
        -keyout "$TLS_DIR/ca.key" -out "$TLS_DIR/ca.crt" 2>/dev/null
    openssl req -newkey rsa:2048 -nodes -subj "/CN=kontor" \
        -keyout "$TLS_DIR/server.key" -out "$TLS_DIR/server.csr" 2>/dev/null
    printf 'subjectAltName=%s\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n' \
        "$CERT_SANS" > "$TLS_DIR/server.ext"
    openssl x509 -req -in "$TLS_DIR/server.csr" -CA "$TLS_DIR/ca.crt" -CAkey "$TLS_DIR/ca.key" \
        -CAcreateserial -days "$CERT_DAYS" -out "$TLS_DIR/server.crt" -extfile "$TLS_DIR/server.ext" 2>/dev/null
    rm -f "$TLS_DIR/server.csr" "$TLS_DIR/ca.srl"
    chmod 600 "$TLS_DIR"/*.key
    info "tls/ca.crt ist das, was Clients vertrauen müssen (curl --cacert, cosmos-kontor --ca-file, AIML_WSS_CA)"
}

# Das Bootstrap-Token: einmal erzeugt, danach stabil, nur hier und in der
# Env-Datei auf dem Server — nie in der Unit (die ist für alle lesbar) und nie
# in einer Kommandozeile (`ps`).
admin_token() {
    if [[ ! -f "$TLS_DIR/admin-token" ]]; then
        head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1 > "$TLS_DIR/admin-token"
        chmod 600 "$TLS_DIR/admin-token"
        info "neues Admin-Token in tls/admin-token"
    fi
    cat "$TLS_DIR/admin-token"
}

# ── 3. Remote-Prüfung ─────────────────────────────────────────────────────────
check_remote() {
    rsh true || die "SSH nach $TARGET:$SSH_PORT schlägt fehl"
    local info_txt; info_txt=$(rsh '. /etc/os-release; echo "$PRETTY_NAME"; ldd --version | head -1; nproc; free -m | awk "/^Mem:/{print \$2\"MiB total, \"\$7\"MiB verfügbar\"}"; df -BG --output=avail / | tail -1')
    local avail; avail=$(sed -n '5p' <<<"$info_txt" | tr -dc '0-9')
    info "Server: $(sed -n '1p' <<<"$info_txt") / $(sed -n '2p' <<<"$info_txt")"
    info "        $(sed -n '3p' <<<"$info_txt") CPU, $(sed -n '4p' <<<"$info_txt"), ${avail}G frei auf /"
    [[ "${avail:-0}" -ge "$MIN_FREE_GB" ]] || die "nur ${avail}G frei, mindestens ${MIN_FREE_GB}G erwartet"
    if rsh "ss -tlnp 2>/dev/null | grep -q ':$PORT '"; then
        rsh "systemctl is-active --quiet $SERVICE" \
            && info "Port $PORT: der eigene Dienst $SERVICE läuft dort (wird neu gestartet)" \
            || die "Port $PORT ist von einem fremden Prozess belegt"
    else
        info "Port $PORT ist frei"
    fi
    rsh "command -v ufw >/dev/null && sudo -n ufw status 2>/dev/null | grep -q '^$PORT/tcp'" \
        && info "ufw: $PORT/tcp ist offen" \
        || info "⚠ ufw: $PORT/tcp nicht als offen erkannt — ggf. 'sudo ufw allow $PORT/tcp' auf dem Server"
}

# ── 4. Paket schnüren ─────────────────────────────────────────────────────────
build_stage() {
    info "Paket schnüren in $STAGE …"
    rm -rf "$STAGE"; mkdir -p "$STAGE/lib" "$STAGE/tls"
    cp -p ./kontor "$STAGE/"
    cp -p "$TLS_DIR/server.crt" "$TLS_DIR/server.key" "$STAGE/tls/"
    chmod 600 "$STAGE/tls/server.key"
    # Alle aufgelösten Bibliotheken außer dem glibc-Kern (der kommt vom Server).
    local skip='^(linux-vdso|ld-linux|libc\.so|libm\.so|libpthread|libdl\.so|librt\.so|libresolv|libutil\.so)'
    ldd ./kontor | awk '/=> \//{print $1, $3}' | sort -u | while read -r name path; do
        [[ "$name" =~ $skip ]] && continue
        cp -pL "$path" "$STAGE/lib/$name"
    done
    # Web-UI (doc/spec/web_ui.md FW-11): der Dienst sucht sie als ./ui/dist
    # relativ zu seinem Arbeitsverzeichnis, also REMOTE_DIR.  Gebaut wird sie
    # mit ui/build.sh (braucht emsdk + die wasm32-Laufzeit der venv); fehlt sie,
    # antwortet /ui/ mit 404 und der Rest laeuft unveraendert.
    if [[ -d ui/dist ]]; then
        mkdir -p "$STAGE/ui"
        cp -rp ui/dist "$STAGE/ui/dist"
        info "Web-UI mitgenommen ($(du -sh ui/dist | cut -f1), $(ls ui/dist | wc -l) Dateien)"
    else
        info "⚠ ui/dist fehlt (nicht gebaut) — /ui/ antwortet 404; eine fruehere Kopie auf dem Server bleibt unangetastet"
    fi

    cat > "$STAGE/kontor.yaml" <<YAML
# Von deploy.sh geschrieben — Änderungen hier werden beim nächsten Deploy ersetzt.
public_url: $BASE
tls:
  cert_file: $REMOTE_DIR/tls/server.crt
  key_file: $REMOTE_DIR/tls/server.key
limits:
  max_body_mb: $MAX_BODY_MB
  spool_max_mb: $SPOOL_MAX_MB
  max_connections: $MAX_CONNECTIONS
  rate_limit: { max: $RATE_MAX, window_secs: $RATE_WINDOW }
auth:
  anonymous: $ANON_ROLE
YAML
    info "Paket: $(du -sh "$STAGE" | cut -f1), $(ls "$STAGE/lib" | wc -l) Bibliotheken"
}

# ── 5. Upload ─────────────────────────────────────────────────────────────────
upload() {
    local dry=("$@")
    info "Upload nach $TARGET:$REMOTE_DIR …"
    rsh "mkdir -p '$REMOTE_DIR/data' '$REMOTE_DIR/logs'"
    # --delete gilt nur für das Paket; data/, logs/ und kontor.env sind geschützt.
    local changes
    # --partial: 300 MB über eine schmale Leitung; ein Abbruch soll nicht
    # bedeuten, dass libLLVM.so wieder bei null anfängt.
    changes=$(rsync -az --partial --delete --itemize-changes "${dry[@]}" -e "$RSYNC_SSH" \
        --filter='P data/' --filter='P logs/' --filter='P kontor.env' --filter='P ui/' \
        "$STAGE/" "$TARGET:$REMOTE_DIR/")
    local sent; sent=$(grep -E '^<f' <<<"$changes" | awk '{print $2}' || true)
    if [[ -n "$sent" ]]; then info "übertragen: $(wc -l <<<"$sent") Datei(en)"; sed 's/^/        /' <<<"$sent"
    else info "nichts zu übertragen — Server ist aktuell"; fi
    # kontor.yaml gehört ins Datenverzeichnis (dort liest kontor es).
    [[ -n "${dry[*]}" ]] || rsh "cp '$REMOTE_DIR/kontor.yaml' '$REMOTE_DIR/data/kontor.yaml'"
}

# ── 6. Geheimnis + Unit ───────────────────────────────────────────────────────
install_service() {
    local token; token=$(admin_token)
    # Haette den Fehler oben sofort gezeigt: was kein 64-stelliges Hex ist, ist
    # kein Token, und ein falsches Bootstrap-Token ist ein offenes Konto.
    [[ "$token" =~ ^[0-9a-f]{64}$ ]] || die "Admin-Token hat nicht die Form von 64 Hex-Zeichen (${#token} Zeichen) — tls/admin-token prüfen"
    # Das Token geht über stdin, nicht über die Kommandozeile.
    printf 'KONTOR_ADMIN_TOKEN=%s\n' "$token" | \
        rsh "umask 077; cat > '$REMOTE_DIR/kontor.env'; chmod 600 '$REMOTE_DIR/kontor.env'"
    local unit="/etc/systemd/system/$SERVICE.service"
    rsh "cat > /tmp/$SERVICE.service" <<UNIT
[Unit]
Description=kontor artifact repository
After=network-online.target
Wants=network-online.target

[Service]
WorkingDirectory=$REMOTE_DIR
EnvironmentFile=$REMOTE_DIR/kontor.env
Environment=LD_LIBRARY_PATH=$REMOTE_DIR/lib
ExecStart=$REMOTE_DIR/kontor $PORT $REMOTE_DIR/data
StandardOutput=append:$REMOTE_DIR/logs/kontor.log
StandardError=append:$REMOTE_DIR/logs/kontor.log
Restart=on-failure
RestartSec=2
NoNewPrivileges=yes
User=$SERVER_USER

[Install]
WantedBy=multi-user.target
UNIT
    rsht "sudo install -m 644 /tmp/$SERVICE.service $unit && rm -f /tmp/$SERVICE.service \
          && sudo systemctl daemon-reload && sudo systemctl enable --now $SERVICE \
          && sudo systemctl restart $SERVICE"
    info "Unit $SERVICE installiert und gestartet"
}

# ── 7. Prüfen (von hier aus, gegen die eigene CA) ─────────────────────────────
verify() {
    local ca="$TLS_DIR/ca.crt"
    [[ -f "$ca" ]] || die "tls/ca.crt fehlt — ohne CA ist nichts zu prüfen"
    local code
    for _ in $(seq 1 30); do
        code=$(curl -s --cacert "$ca" -o /dev/null -w '%{http_code}' "$BASE/api/v1/health" || true)
        [[ "$code" == "200" ]] && break
        sleep 1
    done
    [[ "$code" == "200" ]] || { rsh "tail -20 '$REMOTE_DIR/logs/kontor.log'" || true; die "health über $BASE antwortet nicht (zuletzt '$code')"; }
    info "✓ $BASE/api/v1/health → 200 (Zertifikat gegen tls/ca.crt geprüft, ohne Domainnamen)"
    local anon; anon=$(curl -s --cacert "$ca" -o /dev/null -w '%{http_code}' "$BASE/api/v1/graph" || true)
    info "  anonym /api/v1/graph → $anon (401 erwartet, solange auth.anonymous=none)"
    local v2; v2=$(curl -s --cacert "$ca" -o /dev/null -w '%{http_code}' "$BASE/v2/" || true)
    info "  Registry /v2/ → $v2 (401 mit Basic-Challenge ist richtig)"
    local plain; plain=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://$SERVER_HOST:$PORT/api/v1/health" || true)
    info "  Klartext auf demselben Port → '${plain:-000}' (000 = abgewiesen, so soll es sein)"
    local tok; tok=$(cat "$TLS_DIR/admin-token" 2>/dev/null || true)
    if [[ -n "$tok" ]]; then
        local who; who=$(curl -s --cacert "$ca" -H "Authorization: Bearer $tok" "$BASE/api/v1/whoami" || true)
        info "  whoami mit Admin-Token: $who"
    fi
    info "Clients brauchen: curl --cacert $TLS_DIR/ca.crt   |   cosmos-kontor --ca-file $TLS_DIR/ca.crt   |   AIML_WSS_CA=$TLS_DIR/ca.crt"
}

remove_service() {
    rsht "sudo systemctl disable --now $SERVICE 2>/dev/null; sudo rm -f /etc/systemd/system/$SERVICE.service; sudo systemctl daemon-reload; echo entfernt"
    info "Dienst entfernt. $REMOTE_DIR/data bleibt liegen (von Hand löschen, wenn gewollt)."
}

case "$MODE" in
    --check)   check_local; make_certs; check_remote ;;
    --dry-run) check_local; make_certs; check_remote; build_stage; upload --dry-run ;;
    --verify)  verify ;;
    --remove)  remove_service ;;
    deploy)    check_local; make_certs; check_remote; build_stage; upload; install_service; verify ;;
    *)         die "unbekannter Modus '$MODE' (--check, --dry-run, --verify, --remove)" ;;
esac
