#!/usr/bin/env bash
#
# backup_data.sh — das Repository vom Server hierher holen.
#
# kontors `data/` ist der einzige Ort, an dem die veröffentlichten Artefakte,
# die Manifeste, die Konten und die Webhook-Zustellungen stehen. `deploy.sh`
# schützt es beim Ausliefern, aber nichts davon überlebt den Verlust der
# Maschine. Dieses Skript zieht es nach AUSSEN.
#
# Lokal nötig: rsync, ssh.  Remote: nur Lesezugriff — ohne --stop-service
# verändert das Skript auf dem Server nichts.
#
# Benutzung:
#   ./backup_data.sh                 # Sicherung nach $DEST_ROOT/<zeit>/
#   ./backup_data.sh --dry-run       # nur zeigen, was käme
#   ./backup_data.sh --stop-service   # Dienst kurz anhalten → garantiert konsistent
#   ./backup_data.sh --list          # vorhandene Sicherungen auflisten
#
# ╔══════════════════════════════════════════════════════════════════════════╗
# ║ CONFIG                                                                    ║
# ╚══════════════════════════════════════════════════════════════════════════╝
SERVER_HOST="${KONTOR_HOST:-151.80.143.81}"
SERVER_USER="${KONTOR_USER:-ubuntu}"
SSH_PORT="${KONTOR_SSH_PORT:-22}"
SSH_KEY="${KONTOR_SSH_KEY:-}"
REMOTE_DIR="${KONTOR_REMOTE_DIR:-}"      # leer = /home/<user>/kontor
SERVICE="${KONTOR_SERVICE:-kontor}"

# Absichtlich AUSSERHALB des Repos: eine Kopie des Repositories gehört nicht in
# den Arbeitsbaum (und tls/ ist git-ignoriert, data/-Kopien wären es nicht).
DEST_ROOT="${KONTOR_BACKUP_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/kontor_backups}"
KEEP=10                                   # darüber hinaus nur melden, nicht löschen

# ╔══════════════════════════════════════════════════════════════════════════╗
# ║ AB HIER NICHTS ÄNDERN                                                     ║
# ╚══════════════════════════════════════════════════════════════════════════╝
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

die()  { echo "[backup] FEHLER: $*" >&2; exit 1; }
info() { echo "[backup] $*"; }

DRY_RUN="no"; STOP_SERVICE="no"
for arg in "$@"; do
    case "$arg" in
        --dry-run)     DRY_RUN="yes" ;;
        --stop-service) STOP_SERVICE="yes" ;;
        --list)        ls -1t "$DEST_ROOT" 2>/dev/null | grep -v '^logs$' | while read -r d; do
                           printf "  %-20s %s\n" "$d" "$(du -sh "$DEST_ROOT/$d" 2>/dev/null | cut -f1)"
                       done; exit 0 ;;
        -h|--help)     sed -n '2,18p' "$0" | sed 's/^# \?//'; exit 0 ;;
        *)             die "unbekannte Option '$arg' (--help)" ;;
    esac
done

command -v rsync >/dev/null || die "rsync fehlt (sudo apt install rsync)"
REMOTE_DIR="${REMOTE_DIR:-/home/$SERVER_USER/kontor}"
SSH_MUX=(-o ControlMaster=auto -o "ControlPath=$HOME/.ssh/kontor-bk-%r@%h:%p" -o ControlPersist=5m)
SSH_OPTS=(-p "$SSH_PORT" -o ConnectTimeout=15 -o ServerAliveInterval=30 -o BatchMode=yes "${SSH_MUX[@]}")
[[ -n "$SSH_KEY" ]] && SSH_OPTS+=(-i "$SSH_KEY")
TARGET="$SERVER_USER@$SERVER_HOST"
rsh() { ssh "${SSH_OPTS[@]}" "$TARGET" "$@"; }

TS="$(date +%Y%m%d_%H%M%S)"
DEST="$DEST_ROOT/$TS"
LOG_DIR="$DEST_ROOT/logs"; LOG="$LOG_DIR/backup_$TS.log"

# ── 1. erreichbar, vorhanden, genug Platz ─────────────────────────────────────
rsh true >/dev/null 2>&1 || die "keine SSH-Verbindung zu $TARGET:$SSH_PORT"
rsh "test -d '$REMOTE_DIR/data'" || die "$REMOTE_DIR/data fehlt auf dem Server"
NEED_KB="$(rsh "du -sk '$REMOTE_DIR/data' | awk '{print \$1}'")"
mkdir -p "$DEST_ROOT" "$LOG_DIR" || die "kann $DEST_ROOT nicht anlegen"
FREE_KB="$(df -Pk "$DEST_ROOT" | awk 'NR==2 {print $4}')"
info "auf dem Server: $((NEED_KB/1024)) MB, hier frei: $((FREE_KB/1024)) MB"
(( FREE_KB > NEED_KB + 102400 )) || die "zu wenig Platz"

if [[ "$DRY_RUN" == "yes" ]]; then
    info "--dry-run: würde nach $DEST holen"
    rsync -a --dry-run --stats -e "ssh ${SSH_OPTS[*]}" "$TARGET:$REMOTE_DIR/data" "$DEST_ROOT/" 2>&1 | tail -6
    exit 0
fi

# ── 2. optional: Dienst anhalten ──────────────────────────────────────────────
# Die Blob-Dateien sind per temp+rename geschrieben, ein Abbruch hinterlässt
# also keinen halben Satz (README „Storage"). Wirklich EIN Zeitpunkt ist die
# Kopie aber nur bei angehaltenem Dienst — das kostet Ausfallzeit, darum nicht
# voreingestellt.
restart_service() {
    [[ "$STOP_SERVICE" == "yes" ]] || return 0
    info "Dienst wieder starten"
    rsh "sudo systemctl start $SERVICE" || echo "[backup] WARNUNG: $SERVICE nicht gestartet — bitte prüfen!" >&2
}
if [[ "$STOP_SERVICE" == "yes" ]]; then
    info "Dienst anhalten ($SERVICE)"
    rsh "sudo systemctl stop $SERVICE" || die "konnte $SERVICE nicht anhalten"
    trap restart_service EXIT INT TERM
fi

# ── 3. holen ──────────────────────────────────────────────────────────────────
info "hole nach $DEST"
mkdir -p "$DEST"
rsync -a --partial --info=stats2 -e "ssh ${SSH_OPTS[*]}" "$TARGET:$REMOTE_DIR/data" "$DEST/" >"$LOG" 2>&1
RC=$?
restart_service; trap - EXIT INT TERM
(( RC == 0 )) || { tail -10 "$LOG" >&2; die "rsync endete mit $RC (Log: $LOG)"; }

# ── 4. prüfen ─────────────────────────────────────────────────────────────────
# Eine Sicherung, die man nicht geprüft hat, ist eine Hoffnung: gleiche
# Dateizahl, gleiche Bytes. tmp/ bleibt außen vor — darin liegen Spool-Dateien
# laufender Anfragen, die sich während der Kopie ändern dürfen.
r_n="$(rsh "find '$REMOTE_DIR/data' -type f -not -path '*/tmp/*' | wc -l")"
r_b="$(rsh "find '$REMOTE_DIR/data' -type f -not -path '*/tmp/*' -printf '%s\n' | awk '{s+=\$1} END {print s+0}'")"
l_n="$(find "$DEST/data" -type f -not -path '*/tmp/*' | wc -l)"
l_b="$(find "$DEST/data" -type f -not -path '*/tmp/*' -printf '%s\n' | awk '{s+=$1} END {print s+0}')"
if [[ "$r_n" == "$l_n" && "$r_b" == "$l_b" ]]; then
    info "ok: $l_n Dateien, $l_b Bytes — Sicherung in $DEST"
else
    info "⚠ Abweichung: Server $r_n Dateien/$r_b Bytes, Kopie $l_n/$l_b"
    info "  (bei laufendem Dienst kann zwischendurch veröffentlicht worden sein; mit --stop-service wiederholen)"
fi

COUNT="$(ls -1 "$DEST_ROOT" | grep -cv '^logs$')"
(( COUNT > KEEP )) && info "$COUNT Sicherungen in $DEST_ROOT — älter als die letzten $KEEP bitte selbst aufräumen"
exit 0
