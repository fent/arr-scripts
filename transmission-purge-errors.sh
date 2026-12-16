#!/bin/bash

# ==============================================================================
# SCRIPT DESCRIPTION: TRANSMISSION PURGE ERRORS
# ==============================================================================
# PURPOSE:
#   This script scans Transmission for broken, dead, or unregistered
#   and removes the torrent from Transmission and its data.
#
# HOW IT WORKS:
#   1. Pulls full metadata for all active torrents in a single RPC call
#      ('transmission-remote -t all --info').
#   2. Parses all torrent blocks in one awk pass, matching tracker errors
#      strictly for terms like "unregistered", "not found", or "deleted".
#   3. Resolves each errored torrent's host path under target shares (tv,
#      movies, etc.) or cross-seeds/.
#   4. If DRY_RUN is false, removes the torrent from Transmission and unlinks
#      its download path.
#
# SAFETY GATES:
# - Generic "error:" messages (like a slow disk spinning up or a temporary
#   network timeout) and temporary tracker messages (such as maintenance or
#   temporary downtime) are ignored to prevent false-positive deletions.
# ==============================================================================

# ==========================================
# CONFIGURATION
# ==========================================
DRY_RUN="${DRY_RUN:-true}"                                            # Set to 'false' to actively delete from Transmission
INTERACTIVE="${INTERACTIVE:-true}"                                    # If true and running in a terminal, prompts for confirmation before deleting each item
MAX_DELETE="${MAX_DELETE:-50}"                                        # Safety circuit breaker: abort with 0 deletions if candidates exceed this count (0 = unlimited)
CONTAINER_NAME="${CONTAINER_NAME:-transmission}"                      # Name of the Transmission Docker container
DOWNLOADS_DIR="${DOWNLOADS_DIR:-/mnt/user/data/downloads}"            # Host path where your download folders live
CONTAINER_DOWNLOADS_DIR="${CONTAINER_DOWNLOADS_DIR:-/data/downloads}" # Matching downloads path inside the Transmission container

# Transmission Credentials
TR_USER="${TR_USER:-YOUR_USERNAME_HERE}"
TR_PASS="${TR_PASS:-YOUR_PASSWORD_HERE}"

# Target subdirectories to audit (1 level under DOWNLOADS_DIR)
TARGET_FOLDERS=("tv" "tv-fourk" "movies" "movies-fourk")

# Cross-seed directory (matches <CROSS_SEED_FOLDER> and <CROSS_SEED_FOLDER>/<Tracker>; set empty to disable)
CROSS_SEED_FOLDER="${CROSS_SEED_FOLDER:-cross-seeds}"

# Table Formatting
COL_NAME=80
COL_SIZE=10
COL_ERROR=30
COL_TOTAL=$((COL_NAME + COL_SIZE + COL_ERROR + 6))
NBSP=$'\xC2\xA0' # Non-breaking space for web UI formatting

echo "=== STARTING TRANSMISSION PURGE ERRORS ==="
echo "Dry Run Mode: $DRY_RUN"
if [ "$MAX_DELETE" -gt 0 ]; then
    echo "Max Delete Limit: $MAX_DELETE"
else
    echo "Max Delete Limit: unlimited"
fi
echo "----------------------------------------"

# Save original stdin (fd 3) so interactive prompts can read from terminal even inside redirected loops
exec 3<&0
trap 'exec 3<&-' EXIT
PURGED_COUNT=0
PURGED_KBYTES=0
CANDIDATE_IDS=()
CANDIDATE_PATHS=()
CANDIDATE_NAMES=()
CANDIDATE_KBYTES=()

# Fast pure-bash function to format numbers with commas
format_num() {
    local n=$1 res=""
    while [ ${#n} -gt 3 ]; do
        res=",${n: -3}${res}"
        n="${n:0:${#n}-3}"
    done
    printf -v "$2" "%s" "${n}${res}"
}

AUTH_ARGS=()
if [ -n "$TR_USER" ] && [ -n "$TR_PASS" ]; then
    AUTH_ARGS=(--auth "${TR_USER}:${TR_PASS}")
fi

if ! docker ps --format '{{.Names}}' | grep -q "^${CONTAINER_NAME}$"; then
    echo "ERROR: Docker container '${CONTAINER_NAME}' is not running."
    exit 1
fi

echo "Fetching torrent manifest from Transmission..."
if ! RAW_MANIFEST=$(docker exec "$CONTAINER_NAME" transmission-remote "${AUTH_ARGS[@]}" --list 2>&1); then
    echo "ERROR: Failed to connect to Transmission RPC."
    echo "Output: $RAW_MANIFEST"
    exit 1
fi

if echo "$RAW_MANIFEST" | grep -q "401: Unauthorized"; then
    echo "ERROR: Transmission RPC authentication failed. Check TR_USER and TR_PASS."
    exit 1
fi

if ! echo "$RAW_MANIFEST" | grep -q "Sum:"; then
    echo "ERROR: Transmission did not return a valid torrent list. Safety abort."
    echo "Output: $RAW_MANIFEST"
    exit 1
fi

echo "Pulling full metadata for all active torrents..."
if ! ALL_TORRENT_DETAILS=$(docker exec "$CONTAINER_NAME" transmission-remote "${AUTH_ARGS[@]}" -t all --info 2>&1); then
    echo "ERROR: Failed to fetch full torrent metadata from Transmission RPC. Safety abort."
    echo "Output: $ALL_TORRENT_DETAILS"
    exit 1
fi

# Strip trailing slashes so prefix-stripping (${LOCATION_DIR#prefix/}) behaves consistently
CONTAINER_DOWNLOADS_DIR="${CONTAINER_DOWNLOADS_DIR%/}"
DOWNLOADS_DIR="${DOWNLOADS_DIR%/}"

# Clean, in-memory trackers
TOTAL_TRACKER_ERR_KBYTES=0
TRACKER_ERR_COUNT=0
HEADER_PRINTED=false

# -----------------------------------------------------------------
# CORE ENGINE: SINGLE-PASS AWK SCAN OVER ALL TORRENT METADATA
# -----------------------------------------------------------------
# Fields are separated by ASCII Unit Separator (\037 / \x1f), which never appears in filenames.
while IFS=$'\x1f' read -r tid LOCATION_DIR TORRENT_NAME DISK_NAME TRACKER_ERROR_MSG; do
    # Require Location to live under CONTAINER_DOWNLOADS_DIR, then strip that prefix
    # to get REL_DIR (e.g. "movies" or "cross-seeds/cross-seed-Blutopia")
    if [[ "$LOCATION_DIR" != "${CONTAINER_DOWNLOADS_DIR}/"* ]]; then continue; fi
    REL_DIR="${LOCATION_DIR#"${CONTAINER_DOWNLOADS_DIR}/"}"

    # Check if this torrent belongs to one of your targeted share directories or cross-seeds
    MATCH_FOLDER=false
    for f in "${TARGET_FOLDERS[@]}"; do
        if [ "$f" = "$REL_DIR" ]; then
            MATCH_FOLDER=true
            break
        fi
    done
    if [ "$MATCH_FOLDER" = false ] && [ -n "$CROSS_SEED_FOLDER" ]; then
        if [ "$REL_DIR" = "$CROSS_SEED_FOLDER" ] || [[ "$REL_DIR" == "${CROSS_SEED_FOLDER}/"* ]]; then
            MATCH_FOLDER=true
        fi
    fi

    if [ "$MATCH_FOLDER" = false ]; then continue; fi

    ITEM_PATH="${DOWNLOADS_DIR}/${REL_DIR}/${DISK_NAME}"

    if [ -e "$ITEM_PATH" ]; then
        ITEM_KBYTES=$(du -s "$ITEM_PATH" | awk '{print $1}')
        HUMAN_SIZE=$(awk -v kb="$ITEM_KBYTES" 'BEGIN {printf (kb>=1048576)?"%.2f GB":((kb>=1024)?"%.2f MB":"%d KB"), (kb>=1048576)?kb/1048576:((kb>=1024)?kb/1024:kb)}')
        TOTAL_TRACKER_ERR_KBYTES=$((TOTAL_TRACKER_ERR_KBYTES + ITEM_KBYTES))
        TRACKER_ERR_COUNT=$((TRACKER_ERR_COUNT + 1))

        if [ "$HEADER_PRINTED" = false ]; then
            printf "%-*s | %-*s | %-*s\n" "$COL_NAME" "Name" "$COL_SIZE" "Size" "$COL_ERROR" "Tracker Error" | sed "s/  /${NBSP}${NBSP}/g"
            printf '%*s\n' "$COL_TOTAL" "" | tr ' ' '-'
            HEADER_PRINTED=true
        fi

        disp_name="$TORRENT_NAME"
        if [ ${#disp_name} -gt $COL_NAME ]; then
            trunc_len=$((COL_NAME - 3))
            disp_name="${disp_name:0:$trunc_len}..."
        fi

        disp_err="$TRACKER_ERROR_MSG"
        if [ ${#disp_err} -gt $COL_ERROR ]; then
            trunc_err=$((COL_ERROR - 3))
            disp_err="${disp_err:0:$trunc_err}..."
        fi

        # Compensate for Bash printf multibyte padding bug on Name
        len_char_name=${#disp_name}
        len_byte_name=$(printf "%s" "$disp_name" | wc -c)
        name_width=$((COL_NAME + len_byte_name - len_char_name))

        # Compensate for Bash printf multibyte padding bug on Error
        len_char_err=${#disp_err}
        len_byte_err=$(printf "%s" "$disp_err" | wc -c)
        err_width=$((COL_ERROR + len_byte_err - len_char_err))

        printf "%-*s | %-*s | %-*s\n" "$name_width" "$disp_name" "$COL_SIZE" "$HUMAN_SIZE" "$err_width" "$disp_err" | sed "s/  /${NBSP}${NBSP}/g"

        CANDIDATE_IDS+=("$tid")
        CANDIDATE_PATHS+=("$ITEM_PATH")
        CANDIDATE_NAMES+=("$TORRENT_NAME")
        CANDIDATE_KBYTES+=("$ITEM_KBYTES")
    fi
done < <(awk '
    # Emit errored torrent records at each block boundary, then reset for the next block
    function flush() {
        if (id != "" && name != "" && loc != "" && err != "") {
            # Match Transmission on-disk filename sanitization (" * : < > ? \ | -> _)
            disk = name
            gsub(/["*:<>?\\|]/, "_", disk)
            printf "%s\037%s\037%s\037%s\037%s\n", id, loc, name, disk, err
        }
        id = ""; name = ""; loc = ""; err = ""
    }
    /^NAME$/ { flush(); next }
    /^[[:space:]]+Id:[[:space:]]+/ {
        v = $0; sub(/^[[:space:]]+Id:[[:space:]]+/, "", v); sub(/[[:space:]]+$/, "", v); id = v; next
    }
    /^[[:space:]]+Name:[[:space:]]+/ {
        v = $0; sub(/^[[:space:]]+Name:[[:space:]]+/, "", v); name = v; next
    }
    /^[[:space:]]+Location:[[:space:]]+/ {
        v = $0; sub(/^[[:space:]]+Location:[[:space:]]+/, "", v); sub(/\/+$/, "", v); loc = v; next
    }
    # Match only permanent tracker rejection errors; ignore temporary timeouts/maintenance
    err == "" && tolower($0) ~ /tracker gave an error:.*(unregistered|not registered|not found|deleted|not exist|pruned)/ {
        v = $0
        sub(/^[[:space:]]+/, "", v)
        sub(/[[:space:]]+$/, "", v)
        # Strip the CLI prefix case-insensitively to keep the summary table compact
        if (tolower(v) ~ /^tracker gave an error: /) v = substr(v, 24)
        else if (tolower(v) ~ /^error: /) v = substr(v, 8)
        else if (tolower(v) ~ /^tracker: /) v = substr(v, 10)
        err = v
        next
    }
    END { flush() }
' <<< "$ALL_TORRENT_DETAILS")

if [ "$HEADER_PRINTED" = true ]; then
    printf '%*s\n' "$COL_TOTAL" "" | tr ' ' '-'
fi

# Convert exact summaries to clean, human-readable strings
HUMAN_ERROR_SIZE=$(awk -v kb="$TOTAL_TRACKER_ERR_KBYTES" 'BEGIN {printf (kb>=1048576)?"%.2f GB":((kb>=1024)?"%.2f MB":"%d KB"), (kb>=1048576)?kb/1048576:((kb>=1024)?kb/1024:kb)}')
format_num "$TRACKER_ERR_COUNT" TRACKER_ERR_COUNT_FMT

if [ "$MAX_DELETE" -gt 0 ] && [ "$TRACKER_ERR_COUNT" -gt "$MAX_DELETE" ]; then
    format_num "$MAX_DELETE" MAX_DELETE_FMT
    if [ "$DRY_RUN" = true ]; then
        echo "WARNING: Candidate count ($TRACKER_ERR_COUNT_FMT) exceeds MAX_DELETE ($MAX_DELETE_FMT); a live run would abort with 0 deletions."
    else
        echo "ERROR: Safety circuit breaker tripped! Found $TRACKER_ERR_COUNT_FMT broken torrents ($HUMAN_ERROR_SIZE), exceeding MAX_DELETE=$MAX_DELETE_FMT."
        echo "       Aborting with 0 deletions. Set MAX_DELETE=0 to override manually if intentional."
        if [ -f "/usr/local/emhttp/webGui/scripts/notify" ] && [ ! -t 1 ] && ! grep -q "startScript.sh" "/proc/${PPID}/cmdline" 2> /dev/null; then
            /usr/local/emhttp/webGui/scripts/notify -i alert -s "Transmission Errors Aborted" -d "Safety limit tripped: $TRACKER_ERR_COUNT_FMT broken torrents ($HUMAN_ERROR_SIZE) exceeds MAX_DELETE=$MAX_DELETE_FMT. 0 deleted."
        fi
        exit 1
    fi
fi

if [ "$DRY_RUN" = false ] && [ "$TRACKER_ERR_COUNT" -gt 0 ]; then
    for ((idx = 0; idx < ${#CANDIDATE_PATHS[@]}; idx++)); do
        tid="${CANDIDATE_IDS[$idx]}"
        cpath="${CANDIDATE_PATHS[$idx]}"
        cname="${CANDIDATE_NAMES[$idx]}"
        ckb="${CANDIDATE_KBYTES[$idx]}"

        should_delete=true
        if [ "$INTERACTIVE" = true ] && [ -t 3 ]; then
            printf '\a' >&2
            read -r -p "  ▸ Delete errored torrent '${cname}'? [y/N/q]: " choice <&3
            case "$choice" in
            [yY] | [yY][eE][sS])
                should_delete=true
                ;;
            [qQ] | [qQ][uU][iI][tT])
                echo "  ▸ Aborting."
                break
                ;;
            *)
                echo "  ▸ Skipped."
                should_delete=false
                ;;
            esac
        fi

        if [ "$should_delete" = true ]; then
            docker exec "$CONTAINER_NAME" transmission-remote "${AUTH_ARGS[@]}" -t "$tid" --remove > /dev/null < /dev/null
            rm -rf "$cpath"
            PURGED_COUNT=$((PURGED_COUNT + 1))
            PURGED_KBYTES=$((PURGED_KBYTES + ckb))
        fi
    done
fi

HUMAN_PURGED_SIZE=$(awk -v kb="$PURGED_KBYTES" 'BEGIN {printf (kb>=1048576)?"%.2f GB":((kb>=1024)?"%.2f MB":"%d KB"), (kb>=1048576)?kb/1048576:((kb>=1024)?kb/1024:kb)}')

echo "----------------------------------------"
if [ "$DRY_RUN" = true ]; then
    echo "=== SUMMARY: [DRY-RUN] $TRACKER_ERR_COUNT_FMT broken torrents found, would reclaim $HUMAN_ERROR_SIZE ==="
else
    format_num "$PURGED_COUNT" PURGED_COUNT_FMT
    if [ "$PURGED_COUNT" -eq "$TRACKER_ERR_COUNT" ]; then
        echo "=== SUMMARY: Purged $PURGED_COUNT_FMT broken torrents, reclaimed $HUMAN_PURGED_SIZE ==="
    else
        echo "=== SUMMARY: Purged $PURGED_COUNT_FMT of $TRACKER_ERR_COUNT_FMT broken torrents, reclaimed $HUMAN_PURGED_SIZE ==="
    fi
fi

if [ "$TRACKER_ERR_COUNT" -gt 0 ]; then
    # Trigger Unraid WebGUI Notification ONLY if running in the background (e.g. User Scripts plugin)
    # The [ ! -t 1 ] check ensures notifications are skipped if a user runs it manually in the shell/terminal.
    if [ -f "/usr/local/emhttp/webGui/scripts/notify" ] && [ ! -t 1 ] && ! grep -q "startScript.sh" "/proc/${PPID}/cmdline" 2> /dev/null; then
        if [ "$DRY_RUN" = true ]; then
            format_num "$TRACKER_ERR_COUNT" TRACKER_ERR_COUNT_FMT
            /usr/local/emhttp/webGui/scripts/notify -i warning -s "Transmission Errors (DRY RUN)" -d "Found $TRACKER_ERR_COUNT_FMT broken torrents. Would reclaim $HUMAN_ERROR_SIZE."
        elif [ "$PURGED_COUNT" -gt 0 ]; then
            format_num "$PURGED_COUNT" PURGED_COUNT_FMT
            /usr/local/emhttp/webGui/scripts/notify -i normal -s "Transmission Errors Purged" -d "Successfully purged $PURGED_COUNT_FMT broken torrents and reclaimed $HUMAN_PURGED_SIZE."
        fi
    fi
fi
