#!/usr/bin/env bash
#
# backup_data.sh — fetch the repository from the server to here.
#
# kontor's `data/` is the only place that holds the published artifacts, the
# manifests, the accounts and the webhook deliveries. `deploy.sh` protects it
# when delivering, but none of it survives losing the machine. This script
# pulls it OUT.
#
# Needed locally: rsync, ssh.  Remote: read access only; without
# --stop-service the script changes nothing on the server.
#
# Usage:
#   ./backup_data.sh                 # backup into $DEST_ROOT/<time>/
#   ./backup_data.sh --dry-run       # only show what would come
#   ./backup_data.sh --stop-service   # stop the service briefly → guaranteed consistent
#   ./backup_data.sh --list          # list existing backups
#
# ╔══════════════════════════════════════════════════════════════════════════╗
# ║ CONFIG                                                                    ║
# ╚══════════════════════════════════════════════════════════════════════════╝
SERVER_HOST="${KONTOR_HOST:-151.80.143.81}"
SERVER_USER="${KONTOR_USER:-ubuntu}"
SSH_PORT="${KONTOR_SSH_PORT:-22}"
SSH_KEY="${KONTOR_SSH_KEY:-}"
REMOTE_DIR="${KONTOR_REMOTE_DIR:-}"      # empty = /home/<user>/kontor
SERVICE="${KONTOR_SERVICE:-kontor-server}"

# Deliberately OUTSIDE the repo: a copy of the repository does not belong in
# the working tree (and tls/ is git-ignored, data/ copies would not be).
DEST_ROOT="${KONTOR_BACKUP_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/kontor_backups}"
KEEP=10                                   # beyond this only report, never delete

# ╔══════════════════════════════════════════════════════════════════════════╗
# ║ DO NOT CHANGE ANYTHING BELOW                                              ║
# ╚══════════════════════════════════════════════════════════════════════════╝
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

die()  { echo "[backup] ERROR: $*" >&2; exit 1; }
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
        *)             die "unknown option '$arg' (--help)" ;;
    esac
done

command -v rsync >/dev/null || die "rsync is missing (sudo apt install rsync)"
REMOTE_DIR="${REMOTE_DIR:-/home/$SERVER_USER/kontor}"
SSH_MUX=(-o ControlMaster=auto -o "ControlPath=$HOME/.ssh/kontor-bk-%r@%h:%p" -o ControlPersist=5m)
SSH_OPTS=(-p "$SSH_PORT" -o ConnectTimeout=15 -o ServerAliveInterval=30 -o BatchMode=yes "${SSH_MUX[@]}")
[[ -n "$SSH_KEY" ]] && SSH_OPTS+=(-i "$SSH_KEY")
TARGET="$SERVER_USER@$SERVER_HOST"
rsh() { ssh "${SSH_OPTS[@]}" "$TARGET" "$@"; }

TS="$(date +%Y%m%d_%H%M%S)"
DEST="$DEST_ROOT/$TS"
LOG_DIR="$DEST_ROOT/logs"; LOG="$LOG_DIR/backup_$TS.log"

# ── 1. reachable, present, enough space ───────────────────────────────────────
rsh true >/dev/null 2>&1 || die "no SSH connection to $TARGET:$SSH_PORT"
rsh "test -d '$REMOTE_DIR/data'" || die "$REMOTE_DIR/data is missing on the server"
NEED_KB="$(rsh "du -sk '$REMOTE_DIR/data' | awk '{print \$1}'")"
mkdir -p "$DEST_ROOT" "$LOG_DIR" || die "cannot create $DEST_ROOT"
FREE_KB="$(df -Pk "$DEST_ROOT" | awk 'NR==2 {print $4}')"
info "on the server: $((NEED_KB/1024)) MB, free here: $((FREE_KB/1024)) MB"
(( FREE_KB > NEED_KB + 102400 )) || die "not enough space"

if [[ "$DRY_RUN" == "yes" ]]; then
    info "--dry-run: would fetch into $DEST"
    rsync -a --dry-run --stats -e "ssh ${SSH_OPTS[*]}" "$TARGET:$REMOTE_DIR/data" "$DEST_ROOT/" 2>&1 | tail -6
    exit 0
fi

# ── 2. optional: stop the service ─────────────────────────────────────────────
# The blob files are written with temp+rename, so an abort leaves no half
# record (README "Storage"). But the copy is truly ONE point in time only with
# the service stopped; that costs downtime, so it is not the default.
restart_service() {
    [[ "$STOP_SERVICE" == "yes" ]] || return 0
    info "starting the service again"
    rsh "sudo systemctl start $SERVICE" || echo "[backup] WARNING: $SERVICE not started, please check!" >&2
}
if [[ "$STOP_SERVICE" == "yes" ]]; then
    info "stopping the service ($SERVICE)"
    rsh "sudo systemctl stop $SERVICE" || die "could not stop $SERVICE"
    trap restart_service EXIT INT TERM
fi

# ── 3. fetch ──────────────────────────────────────────────────────────────────
info "fetching into $DEST"
mkdir -p "$DEST"
rsync -a --partial --info=stats2 -e "ssh ${SSH_OPTS[*]}" "$TARGET:$REMOTE_DIR/data" "$DEST/" >"$LOG" 2>&1
RC=$?
restart_service; trap - EXIT INT TERM
(( RC == 0 )) || { tail -10 "$LOG" >&2; die "rsync ended with $RC (log: $LOG)"; }

# ── 4. check ──────────────────────────────────────────────────────────────────
# A backup nobody checked is a hope: same file count, same bytes. tmp/ is
# left out; it holds spool files of running requests, which may change while
# the copy runs.
r_n="$(rsh "find '$REMOTE_DIR/data' -type f -not -path '*/tmp/*' | wc -l")"
r_b="$(rsh "find '$REMOTE_DIR/data' -type f -not -path '*/tmp/*' -printf '%s\n' | awk '{s+=\$1} END {print s+0}'")"
l_n="$(find "$DEST/data" -type f -not -path '*/tmp/*' | wc -l)"
l_b="$(find "$DEST/data" -type f -not -path '*/tmp/*' -printf '%s\n' | awk '{s+=$1} END {print s+0}')"
if [[ "$r_n" == "$l_n" && "$r_b" == "$l_b" ]]; then
    info "ok: $l_n files, $l_b bytes, backup in $DEST"
else
    info "⚠ mismatch: server $r_n files/$r_b bytes, copy $l_n/$l_b"
    info "  (with the service running something may have been published meanwhile; repeat with --stop-service)"
fi

COUNT="$(ls -1 "$DEST_ROOT" | grep -cv '^logs$')"
(( COUNT > KEEP )) && info "$COUNT backups in $DEST_ROOT; please clean up those older than the last $KEEP yourself"
exit 0
