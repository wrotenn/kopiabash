#!/bin/bash
set -euo pipefail
IFS=$'\n\t'

source "$(dirname "$0")/backup.conf"

mkdir -p "$LOG_DIR"

case "$BACKUP_PERIOD" in
  day)   PERIOD_NAME=$(date +"%Y-%m-%d") ;;
  week)  PERIOD_NAME=$(date +"%Y-week-%V") ;;
  month) PERIOD_NAME=$(date +"%Y-%m") ;;
esac

LOG_FILE="$LOG_DIR/$PERIOD_NAME.log"

log() {
  echo "$(date '+%Y-%m-%d %H:%M:%S') $1" | tee -a "$LOG_FILE"
}

# ===== LOCK =====
if [[ -f "$LOCK_FILE" ]]; then
  log "Skrypt już działa – koniec."
  exit 1
fi
touch "$LOCK_FILE"
trap 'rm -f "$LOCK_FILE"' EXIT

log "START BACKUPU"

# ===== PODSTAWY =====
mkdir -p "$LOCAL_BACKUP_BASE" "$ARCHIVE_DIR" "$TEMP_DIR"

ping -c 1 "$REMOTE_HOST" &>/dev/null || { log "Host niedostępny"; exit 1; }

FREE=$(df -Pm "$LOCAL_BACKUP_BASE" | awk 'NR==2 {print $4}')
(( FREE < MIN_FREE_SPACE_MB )) && { log "Brak miejsca"; exit 1; }

# ===== STRUKTURA OKRESU =====
PERIOD_DIR="$LOCAL_BACKUP_BASE/miesiac_$PERIOD_NAME"
RES_DIR="$PERIOD_DIR/zasoby_archiwalne"
GIT_DIR="$PERIOD_DIR/repozytoria"

mkdir -p "$RES_DIR" "$GIT_DIR"

REQUIRED_SPACE=$(du -s "${SOURCE_DIRS[@]}" | awk '{sum+=$1} END{print sum}')
AVAILABLE_SPACE=$(df "$LOCAL_BACKUP_BASE" | tail -1 | awk '{print $4}')
if (( AVAILABLE_SPACE < REQUIRED_SPACE )); then
    log "Za mało miejsca na dysku!"
    rm -f "$LOCK_FILE"
    exit 1
fi

# ===== GIT  =====
log "Rozpoczynamy przeszukiwanie repozytoriów Git w katalogach źródłowych"

mkdir -p "$GIT_DIR"

for SRC in "${SOURCE_DIRS[@]}"; do
    # Przeszukiwanie katalogów w poszukiwaniu repozytoriów Git
    while IFS= read -r GIT_PATH; do
        REPO_DIR=$(dirname "$GIT_PATH")
        REPO_NAME="$(basename "$REPO_DIR").git"
        DEST="$GIT_DIR/$REPO_NAME"

        # Jeżeli repozytorium nie zostało jeszcze sklonowane
        if [[ ! -d "$DEST" ]]; then
            log "CLONE $REPO_DIR -> $DEST"
            git clone --mirror "$REPO_DIR" "$DEST"
        else
            log "FETCH $REPO_DIR -> $DEST"
            git --git-dir="$DEST" fetch --all
        fi
    done < <(find "$SRC" -type d -name ".git" -not -path "$PERIOD_DIR/*" -prune 2>/dev/null)
done

# ===== RSYNC KATALOGÓW =====
for SRC in "${SOURCE_DIRS[@]}"; do
  NAME=$(basename "$SRC" | tr ' ' '_')
  log "RSYNC $SRC"
  rsync -a --delete \
    --exclude-from="$EXCLUDE_FILE" \
    "$SRC/" "$RES_DIR/$NAME/"
done

# ===== ARCHIWIZACJA STARYCH OKRESÓW =====
for DIR in "$LOCAL_BACKUP_BASE"/miesiac_*; do
  [[ "$DIR" == "$PERIOD_DIR" ]] && continue
  [[ "$DIR" == "$ARCHIVE_DIR" ]] && continue

  BASE=$(basename "$DIR")
  TAR="$ARCHIVE_DIR/$BASE.tar.gz"

  if [[ ! -f "$TAR" ]]; then
    log "ARCHIWUM $BASE"
    tar -czf "$TAR" -C "$LOCAL_BACKUP_BASE" "$BASE"
    rm -rf "$DIR"
  fi
done

# ===== SPRAWDZENIE HOSTA ZDALNEGO =====
log "Sprawdzanie dostępności hosta zdalnego i praw zapisu"

# Ping najpierw
ping -c 1 "$REMOTE_HOST" &>/dev/null
if [[ $? -ne 0 ]]; then
    log "Host $REMOTE_HOST nieosiągalny (ping)"
    exit 1
fi

# Test połączenia SSH i prawa zapisu
TEST_FILE="$REMOTE_DIR/.backup_testfile"
ssh "$REMOTE_USER@$REMOTE_HOST" "mkdir -p '$REMOTE_DIR' && touch '$TEST_FILE'" 2>/dev/null
if [[ $? -ne 0 ]]; then
    log "Nie można utworzyć pliku testowego na $REMOTE_HOST:$REMOTE_DIR"
    exit 1
fi

# Usuwanie pliku testowego
ssh "$REMOTE_USER@$REMOTE_HOST" "rm -f '$TEST_FILE'" 2>/dev/null
log "Host zdalny dostępny i zapis możliwy"


# ===== WYSYŁKA =====
log "Wysyłanie na host zdalny"
ssh "$REMOTE_USER@$REMOTE_HOST" "mkdir -p $REMOTE_DIR"
rsync -av "$ARCHIVE_DIR/" "$REMOTE_USER@$REMOTE_HOST:$REMOTE_DIR/"

log "KONIEC BACKUPU"

trap 'rm -f "$LOCK_FILE"; rm -rf "$TEMP_DIR"' EXIT
