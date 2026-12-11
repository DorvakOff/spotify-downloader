#!/usr/bin/env bash
# Synchronise toutes les playlists trackees (playlists.txt) vers MUSIC_DIR.
# Lance par le cron interne du conteneur. Ecrit un status.json lu par l'API.
set -uo pipefail

CONFIG_DIR="${CONFIG_DIR:-/config}"
MUSIC_DIR="${MUSIC_DIR:-/musique}"
STATE_DIR="${STATE_DIR:-/state}"
PLAYLISTS_FILE="${SPOTDL_PLAYLISTS:-$CONFIG_DIR/playlists.txt}"
STATUS_FILE="$STATE_DIR/status.json"
LOCK="$STATE_DIR/sync.lock"

mkdir -p "$MUSIC_DIR" "$STATE_DIR"

# Un seul sync a la fois (le cron ne doit pas chevaucher un run en cours).
exec 9>"$LOCK"
if ! flock -n 9; then
    echo "[sync] un autre sync est deja en cours -- abandon."
    exit 0
fi

START_TS=$(date +%s)
START_ISO=$(date -u +%Y-%m-%dT%H:%M:%SZ)
echo "[sync] demarrage $START_ISO"

write_status() {
    # $1=state  $2=message
    local now_iso count
    now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    count=$(find "$MUSIC_DIR" -type f \
        \( -iname '*.mp3' -o -iname '*.opus' -o -iname '*.m4a' -o -iname '*.flac' -o -iname '*.wav' \) \
        2>/dev/null | wc -l | tr -d ' ')
    cat > "$STATUS_FILE" <<EOF
{
  "state": "$1",
  "message": "$2",
  "started": "$START_ISO",
  "finished": "$now_iso",
  "duration_s": $(( $(date +%s) - START_TS )),
  "track_count": $count
}
EOF
}

if [ ! -f "$PLAYLISTS_FILE" ]; then
    echo "[sync] aucun playlists.txt ($PLAYLISTS_FILE) -- rien a faire."
    write_status "idle" "aucune playlist trackee"
    exit 0
fi

# --- Mise a jour auto de yt-dlp ----------------------------------------------
# YouTube casse regulierement les anciennes versions de yt-dlp. On le met a jour
# au plus une fois par YTDLP_UPDATE_EVERY (defaut 24h), dans les bornes exigees
# par spotdl (lues dans ses metadonnees). Un echec n'empeche pas le sync.
YTDLP_AUTO_UPDATE="${YTDLP_AUTO_UPDATE:-oui}"
YTDLP_UPDATE_EVERY="${YTDLP_UPDATE_EVERY:-86400}"
YTDLP_STAMP="/tmp/ytdlp-updated"
if [ "$YTDLP_AUTO_UPDATE" = "oui" ]; then
    last=$(cat "$YTDLP_STAMP" 2>/dev/null || echo 0)
    if [ $(( $(date +%s) - last )) -ge "$YTDLP_UPDATE_EVERY" ]; then
        req=$(python3 -c "import importlib.metadata as m; print(next((r.split(';')[0].strip() for r in m.requires('spotdl') or [] if r.lower().startswith('yt-dlp')), 'yt-dlp[default]'))" 2>/dev/null || echo "yt-dlp[default]")
        echo "[yt-dlp] mise a jour ($req)..."
        if timeout 180 pip install -q --no-cache-dir --root-user-action=ignore --disable-pip-version-check -U "$req"; then
            date +%s > "$YTDLP_STAMP"
            echo "[yt-dlp] version $(python3 -m yt_dlp --version 2>/dev/null)"
        else
            echo "[yt-dlp] mise a jour echouee -- on continue avec la version actuelle"
        fi
    fi
fi

# downloader.py lit SPOTDL_* depuis l'environnement (base, format, sync, etc.).
# On force le mode sync (ajout + retrait des titres retires de la playlist).
export SPOTDL_SYNC="oui"

write_status "running" "synchronisation en cours"

python3 /app/bin/downloader.py --file "$PLAYLISTS_FILE"
RC=$?

if [ $RC -eq 0 ]; then
    echo "[sync] termine OK"
    write_status "ok" "synchronisation terminee"
else
    echo "[sync] termine avec code $RC"
    write_status "error" "echec (code $RC)"
fi

# --- Nettoyage des orphelins -------------------------------------------------
# Supprime les fichiers plus suivis par le .spotdl de leur dossier (titres
# retires d'une playlist dont le fichier a survecu). DRY-RUN par defaut : il
# faut PRUNE_ORPHANS=oui pour supprimer reellement. On ne nettoie qu'apres un
# sync OK (sinon un sync partiel/echoue ferait passer des titres legitimes
# pour des orphelins).
PRUNE_ORPHANS="${PRUNE_ORPHANS:-non}"
if [ $RC -eq 0 ]; then
    if [ "$PRUNE_ORPHANS" = "oui" ] || [ "$PRUNE_ORPHANS" = "1" ] || [ "$PRUNE_ORPHANS" = "true" ]; then
        echo "[prune] nettoyage des orphelins (mode suppression)"
        python3 /app/docker/prune-orphans.py --music "$MUSIC_DIR" --apply
    else
        echo "[prune] detection des orphelins (dry-run ; PRUNE_ORPHANS=oui pour supprimer)"
        python3 /app/docker/prune-orphans.py --music "$MUSIC_DIR"
    fi
fi
exit $RC
