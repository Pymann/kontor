#!/usr/bin/env bash
#
# deploy.sh — put kontor on a server over SSH (HTTPS, own CA, no domain).
#
# Local:  bundle the package (kontor + every needed .so except the glibc core),
#         on the first run create an own CA and a server certificate with an IP
#         SAN (tls/, stays local; the CA is what clients trust).
# Remote: upload the package with rsync, write kontor.yaml and a secret env file,
#         install the systemd unit and (re)start the service.  Touches nothing
#         outside REMOTE_DIR; data/ is never overwritten.
#
# Usage:
#   ./deploy.sh --check      check only (local, SSH, remote system), change nothing
#   ./deploy.sh --dry-run    bundle the package + rsync dry run, server unchanged
#   ./deploy.sh              deliver and start
#   ./deploy.sh --verify     only check the running service from here
#   ./deploy.sh --remove     stop the service and remove the unit (data/ stays)
#
# Local requirements: a built ./kontor (exodus build), ssh, rsync, openssl.
# Remote: Ubuntu/Debian with sudo, the same or a newer glibc than locally.
set -euo pipefail

# ╔══════════════════════════════════════════════════════════════════════════╗
# ║ CONFIG                                                                    ║
# ╚══════════════════════════════════════════════════════════════════════════╝
SERVER_HOST="${KONTOR_HOST:-151.80.143.81}"   # IP or host name (SSH target)
SERVER_USER="${KONTOR_USER:-ubuntu}"          # login user, needs sudo
SSH_PORT="${KONTOR_SSH_PORT:-22}"
SSH_KEY="${KONTOR_SSH_KEY:-}"                 # empty = ssh default/ssh-agent
REMOTE_DIR="${KONTOR_REMOTE_DIR:-}"           # empty = /home/<user>/kontor
PORT="${KONTOR_PORT:-8443}"                   # ufw must have it open
SERVICE="${KONTOR_SERVICE:-kontor}"           # systemd unit name

# Certificate: the IP is the name kontor is reached under.  The DNS name is in
# it as a precaution, so the same certificate keeps working once there is an
# A record (aiml spec/32_2 §2.1: IP literals are checked against the iPAddress
# SAN, names against the DNS entries).
CERT_SANS="${KONTOR_CERT_SANS:-IP:151.80.143.81,DNS:kontor.datacreatures.net}"
CERT_DAYS="${KONTOR_CERT_DAYS:-825}"

# Limits (kontor README, "TLS and limits"), sized for a small disk.
MAX_BODY_MB="${KONTOR_MAX_BODY_MB:-512}"
SPOOL_MAX_MB="${KONTOR_SPOOL_MAX_MB:-512}"
MAX_CONNECTIONS="${KONTOR_MAX_CONNECTIONS:-32}"
RATE_MAX="${KONTOR_RATE_MAX:-600}"            # connections per IP ...
RATE_WINDOW="${KONTOR_RATE_WINDOW:-60}"       # ... in this window (s)
ANON_ROLE="${KONTOR_ANON_ROLE:-none}"         # "none" = nothing without signing in
MIN_FREE_GB="${KONTOR_MIN_FREE_GB:-5}"

# ╔══════════════════════════════════════════════════════════════════════════╗
# ║ DO NOT CHANGE ANYTHING BELOW                                              ║
# ╚══════════════════════════════════════════════════════════════════════════╝
MODE="${1:-deploy}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"
STAGE="$SCRIPT_DIR/out/deploy_stage"
TLS_DIR="$SCRIPT_DIR/tls"
REMOTE_DIR="${REMOTE_DIR:-/home/$SERVER_USER/kontor}"
TARGET="$SERVER_USER@$SERVER_HOST"
BASE="https://$SERVER_HOST:$PORT"

die()  { echo "[deploy] ERROR: $*" >&2; exit 1; }
# Both to stderr: admin_token() returns the token on STDOUT, and a message on
# the same channel ended up in the token.  That is exactly what happened
# (2026-11-24): the bootstrap token of the first instance was the message text.
info() { echo "[deploy] $*" >&2; }

# One SSH connection for everything (ssh AND rsync): this server has blocked
# many connections in quick succession before.
SSH_MUX=(-o ControlMaster=auto -o "ControlPath=$HOME/.ssh/kontor-%r@%h:%p" -o ControlPersist=5m)
SSH_OPTS=(-p "$SSH_PORT" -o ServerAliveInterval=30 -o ConnectTimeout=20 "${SSH_MUX[@]}")
[[ -n "$SSH_KEY" ]] && SSH_OPTS+=(-i "$SSH_KEY")
rsh()  { ssh "${SSH_OPTS[@]}" "$TARGET" "$@"; }
rsht() { ssh -t "${SSH_OPTS[@]}" "$TARGET" "$@"; }
RSYNC_SSH="ssh ${SSH_OPTS[*]}"

# ── 1. local requirements ─────────────────────────────────────────────────────
check_local() {
    command -v rsync  >/dev/null || die "rsync is missing (sudo apt install rsync)"
    command -v openssl >/dev/null || die "openssl is missing"
    [[ -x ./kontor ]] || die "./kontor is missing; build it first: . <venv>/env && exodus build"
    local missing; missing=$(ldd ./kontor | grep 'not found' || true)
    [[ -z "$missing" ]] || die "libraries missing locally:\n$missing"
    info "local ok: ./kontor $(stat -c %y ./kontor | cut -d. -f1), $(ldd ./kontor | grep -c '=> /') libraries"
}

# ── 2. CA + server certificate (once; reused afterwards) ──────────────────────
make_certs() {
    mkdir -p "$TLS_DIR"; chmod 700 "$TLS_DIR"
    if [[ -f "$TLS_DIR/server.crt" && -f "$TLS_DIR/ca.crt" ]]; then
        local ends; ends=$(openssl x509 -in "$TLS_DIR/server.crt" -noout -enddate | cut -d= -f2)
        info "certificates present (server certificate valid until $ends), unchanged"
        return 0
    fi
    info "creating an own CA and a server certificate for $CERT_SANS ..."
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
    info "tls/ca.crt is what clients have to trust (curl --cacert, cosmos-kontor --ca-file, AIML_WSS_CA)"
}

# The bootstrap token: created once, stable afterwards, only here and in the
# env file on the server; never in the unit (readable by everyone) and never
# on a command line (`ps`).
admin_token() {
    if [[ ! -f "$TLS_DIR/admin-token" ]]; then
        head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1 > "$TLS_DIR/admin-token"
        chmod 600 "$TLS_DIR/admin-token"
        info "new admin token in tls/admin-token"
    fi
    cat "$TLS_DIR/admin-token"
}

# ── 3. remote check ───────────────────────────────────────────────────────────
check_remote() {
    rsh true || die "SSH to $TARGET:$SSH_PORT fails"
    local info_txt; info_txt=$(rsh '. /etc/os-release; echo "$PRETTY_NAME"; ldd --version | head -1; nproc; free -m | awk "/^Mem:/{print \$2\"MiB total, \"\$7\"MiB available\"}"; df -BG --output=avail / | tail -1')
    local avail; avail=$(sed -n '5p' <<<"$info_txt" | tr -dc '0-9')
    info "Server: $(sed -n '1p' <<<"$info_txt") / $(sed -n '2p' <<<"$info_txt")"
    info "        $(sed -n '3p' <<<"$info_txt") CPU, $(sed -n '4p' <<<"$info_txt"), ${avail}G free on /"
    [[ "${avail:-0}" -ge "$MIN_FREE_GB" ]] || die "only ${avail}G free, expected at least ${MIN_FREE_GB}G"
    if rsh "ss -tlnp 2>/dev/null | grep -q ':$PORT '"; then
        rsh "systemctl is-active --quiet $SERVICE" \
            && info "port $PORT: our own service $SERVICE runs there (it will be restarted)" \
            || die "port $PORT is taken by another process"
    else
        info "port $PORT is free"
    fi
    rsh "command -v ufw >/dev/null && sudo -n ufw status 2>/dev/null | grep -q '^$PORT/tcp'" \
        && info "ufw: $PORT/tcp is open" \
        || info "⚠ ufw: $PORT/tcp not seen as open; if needed run 'sudo ufw allow $PORT/tcp' on the server"
}

# ── 4. bundle the package ─────────────────────────────────────────────────────
build_stage() {
    info "bundling the package in $STAGE ..."
    rm -rf "$STAGE"; mkdir -p "$STAGE/lib" "$STAGE/tls"
    cp -p ./kontor "$STAGE/"
    cp -p "$TLS_DIR/server.crt" "$TLS_DIR/server.key" "$STAGE/tls/"
    chmod 600 "$STAGE/tls/server.key"
    # Every resolved library except the glibc core (that comes from the server).
    local skip='^(linux-vdso|ld-linux|libc\.so|libm\.so|libpthread|libdl\.so|librt\.so|libresolv|libutil\.so)'
    ldd ./kontor | awk '/=> \//{print $1, $3}' | sort -u | while read -r name path; do
        [[ "$name" =~ $skip ]] && continue
        cp -pL "$path" "$STAGE/lib/$name"
    done
    # Web UI (doc/spec/web_ui.md FW-11): the service looks for it as ./ui/dist
    # relative to its working directory, i.e. REMOTE_DIR.  It is built with
    # ui/build.sh (needs emsdk + the venv's wasm32 runtime); without it /ui/
    # answers 404 and everything else runs unchanged.
    if [[ -d ui/dist ]]; then
        mkdir -p "$STAGE/ui"
        cp -rp ui/dist "$STAGE/ui/dist"
        info "web UI included ($(du -sh ui/dist | cut -f1), $(ls ui/dist | wc -l) files)"
    else
        info "⚠ ui/dist is missing (not built): /ui/ answers 404; an earlier copy on the server stays untouched"
    fi

    cat > "$STAGE/kontor.yaml" <<YAML
# Written by deploy.sh; changes here are replaced on the next deploy.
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
    info "package: $(du -sh "$STAGE" | cut -f1), $(ls "$STAGE/lib" | wc -l) libraries"
}

# ── 5. Upload ─────────────────────────────────────────────────────────────────
upload() {
    local dry=("$@")
    info "uploading to $TARGET:$REMOTE_DIR ..."
    rsh "mkdir -p '$REMOTE_DIR/data' '$REMOTE_DIR/logs'"
    # --delete applies to the package only; data/, logs/ and kontor.env are protected.
    local changes
    # --partial: 300 MB over a thin line; an abort should not mean that
    # libLLVM.so starts from zero again.
    changes=$(rsync -az --partial --delete --itemize-changes "${dry[@]}" -e "$RSYNC_SSH" \
        --filter='P data/' --filter='P logs/' --filter='P kontor.env' --filter='P ui/' \
        "$STAGE/" "$TARGET:$REMOTE_DIR/")
    local sent; sent=$(grep -E '^<f' <<<"$changes" | awk '{print $2}' || true)
    if [[ -n "$sent" ]]; then info "transferred: $(wc -l <<<"$sent") file(s)"; sed 's/^/        /' <<<"$sent"
    else info "nothing to transfer, the server is up to date"; fi
    # kontor.yaml belongs in the data directory (kontor reads it there).
    [[ -n "${dry[*]}" ]] || rsh "cp '$REMOTE_DIR/kontor.yaml' '$REMOTE_DIR/data/kontor.yaml'"
}

# ── 6. secret + unit ──────────────────────────────────────────────────────────
install_service() {
    local token; token=$(admin_token)
    # Would have shown the bug above at once: what is not 64 hex digits is no
    # token, and a wrong bootstrap token is an open account.
    [[ "$token" =~ ^[0-9a-f]{64}$ ]] || die "the admin token is not 64 hex characters (${#token} characters); check tls/admin-token"
    # The token goes over stdin, not over the command line.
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
    info "unit $SERVICE installed and started"
}

# ── 7. check (from here, against the own CA) ──────────────────────────────────
verify() {
    local ca="$TLS_DIR/ca.crt"
    [[ -f "$ca" ]] || die "tls/ca.crt is missing; without the CA there is nothing to check"
    local code
    for _ in $(seq 1 30); do
        code=$(curl -s --cacert "$ca" -o /dev/null -w '%{http_code}' "$BASE/api/v1/health" || true)
        [[ "$code" == "200" ]] && break
        sleep 1
    done
    [[ "$code" == "200" ]] || { rsh "tail -20 '$REMOTE_DIR/logs/kontor.log'" || true; die "health at $BASE does not answer (last '$code')"; }
    info "✓ $BASE/api/v1/health → 200 (certificate checked against tls/ca.crt, without a domain name)"
    local anon; anon=$(curl -s --cacert "$ca" -o /dev/null -w '%{http_code}' "$BASE/api/v1/graph" || true)
    info "  anonymous /api/v1/graph → $anon (401 expected while auth.anonymous=none)"
    local v2; v2=$(curl -s --cacert "$ca" -o /dev/null -w '%{http_code}' "$BASE/v2/" || true)
    info "  registry /v2/ → $v2 (401 with a Basic challenge is right)"
    local plain; plain=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://$SERVER_HOST:$PORT/api/v1/health" || true)
    info "  plain text on the same port → '${plain:-000}' (000 = refused, as it should be)"
    local tok; tok=$(cat "$TLS_DIR/admin-token" 2>/dev/null || true)
    if [[ -n "$tok" ]]; then
        local who; who=$(curl -s --cacert "$ca" -H "Authorization: Bearer $tok" "$BASE/api/v1/whoami" || true)
        info "  whoami with the admin token: $who"
    fi
    info "clients need: curl --cacert $TLS_DIR/ca.crt   |   cosmos-kontor --ca-file $TLS_DIR/ca.crt   |   AIML_WSS_CA=$TLS_DIR/ca.crt"
}

remove_service() {
    rsht "sudo systemctl disable --now $SERVICE 2>/dev/null; sudo rm -f /etc/systemd/system/$SERVICE.service; sudo systemctl daemon-reload; echo removed"
    info "service removed. $REMOTE_DIR/data stays (delete it by hand if wanted)."
}

case "$MODE" in
    --check)   check_local; make_certs; check_remote ;;
    --dry-run) check_local; make_certs; check_remote; build_stage; upload --dry-run ;;
    --verify)  verify ;;
    --remove)  remove_service ;;
    deploy)    check_local; make_certs; check_remote; build_stage; upload; install_service; verify ;;
    *)         die "unknown mode '$MODE' (--check, --dry-run, --verify, --remove)" ;;
esac
