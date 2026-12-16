#!/bin/bash

# ==============================================================================
# SCRIPT DESCRIPTION: TRANSMISSION PURGE ORPHANS
# ==============================================================================
# PURPOSE:
#   This script identifies and removes active torrents that are currently seeding
#   inside Transmission but have been upgraded or deleted from your media library.
#
# HOW IT WORKS:
#   1. Indexes all file inodes currently present in your media library and
#      staging recycle bins (.recyclebin-*), so torrents keep seeding until
#      removed from media and expired from the recycle bin.
#   2. Pulls full metadata (Id, Location, Name, Ratio, Seeding Time) for all
#      active torrents from Transmission, keyed by (Location, Name) so duplicate
#      release names across trackers (e.g., cross-seed) never collide.
#   3. Scans your download folders (and per-tracker cross-seed subdirectories).
#   4. If NO file inside a torrent's disk path shares an inode with your media
#      library, the torrent is considered an orphan (even if other cross-seed
#      hardlinks keep its link count > 1).
#   5. Evaluates each orphan against safety thresholds (actual Transmission
#      Seeding Time >= 30 days OR Ratio >= 2.0). Any torrent that is kept (still
#      in media/recycle bin, or too young to purge) marks its file inodes as
#      protected so older hardlinked peers wait too — preventing cross-seed from
#      re-snatching a deleted original while a younger cross-seed still exists.
#   6. Once every torrent sharing an inode qualifies, all of them are queued
#      together. If DRY_RUN is false, removes each torrent from Transmission and
#      unlinks its download path.
# ==============================================================================

# ==========================================
# CONFIGURATION
# ==========================================
DRY_RUN="${DRY_RUN:-true}"                                            # Set to 'false' to actively delete from Transmission
INTERACTIVE="${INTERACTIVE:-true}"                                    # If true and running in a terminal, prompts for confirmation before deleting each item
MAX_DELETE="${MAX_DELETE:-100}"                                       # Safety circuit breaker: abort with 0 deletions if candidates exceed this count (0 = unlimited)
CONTAINER_NAME="${CONTAINER_NAME:-transmission}"                      # Name of the Transmission Docker container
DOWNLOADS_DIR="${DOWNLOADS_DIR:-/mnt/user/data/downloads}"            # Host path where your download folders live
CONTAINER_DOWNLOADS_DIR="${CONTAINER_DOWNLOADS_DIR:-/data/downloads}" # Matching downloads path inside the Transmission container
MEDIA_DIR="${MEDIA_DIR:-/mnt/user/data/media}"                        # Host path where your media libraries live

# Transmission Credentials
TR_USER="${TR_USER:-YOUR_USERNAME_HERE}"
TR_PASS="${TR_PASS:-YOUR_PASSWORD_HERE}"

# Target subdirectories to audit (1 level under DOWNLOADS_DIR)
TARGET_FOLDERS=("tv" "tv-fourk" "movies" "movies-fourk")

# Cross-seed directory (2 levels deep: <CROSS_SEED_FOLDER>/<Tracker>/<item>; set empty to disable)
CROSS_SEED_FOLDER="${CROSS_SEED_FOLDER:-cross-seeds}"

# Seeding Thresholds (Meeting EITHER parameter triggers deletion)
MIN_SEEDING_DAYS="${MIN_SEEDING_DAYS:-30}"
MIN_RATIO="${MIN_RATIO:-2.0}"

# Table Formatting
COL_NAME=85
COL_SIZE=10
COL_RATIO=8
COL_AGE=8
COL_TOTAL=$((COL_NAME + COL_SIZE + COL_RATIO + COL_AGE + 9)) # 9 chars for separators
NBSP=$'\xC2\xA0'                                             # Non-breaking space for web UI formatting

echo "=== STARTING TRANSMISSION PURGE ORPHANS ==="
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

# A valid response will ALWAYS contain a "Sum:" row, even if there are 0 torrents loaded.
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

# Strip trailing slashes so prefix-stripping (${path#prefix/}) behaves consistently
CONTAINER_DOWNLOADS_DIR="${CONTAINER_DOWNLOADS_DIR%/}"
DOWNLOADS_DIR="${DOWNLOADS_DIR%/}"
MEDIA_DIR="${MEDIA_DIR%/}"

# Maps keyed by "<relative_dir>/<sanitized_disk_name>" (e.g. "cross-seeds/cross-seed-Blutopia/Movie.mkv")
# so cross-seeded torrents with identical release names in different folders never collide.
declare -A TORRENT_ID_MAP
declare -A TORRENT_RATIO_MAP
declare -A TORRENT_SEED_SECS_MAP

# Parse `transmission-remote -t all --info` in a single awk pass.
# Fields are separated by ASCII Unit Separator (\037 / \x1f), which never appears in filenames.
while IFS=$'\x1f' read -r tid tloc disk_name tratio tseed; do
    # Only track torrents stored under CONTAINER_DOWNLOADS_DIR; strip that prefix to get rel_loc
    if [[ "$tloc" == "${CONTAINER_DOWNLOADS_DIR}/"* ]]; then
        rel_loc="${tloc#"${CONTAINER_DOWNLOADS_DIR}/"}"
        tkey="${rel_loc}/${disk_name}"
        TORRENT_ID_MAP["$tkey"]="$tid"
        TORRENT_RATIO_MAP["$tkey"]="$tratio"
        TORRENT_SEED_SECS_MAP["$tkey"]="$tseed"
    fi
done < <(awk '
    # Emit the buffered torrent record, then reset fields for the next block
    function flush() {
        if (id != "" && name != "" && loc != "") {
            if (ratio == "") ratio = "0.00"
            if (seed == "") seed = "0"
            # Match Transmission on-disk filename sanitization (libtransmission/torrent-files.cc):
            # Win32 reserved chars (" * : < > ? \ |) are replaced with "_" in-place to avoid forking tr.
            gsub(/["*:<>?\\|]/, "_", name)
            printf "%s\037%s\037%s\037%s\037%s\n", id, loc, name, ratio, seed
        }
        id = ""; name = ""; loc = ""; ratio = ""; seed = ""
    }
    # Each torrent block in --info begins with a standalone "NAME" section header
    /^NAME$/ { flush(); next }
    /^[[:space:]]+Id:[[:space:]]+/ {
        v = $0; sub(/^[[:space:]]+Id:[[:space:]]+/, "", v); sub(/[[:space:]]+$/, "", v); id = v; next
    }
    /^[[:space:]]+Name:[[:space:]]+/ {
        # Keep trailing spaces in Name intact; only strip the "Name:" label prefix
        v = $0; sub(/^[[:space:]]+Name:[[:space:]]+/, "", v); name = v; next
    }
    /^[[:space:]]+Location:[[:space:]]+/ {
        v = $0; sub(/^[[:space:]]+Location:[[:space:]]+/, "", v); sub(/\/+$/, "", v); loc = v; next
    }
    /^[[:space:]]+Ratio:[[:space:]]+/ {
        v = $0; sub(/^[[:space:]]+Ratio:[[:space:]]+/, "", v); sub(/[[:space:]]+$/, "", v); ratio = v; next
    }
    /^[[:space:]]+Seeding Time:[[:space:]]+/ {
        # Extract raw seconds from lines like "Seeding Time: 16 hours (61043 seconds)".
        # Using Transmission seeding time instead of file mtime avoids HnRs on newly cross-seeded hardlinks.
        if (match($0, /\([0-9]+ seconds?\)/)) {
            s = substr($0, RSTART + 1, RLENGTH - 2)
            sub(/ seconds?$/, "", s)
            seed = s
        }
        next
    }
    END { flush() }
' <<< "$ALL_TORRENT_DETAILS")

if [ "${#TORRENT_ID_MAP[@]}" -eq 0 ]; then
    echo "ERROR: Transmission returned 0 torrents under ${CONTAINER_DOWNLOADS_DIR}. Safety abort."
    exit 1
fi
echo "Cached ${#TORRENT_ID_MAP[@]} active torrents from Transmission."

if [ ! -d "$MEDIA_DIR" ]; then
    echo "ERROR: Media directory '${MEDIA_DIR}' does not exist. Safety abort."
    exit 1
fi

# Index every file inode currently in MEDIA_DIR. We check inode membership rather than
# link count (nlink > 1) because cross-seed hardlinks keep nlink >= 2 even after a file
# is removed from the media library.
echo "Indexing media library inodes from: $MEDIA_DIR"
declare -A MEDIA_INODES
while IFS= read -r ino; do
    if [ -n "$ino" ]; then
        MEDIA_INODES["$ino"]=1
    fi
done < <(find "$MEDIA_DIR" -type f -printf '%i\n' 2> /dev/null)

# Safety gate checked BEFORE adding recycle bin inodes so an unmounted MEDIA_DIR always aborts
if [ "${#MEDIA_INODES[@]}" -eq 0 ]; then
    echo "ERROR: Found 0 files in media directory '${MEDIA_DIR}'. Safety abort to prevent mass deletion."
    if [ -f "/usr/local/emhttp/webGui/scripts/notify" ] && [ ! -t 1 ] && ! grep -q "startScript.sh" "/proc/${PPID}/cmdline" 2> /dev/null; then
        /usr/local/emhttp/webGui/scripts/notify -i alert -s "Transmission Orphans Aborted" -d "Media directory '${MEDIA_DIR}' returned 0 files; aborted to prevent mass deletion."
    fi
    exit 1
fi
echo "Indexed ${#MEDIA_INODES[@]} media library inodes."

# Recycle bin files are not seeded themselves, but Radarr/Sonarr move replaced/pruned hardlinks
# there for a grace window. Adding their inodes to MEDIA_INODES keeps the matching seeding
# torrents protected until the recycle bin expires and unlinks them.
RECYCLE_BIN_INODES=0
for rbin in "${DOWNLOADS_DIR}"/.recyclebin-*; do
    if [ -d "$rbin" ]; then
        while IFS= read -r ino; do
            if [ -n "$ino" ]; then
                MEDIA_INODES["$ino"]=1
                RECYCLE_BIN_INODES=$((RECYCLE_BIN_INODES + 1))
            fi
        done < <(find "$rbin" -type f -printf '%i\n' 2> /dev/null)
    fi
done
if [ "$RECYCLE_BIN_INODES" -gt 0 ]; then
    echo "Indexed ${RECYCLE_BIN_INODES} recycle bin inodes (protected until expiry)."
fi

# Build list of relative directories to scan (standard folders + per-tracker cross-seed subdirs).
# -print0 / sort -z handles tracker folder names containing spaces or special characters safely.
SCAN_DIRS=()
for folder in "${TARGET_FOLDERS[@]}"; do
    if [ -d "${DOWNLOADS_DIR}/${folder}" ]; then
        SCAN_DIRS+=("$folder")
    fi
done
if [ -n "$CROSS_SEED_FOLDER" ] && [ -d "${DOWNLOADS_DIR}/${CROSS_SEED_FOLDER}" ]; then
    while read -r -d $'\0' tracker_dir; do
        SCAN_DIRS+=("${CROSS_SEED_FOLDER}/$(basename "$tracker_dir")")
    done < <(find "${DOWNLOADS_DIR}/${CROSS_SEED_FOLDER}" -maxdepth 1 -mindepth 1 -type d -print0 | sort -z)
fi

TOTAL_ORPHAN_KBYTES=0
ORPHAN_COUNT=0
DEFERRED_COUNT=0
MATCHED_RATIO_COUNT=0
MATCHED_AGE_COUNT=0
MATCHED_BOTH_COUNT=0

# Inodes belonging to any torrent we are KEEPING this run (either still linked in
# media/recycle bin, or an orphan that has not yet met age/ratio limits). In Pass 2,
# any eligible orphan sharing an inode in PROTECTED_INODES is deferred so all
# hardlinked copies (original + cross-seeds) are purged together.
declare -A PROTECTED_INODES

# Pass 1 staging arrays for orphans that individually meet age/ratio limits
ELIGIBLE_DIRS=()
ELIGIBLE_IDS=()
ELIGIBLE_PATHS=()
ELIGIBLE_NAMES=()
ELIGIBLE_RATIOS=()
ELIGIBLE_DAYS=()
ELIGIBLE_RATIO_PASS=()
ELIGIBLE_INODES=()

for rel_dir in "${SCAN_DIRS[@]}"; do
    CURRENT_DIR="${DOWNLOADS_DIR}/${rel_dir}"
    if [ ! -d "$CURRENT_DIR" ]; then continue; fi

    echo "Scanning disk share: $CURRENT_DIR"

    # Pre-cache directory contents to prevent index shifting when items are deleted
    ITEM_PATHS=()
    while read -r -d $'\0' p; do
        ITEM_PATHS+=("$p")
    done < <(find "$CURRENT_DIR" -maxdepth 1 -mindepth 1 -print0)

    for item_path in "${ITEM_PATHS[@]}"; do
        ITEM_NAME=$(basename "$item_path")
        tkey="${rel_dir}/${ITEM_NAME}"

        # Skip ghost files not tracked by Transmission at this exact (Location, Name)
        TORRENT_ID="${TORRENT_ID_MAP["$tkey"]}"
        if [ -z "$TORRENT_ID" ]; then continue; fi

        # Collect all file inodes inside this torrent's disk path
        item_inodes=()
        if [ -d "$item_path" ]; then
            mapfile -t item_inodes < <(find "$item_path" -type f -printf '%i\n' 2> /dev/null)
        else
            file_ino=$(stat -c '%i' "$item_path" 2> /dev/null)
            if [ -n "$file_ino" ]; then
                item_inodes=("$file_ino")
            fi
        fi

        # Keep the torrent if ANY file inside it shares an inode with MEDIA_INODES
        still_linked=false
        for file_ino in "${item_inodes[@]}"; do
            if [ -n "$file_ino" ] && [ -n "${MEDIA_INODES["$file_ino"]}" ]; then
                still_linked=true
                break
            fi
        done

        if [ "$still_linked" = true ]; then
            # Protect all inodes of this kept torrent (e.g. a season pack kept for 1 episode
            # also keeps any cross-seed sharing another episode from being purged early)
            for file_ino in "${item_inodes[@]}"; do
                if [ -n "$file_ino" ]; then
                    PROTECTED_INODES["$file_ino"]=1
                fi
            done
            continue
        fi

        CURRENT_RATIO="${TORRENT_RATIO_MAP["$tkey"]}"
        if [[ "$CURRENT_RATIO" == "None" ]] || [[ ! "$CURRENT_RATIO" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
            CURRENT_RATIO="0.00"
        else
            CURRENT_RATIO=$(printf "%.2f" "$CURRENT_RATIO")
        fi

        SEED_SECS="${TORRENT_SEED_SECS_MAP["$tkey"]:-0}"
        DAYS_SEEDING=$((SEED_SECS / 86400))

        RATIO_PASS=$(awk -v r1="$CURRENT_RATIO" -v r2="$MIN_RATIO" 'BEGIN {print (r1 >= r2) ? 1 : 0}')

        if [ "$DAYS_SEEDING" -ge "$MIN_SEEDING_DAYS" ] || [ "$RATIO_PASS" -eq 1 ]; then
            # Individually eligible — stage for Pass 2 so we can verify no younger peer shares its inodes
            ELIGIBLE_DIRS+=("$CURRENT_DIR")
            ELIGIBLE_IDS+=("$TORRENT_ID")
            ELIGIBLE_PATHS+=("$item_path")
            ELIGIBLE_NAMES+=("$ITEM_NAME")
            ELIGIBLE_RATIOS+=("$CURRENT_RATIO")
            ELIGIBLE_DAYS+=("$DAYS_SEEDING")
            ELIGIBLE_RATIO_PASS+=("$RATIO_PASS")
            ELIGIBLE_INODES+=("${item_inodes[*]}")
        else
            # Too young / low ratio to purge yet — protect its inodes so older hardlinked peers wait too
            for file_ino in "${item_inodes[@]}"; do
                if [ -n "$file_ino" ]; then
                    PROTECTED_INODES["$file_ino"]=1
                fi
            done
        fi
    done
done

# Pass 2: Filter staged orphans against PROTECTED_INODES and print final candidates grouped by share
LAST_PRINTED_DIR=""
for ((i = 0; i < ${#ELIGIBLE_PATHS[@]}; i++)); do
    shared_with_kept=false
    for file_ino in ${ELIGIBLE_INODES[$i]}; do
        if [ -n "${PROTECTED_INODES["$file_ino"]}" ]; then
            shared_with_kept=true
            break
        fi
    done

    if [ "$shared_with_kept" = true ]; then
        DEFERRED_COUNT=$((DEFERRED_COUNT + 1))
        continue
    fi

    CURRENT_DIR="${ELIGIBLE_DIRS[$i]}"
    TORRENT_ID="${ELIGIBLE_IDS[$i]}"
    item_path="${ELIGIBLE_PATHS[$i]}"
    ITEM_NAME="${ELIGIBLE_NAMES[$i]}"
    CURRENT_RATIO="${ELIGIBLE_RATIOS[$i]}"
    DAYS_SEEDING="${ELIGIBLE_DAYS[$i]}"
    RATIO_PASS="${ELIGIBLE_RATIO_PASS[$i]}"

    if [ "$RATIO_PASS" -eq 1 ] && [ "$DAYS_SEEDING" -ge "$MIN_SEEDING_DAYS" ]; then
        MATCHED_BOTH_COUNT=$((MATCHED_BOTH_COUNT + 1))
    elif [ "$RATIO_PASS" -eq 1 ]; then
        MATCHED_RATIO_COUNT=$((MATCHED_RATIO_COUNT + 1))
    else
        MATCHED_AGE_COUNT=$((MATCHED_AGE_COUNT + 1))
    fi

    ITEM_KBYTES=$(du -s "$item_path" | awk '{print $1}')
    TOTAL_ORPHAN_KBYTES=$((TOTAL_ORPHAN_KBYTES + ITEM_KBYTES))
    ORPHAN_COUNT=$((ORPHAN_COUNT + 1))
    ITEM_HUMAN_SIZE=$(du -sh "$item_path" | awk '{print $1}')

    if [ "$CURRENT_DIR" != "$LAST_PRINTED_DIR" ]; then
        if [ -n "$LAST_PRINTED_DIR" ]; then
            printf '%*s\n' "$COL_TOTAL" "" | tr ' ' '-'
        fi
        echo "Orphans in: $CURRENT_DIR"
        printf "%-*s | %-*s | %-*s | %-*s\n" "$COL_NAME" "Name" "$COL_SIZE" "Size" "$COL_RATIO" "Ratio" "$COL_AGE" "Age" | sed "s/  /${NBSP}${NBSP}/g"
        printf '%*s\n' "$COL_TOTAL" "" | tr ' ' '-'
        LAST_PRINTED_DIR="$CURRENT_DIR"
    fi

    disp_name="$ITEM_NAME"
    if [ ${#disp_name} -gt $COL_NAME ]; then
        trunc_len=$((COL_NAME - 3))
        disp_name="${disp_name:0:$trunc_len}..."
    fi

    # Compensate for Bash printf multibyte padding bug
    len_char=${#disp_name}
    len_byte=$(printf "%s" "$disp_name" | wc -c)
    name_width=$((COL_NAME + len_byte - len_char))

    printf "%-*s | %-*s | %-*s | %-*s\n" "$name_width" "$disp_name" "$COL_SIZE" "$ITEM_HUMAN_SIZE" "$COL_RATIO" "$CURRENT_RATIO" "$COL_AGE" "${DAYS_SEEDING}d" | sed "s/  /${NBSP}${NBSP}/g"

    CANDIDATE_IDS+=("$TORRENT_ID")
    CANDIDATE_PATHS+=("$item_path")
    CANDIDATE_NAMES+=("$ITEM_NAME")
    CANDIDATE_KBYTES+=("$ITEM_KBYTES")
done

if [ -n "$LAST_PRINTED_DIR" ]; then
    printf '%*s\n' "$COL_TOTAL" "" | tr ' ' '-'
fi

HUMAN_ORPHAN_SIZE=$(awk -v kb="$TOTAL_ORPHAN_KBYTES" 'BEGIN {printf (kb>=1048576)?"%.2f GB":((kb>=1024)?"%.2f MB":"%d KB"), (kb>=1048576)?kb/1048576:((kb>=1024)?kb/1024:kb)}')
format_num "$ORPHAN_COUNT" ORPHAN_COUNT_FMT

if [ "$MAX_DELETE" -gt 0 ] && [ "$ORPHAN_COUNT" -gt "$MAX_DELETE" ]; then
    format_num "$MAX_DELETE" MAX_DELETE_FMT
    if [ "$DRY_RUN" = true ]; then
        echo "WARNING: Candidate count ($ORPHAN_COUNT_FMT) exceeds MAX_DELETE ($MAX_DELETE_FMT); a live run would abort with 0 deletions."
    else
        echo "ERROR: Safety circuit breaker tripped! Found $ORPHAN_COUNT_FMT orphans ($HUMAN_ORPHAN_SIZE), exceeding MAX_DELETE=$MAX_DELETE_FMT."
        echo "       Aborting with 0 deletions. Set MAX_DELETE=0 to override manually if intentional."
        if [ -f "/usr/local/emhttp/webGui/scripts/notify" ] && [ ! -t 1 ] && ! grep -q "startScript.sh" "/proc/${PPID}/cmdline" 2> /dev/null; then
            /usr/local/emhttp/webGui/scripts/notify -i alert -s "Transmission Orphans Aborted" -d "Safety limit tripped: $ORPHAN_COUNT_FMT orphans ($HUMAN_ORPHAN_SIZE) exceeds MAX_DELETE=$MAX_DELETE_FMT. 0 deleted."
        fi
        exit 1
    fi
fi

if [ "$DRY_RUN" = false ] && [ "$ORPHAN_COUNT" -gt 0 ]; then
    for ((idx = 0; idx < ${#CANDIDATE_PATHS[@]}; idx++)); do
        tid="${CANDIDATE_IDS[$idx]}"
        cpath="${CANDIDATE_PATHS[$idx]}"
        cname="${CANDIDATE_NAMES[$idx]}"
        ckb="${CANDIDATE_KBYTES[$idx]}"

        should_delete=true
        if [ "$INTERACTIVE" = true ] && [ -t 3 ]; then
            printf '\a' >&2
            read -r -p "  ▸ Delete orphan '${cname}'? [y/N/q]: " choice <&3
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

if [ "$DRY_RUN" = true ]; then
    echo "=== SUMMARY: [DRY-RUN] $ORPHAN_COUNT_FMT orphans found, would reclaim $HUMAN_ORPHAN_SIZE ==="
else
    format_num "$PURGED_COUNT" PURGED_COUNT_FMT
    if [ "$PURGED_COUNT" -eq "$ORPHAN_COUNT" ]; then
        echo "=== SUMMARY: Purged $PURGED_COUNT_FMT orphans, reclaimed $HUMAN_PURGED_SIZE ==="
    else
        echo "=== SUMMARY: Purged $PURGED_COUNT_FMT of $ORPHAN_COUNT_FMT orphans, reclaimed $HUMAN_PURGED_SIZE ==="
    fi
fi
if [ "$ORPHAN_COUNT" -gt 0 ]; then
    format_num "$MATCHED_RATIO_COUNT" MATCHED_RATIO_COUNT_FMT
    echo "    - Matched Ratio limit (>= $MIN_RATIO): $MATCHED_RATIO_COUNT_FMT"
    format_num "$MATCHED_AGE_COUNT" MATCHED_AGE_COUNT_FMT
    echo "    - Matched Time limit (>= ${MIN_SEEDING_DAYS}d): $MATCHED_AGE_COUNT_FMT"
    if [ "$MATCHED_BOTH_COUNT" -gt 0 ]; then
        format_num "$MATCHED_BOTH_COUNT" MATCHED_BOTH_COUNT_FMT
        echo "    - Matched Both limits: $MATCHED_BOTH_COUNT_FMT"
    fi

    # Trigger Unraid WebGUI Notification ONLY if running in the background (e.g. User Scripts plugin)
    # The [ ! -t 1 ] check ensures notifications are skipped if a user runs it manually in the shell/terminal.
    if [ -f "/usr/local/emhttp/webGui/scripts/notify" ] && [ ! -t 1 ] && ! grep -q "startScript.sh" "/proc/${PPID}/cmdline" 2> /dev/null; then
        if [ "$DRY_RUN" = true ]; then
            format_num "$ORPHAN_COUNT" ORPHAN_COUNT_FMT
            /usr/local/emhttp/webGui/scripts/notify -i normal -s "Transmission Orphans (DRY RUN)" -d "Found $ORPHAN_COUNT_FMT orphans. Would reclaim $HUMAN_ORPHAN_SIZE."
        elif [ "$PURGED_COUNT" -gt 0 ]; then
            format_num "$PURGED_COUNT" PURGED_COUNT_FMT
            /usr/local/emhttp/webGui/scripts/notify -i normal -s "Transmission Orphans Purged" -d "Successfully purged $PURGED_COUNT_FMT orphans and reclaimed $HUMAN_PURGED_SIZE."
        fi
    fi
fi
if [ "$DEFERRED_COUNT" -gt 0 ]; then
    format_num "$DEFERRED_COUNT" DEFERRED_COUNT_FMT
    echo "    - Deferred (sharing hardlinks with younger/active torrents): $DEFERRED_COUNT_FMT"
fi
