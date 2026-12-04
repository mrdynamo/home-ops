#!/usr/bin/env bash
# Emby Recording Post-Processor
# Detects split recordings (caused by Dispatcharr/Emby restarts mid-recording)
# and renames them with -part1/-part2/... suffixes for Plex multi-part file
# compatibility.
#
# Configure in Emby: Dashboard > Live TV > Recording Post Processing
#   Command:   /config/scripts/recording-post-processor.sh
#   Arguments: {path}

set -euo pipefail

LOG_FILE="/tmp/emby-post-process.log"
readonly VIDEO_EXTENSIONS="ts mkv mp4 avi m2ts"
readonly SIDE_EXTENSIONS="nfo"
readonly THUMB_EXTENSIONS="png jpg jpeg webp"
# Max mtime gap (seconds) for files to be considered the same recording session.
readonly MAX_AGE_DIFF=21600

# Interrupted-recording detection. Emby logs "Recording completed" even when the
# upstream stream drops early, so compare the moment the recording finished with
# the scheduled program end from Emby's own timer store.
readonly TIMERS_FILE="${EMBY_TIMERS_FILE:-/config/data/livetv/timers.json}"
readonly FFPROBE="${EMBY_FFPROBE:-/app/emby/bin/ffprobe}"
readonly ALERTMANAGER_URL="${ALERTMANAGER_URL:-http://kube-prometheus-stack-alertmanager.observability.svc.cluster.local:9093}"
# Recordings that stop more than this many seconds before the scheduled end are reported.
readonly EARLY_END_GRACE=120

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [post-process] $*" | tee -a "$LOG_FILE"; }
die() { log "ERROR: $*"; exit 1; }

send_interrupted_alert() {
    local title="$1" path="$2" ended_at="$3" description="$4"
    local payload
    payload=$(jq -n \
        --arg title "$title" \
        --arg path "$path" \
        --arg ended_at "$ended_at" \
        --arg description "$description" \
        --arg starts "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
        --arg ends "$(date -u -d '+1 hour' '+%Y-%m-%dT%H:%M:%SZ')" \
        '[{
            labels: {
                alertname: "EmbyRecordingInterrupted",
                severity: "warning",
                namespace: "default",
                job: "emby-dvr",
                recording: $title,
                ended_at: $ended_at
            },
            annotations: {
                summary: ("Emby recording stopped early: " + $title),
                description: $description,
                path: $path
            },
            startsAt: $starts,
            endsAt: $ends
        }]')
    if curl -fsS --max-time 10 -H 'Content-Type: application/json' \
        -d "$payload" "${ALERTMANAGER_URL}/api/v2/alerts" >/dev/null 2>&1; then
        log "Health: alert sent to Alertmanager"
    else
        log "Health: WARNING — failed to send alert to ${ALERTMANAGER_URL}"
    fi
}

# Never fails the post-processing run; any problem just skips the check.
check_recording_health() {
    local path="$1" timer
    if [[ ! -r "$TIMERS_FILE" ]]; then
        log "Health: $TIMERS_FILE not readable — skipping check"
        return 0
    fi

    # Emby rewrites the same RecordingPath when a timer re-fires, so take the latest one.
    timer=$(jq -c --arg p "$path" \
        'map(select(.RecordingPath == $p)) | if length == 0 then empty else max_by(.EndDate) end' \
        "$TIMERS_FILE" 2>/dev/null) || timer=""
    if [[ -z "$timer" ]]; then
        log "Health: no active timer for this file — treating as completed on schedule"
        return 0
    fi

    local status name episode start_iso end_iso
    status=$(jq -r '.Status // ""' <<<"$timer")
    name=$(jq -r '.Name // "Unknown"' <<<"$timer")
    episode=$(jq -r '.EpisodeTitle // ""' <<<"$timer")
    start_iso=$(jq -r '.StartDate // ""' <<<"$timer")
    end_iso=$(jq -r '.EndDate // ""' <<<"$timer")

    if [[ "$status" == "Cancelled" ]]; then
        log "Health: timer was cancelled — not reporting"
        return 0
    fi

    local now end_epoch start_epoch remaining
    now=$(date +%s)
    if ! end_epoch=$(date -d "$end_iso" +%s 2>/dev/null) || ! start_epoch=$(date -d "$start_iso" +%s 2>/dev/null); then
        log "Health: could not parse timer dates (start='$start_iso' end='$end_iso') — skipping check"
        return 0
    fi
    remaining=$(( end_epoch - now ))
    if (( remaining <= EARLY_END_GRACE )); then
        log "Health: finished at/after scheduled end — OK"
        return 0
    fi

    local title="$name"
    [[ -n "$episode" && "$episode" != "$name" ]] && title="${name} - ${episode}"

    local captured="unknown"
    local dur
    if dur=$(timeout 60 "$FFPROBE" -v error -show_entries format=duration -of csv=p=0 "$path" 2>/dev/null) \
        && [[ "$dur" =~ ^[0-9]+ ]]; then
        captured="$(( ${dur%.*} / 60 )) min"
    fi

    local fmt='+%a %b %-d %-I:%M %p %Z'
    local description
    description="Recording of \"${title}\" ended at $(date -d "@${now}" "$fmt"), $(( remaining / 60 )) min before its scheduled end ($(date -d "@${end_epoch}" "$fmt")). Scheduled $(( (end_epoch - start_epoch) / 60 )) min; this segment holds ${captured}. Emby does not resume on its own — start the recording again to capture the rest."

    log "Health: INTERRUPTED — $description"
    send_interrupted_alert "$title" "$path" "$(date -d "@${now}" '+%Y-%m-%dT%H:%M')" "$description"
}

stable_key() {
    local stem="$1"
    # Remove existing Plex suffix and Emby split counter suffixes.
    stem=$(echo "$stem" | sed -E 's/[[:space:]]*-[Pp][Aa][Rr][Tt][0-9]+$//')
    stem=$(echo "$stem" | sed -E 's/[[:space:]]*-[[:space:]]*[0-9]+$//')
    # Remove trailing " (N)" counter style.
    stem=$(echo "$stem" | sed -E 's/ \([0-9]+\)$//')
    # Cleanup trailing separators.
    stem=$(echo "$stem" | sed -E 's/[[:space:]_-]+$//')
    echo "$stem"
}

canonical_base_name() {
    local session_key="$1"
    local base="$session_key"

    # Normalize Emby timestamp patterns to Plex-friendly date episode style.
    # Examples:
    #   "Show 2026_06_05_15_00_00" -> "Show - 2026-06-05"
    #   "MLB Baseball 2026_06_05_13_20_00 - Team A at Team B"
    #      -> "MLB Baseball - 2026-06-05 - Team A at Team B"
    if [[ "$session_key" =~ ^(.*)[[:space:]]([0-9]{4})[_-]([0-9]{2})[_-]([0-9]{2})[_-]([0-9]{2})[_-]([0-9]{2})[_-]([0-9]{2})[[:space:]]*-[[:space:]]*(.+)$ ]]; then
        local show_name="${BASH_REMATCH[1]}"
        local y="${BASH_REMATCH[2]}"
        local m="${BASH_REMATCH[3]}"
        local d="${BASH_REMATCH[4]}"
        local episode_name="${BASH_REMATCH[8]}"
        show_name=$(echo "$show_name" | sed -E 's/[[:space:]_-]+$//')
        episode_name=$(echo "$episode_name" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
        base="${show_name} - ${y}-${m}-${d} - ${episode_name}"
    elif [[ "$session_key" =~ ^(.*)[[:space:]]([0-9]{4})[_-]([0-9]{2})[_-]([0-9]{2})[_-]([0-9]{2})[_-]([0-9]{2})[_-]([0-9]{2})$ ]]; then
        local show_name="${BASH_REMATCH[1]}"
        local y="${BASH_REMATCH[2]}"
        local m="${BASH_REMATCH[3]}"
        local d="${BASH_REMATCH[4]}"
        show_name=$(echo "$show_name" | sed -E 's/[[:space:]_-]+$//')
        base="${show_name} - ${y}-${m}-${d}"
    fi

    base=$(echo "$base" | sed -E 's/[[:space:]]+/ /g; s/^[[:space:]]+//; s/[[:space:]]+$//; s/[[:space:]_-]+$//')
    echo "$base"
}

file_mtime() { stat --format="%Y" "$1"; }

is_video() {
    local ext="${1##*.}"
    ext="${ext,,}"
    local e
    for e in $VIDEO_EXTENSIONS; do [[ "$e" == "$ext" ]] && return 0; done
    return 1
}

is_sidecar() {
    local ext="${1##*.}"
    ext="${ext,,}"
    local e
    for e in $SIDE_EXTENSIONS; do [[ "$e" == "$ext" ]] && return 0; done
    return 1
}

is_thumb() {
    local ext="${1##*.}"
    ext="${ext,,}"
    local e
    for e in $THUMB_EXTENSIONS; do [[ "$e" == "$ext" ]] && return 0; done
    return 1
}

is_episodic_name() {
    local name="$1"
    [[ "$name" =~ [Ss][0-9]{1,2}[Ee][0-9]{1,3} ]] || [[ "$name" =~ [0-9]{1,2}x[0-9]{1,3} ]]
}

extract_recording_date() {
    local name="$1"
    if [[ "$name" =~ ([0-9]{4})[_-]([0-9]{2})[_-]([0-9]{2})[_-]([0-9]{2})[_-]([0-9]{2})[_-]([0-9]{2}) ]]; then
        echo "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]}"
        return 0
    fi
    if [[ "$name" =~ ([0-9]{4})[_-]([0-9]{2})[_-]([0-9]{2}) ]]; then
        echo "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]}"
        return 0
    fi
    return 1
}

main() {
    local recording_path="${1:?Usage: $0 <recording_path>}"
    if [[ "$recording_path" == /media/recordings/tv/* ]]; then
        LOG_FILE="/media/recordings/tv/emby-post-process.log"
    elif [[ "$recording_path" == /media/recordings/movies/* ]]; then
        LOG_FILE="/media/recordings/movies/emby-post-process.log"
    fi

    # Fall back to /tmp if the target log location cannot be created/written.
    local log_dir
    log_dir="$(dirname "$LOG_FILE")"
    if ! mkdir -p "$log_dir" 2>/dev/null || ! touch "$LOG_FILE" 2>/dev/null; then
        LOG_FILE="/tmp/emby-post-process.log"
    fi

    log "════════ Post-processing started ════════"
    log "Input: $recording_path"
    [[ -f "$recording_path" ]] || die "File not found: $recording_path"
    is_video "$recording_path" || die "Not a recognised video file: $recording_path"

    # Must run before any rename: the timer store references the original path.
    check_recording_health "$recording_path" || true

    local dir file ext stem session_key final_base target_dir
    local recording_date=""
    local dir_base
    dir="$(dirname "$recording_path")"
    file="$(basename "$recording_path")"
    ext="${file##*.}"
    stem="${file%.$ext}"
    session_key="$(stable_key "$stem")"
    final_base="$(canonical_base_name "$session_key")"
    target_dir="$dir"
    dir_base="$(basename "$dir")"

    # For non-guide style recordings in show-root (not an existing Season folder),
    # move files into a year-based season folder: "Season YYYY".
    if ! [[ "$dir_base" =~ ^Season[[:space:]]+ ]]; then
        if ! is_episodic_name "$session_key" && recording_date="$(extract_recording_date "$session_key" 2>/dev/null)"; then
            target_dir="${dir}/Season ${recording_date%%-*}"
        fi
    fi

    log "Session key: \"$session_key\""
    log "Final base:  \"$final_base\""
    log "Directory:   $dir"
    log "Target dir:  $target_dir"

    if [[ "$target_dir" != "$dir" ]]; then
        mkdir -p "$target_dir"
    fi

    declare -a candidates=()
    declare -A mtime_map=()
    while IFS= read -r -d '' f; do
        local fname fext fstem fkey
        fname="$(basename "$f")"
        fext="${fname##*.}"
        fstem="${fname%.$fext}"
        is_video "$f" || continue
        fkey="$(stable_key "$fstem")"
        if [[ "$fkey" == "$session_key" ]]; then
            candidates+=("$f")
            mtime_map["$f"]="$(file_mtime "$f")"
            log "  Candidate: $fname  (key: \"$fkey\", mtime: ${mtime_map[$f]})"
        fi
    done < <(find "$dir" -maxdepth 1 -type f -print0)

    local count="${#candidates[@]}"
    log "Found $count candidate(s)"
    [[ $count -eq 0 ]] && die "No candidates found"

    if [[ $count -eq 1 ]]; then
        if [[ "$target_dir" != "$dir" ]]; then
            local single_dst="${target_dir}/${final_base}.${ext}"
            local max_existing_part=0
            local existing_part
            for existing_part in "${target_dir}/${final_base}-part"*."${ext}"; do
                [[ -f "$existing_part" ]] || continue
                if [[ "$existing_part" =~ -[Pp][Aa][Rr][Tt]([0-9]+)\.${ext}$ ]]; then
                    local pnum="${BASH_REMATCH[1]}"
                    (( pnum > max_existing_part )) && max_existing_part=$pnum
                fi
            done

            # If there is already a multipart set in the target season folder,
            # append this recording as the next part instead of moving unsuffixed.
            if (( max_existing_part > 0 )); then
                local next_part=$(( max_existing_part + 1 ))
                local next_video="${target_dir}/${final_base}-part${next_part}.${ext}"
                log "Single file — appending to existing multipart set as part${next_part}"
                mv "$recording_path" "$next_video"

                local single_stem="${recording_path%.*}"
                local single_nfo="${single_stem}.nfo"
                if [[ -f "$single_nfo" ]] && is_sidecar "$single_nfo"; then
                    log "Single file — appending sidecar as part${next_part}"
                    mv "$single_nfo" "${target_dir}/${final_base}-part${next_part}.nfo"
                fi

                local thumb
                for thumb in "${single_stem}"-thumb.*; do
                    [[ -f "$thumb" ]] || continue
                    is_thumb "$thumb" || continue
                    local thumb_ext="${thumb##*.}"
                    log "Single file — appending thumb as part${next_part}"
                    mv "$thumb" "${target_dir}/${final_base}-part${next_part}-thumb.${thumb_ext}"
                done
            elif [[ -f "$single_dst" ]]; then
                log "Single file collision in season folder — converting to multipart set"

                declare -a merge_sources=("$single_dst" "$recording_path")
                declare -A merge_mtime=()
                local src
                for src in "${merge_sources[@]}"; do
                    merge_mtime["$src"]="$(file_mtime "$src")"
                done

                mapfile -t merge_sorted < <(
                    for src in "${merge_sources[@]}"; do
                        printf '%s\t%s\n' "${merge_mtime[$src]}" "$src"
                    done | sort -n | cut -f2
                )

                declare -a merge_phase2=()
                local i
                for i in "${!merge_sorted[@]}"; do
                    src="${merge_sorted[$i]}"
                    local src_ext="${src##*.}"
                    local part=$(( i + 1 ))
                    local tmp_path="/tmp/.emby_pp_merge_${$}_${i}.${src_ext}"
                    local final_path="${target_dir}/${final_base}-part${part}.${src_ext}"

                    log "  Merge Phase1: $(basename "$src") -> $(basename "$tmp_path")"
                    mv "$src" "$tmp_path"
                    merge_phase2+=("${tmp_path}|${final_path}")

                    local src_stem="${src%.*}"
                    local src_nfo="${src_stem}.nfo"
                    if [[ -f "$src_nfo" ]] && is_sidecar "$src_nfo"; then
                        local tmp_nfo="/tmp/.emby_pp_merge_${$}_${i}.nfo"
                        local final_nfo="${target_dir}/${final_base}-part${part}.nfo"
                        log "  Merge Phase1: $(basename "$src_nfo") -> $(basename "$tmp_nfo")"
                        mv "$src_nfo" "$tmp_nfo"
                        merge_phase2+=("${tmp_nfo}|${final_nfo}")
                    fi

                    local thumb
                    for thumb in "${src_stem}"-thumb.*; do
                        [[ -f "$thumb" ]] || continue
                        is_thumb "$thumb" || continue
                        local thumb_ext="${thumb##*.}"
                        local tmp_thumb="/tmp/.emby_pp_merge_${$}_${i}_thumb.${thumb_ext}"
                        local final_thumb="${target_dir}/${final_base}-part${part}-thumb.${thumb_ext}"
                        log "  Merge Phase1: $(basename "$thumb") -> $(basename "$tmp_thumb")"
                        mv "$thumb" "$tmp_thumb"
                        merge_phase2+=("${tmp_thumb}|${final_thumb}")
                    done
                done

                local pair
                for pair in "${merge_phase2[@]}"; do
                    local tmp_path="${pair%%|*}"
                    local final_path="${pair##*|}"
                    log "  Merge Phase2: $(basename "$tmp_path") -> $(basename "$final_path")"
                    mv "$tmp_path" "$final_path"
                done
            else
                log "Single file — moving into season folder: $(basename "$recording_path")"
                mv "$recording_path" "$single_dst"

                local single_stem="${recording_path%.*}"
                local single_nfo="${single_stem}.nfo"
                if [[ -f "$single_nfo" ]] && is_sidecar "$single_nfo"; then
                    log "Single file — moving sidecar: $(basename "$single_nfo")"
                    mv "$single_nfo" "${target_dir}/${final_base}.nfo"
                fi

                local thumb
                for thumb in "${single_stem}"-thumb.*; do
                    [[ -f "$thumb" ]] || continue
                    is_thumb "$thumb" || continue
                    local thumb_ext="${thumb##*.}"
                    log "Single file — moving thumb: $(basename "$thumb")"
                    mv "$thumb" "${target_dir}/${final_base}-thumb.${thumb_ext}"
                done
            fi
        else
            log "Single file — no renaming required."
        fi
        log "════════ Post-processing complete ════════"
        exit 0
    fi

    local newest_mtime=0
    local f
    for f in "${candidates[@]}"; do
        local mt="${mtime_map[$f]}"
        (( mt > newest_mtime )) && newest_mtime=$mt
    done

    declare -a valid=()
    for f in "${candidates[@]}"; do
        local diff=$(( newest_mtime - mtime_map[$f] ))
        if (( diff <= MAX_AGE_DIFF )); then
            valid+=("$f")
        else
            log "  Excluding (${diff}s older than newest): $(basename "$f")"
        fi
    done

    local valid_count="${#valid[@]}"
    if [[ $valid_count -le 1 ]]; then
        log "Only $valid_count valid candidate(s) after time filter — no renaming."
        log "════════ Post-processing complete ════════"
        exit 0
    fi

    mapfile -t sorted < <(
        for f in "${valid[@]}"; do
            printf '%s\t%s\n' "${mtime_map[$f]}" "$f"
        done | sort -n | cut -f2
    )

    log "Renaming ${#sorted[@]} part(s)..."

    declare -a phase2=()
    local i
    for i in "${!sorted[@]}"; do
        local src="${sorted[$i]}"
        local src_ext="${src##*.}"
        local part=$(( i + 1 ))
        local final_name="${final_base}-part${part}.${src_ext}"
        local final_path="${target_dir}/${final_name}"
        local tmp_path="/tmp/.emby_pp_${$}_${i}.${src_ext}"
        log "  Phase1: $(basename "$src") -> $(basename "$tmp_path")"
        mv "$src" "$tmp_path"
        phase2+=("${tmp_path}|${final_path}")

        # Rename matching sidecar metadata file with the same part index.
        local src_stem="${src%.*}"
        local src_nfo="${src_stem}.nfo"
        if [[ -f "$src_nfo" ]] && is_sidecar "$src_nfo"; then
            local final_nfo="${target_dir}/${final_base}-part${part}.nfo"
            local tmp_nfo="/tmp/.emby_pp_${$}_${i}.nfo"
            log "  Phase1: $(basename "$src_nfo") -> $(basename "$tmp_nfo")"
            mv "$src_nfo" "$tmp_nfo"
            phase2+=("${tmp_nfo}|${final_nfo}")
        fi

        local thumb
        for thumb in "${src_stem}"-thumb.*; do
            [[ -f "$thumb" ]] || continue
            is_thumb "$thumb" || continue
            local thumb_ext="${thumb##*.}"
            local tmp_thumb="/tmp/.emby_pp_${$}_${i}_thumb.${thumb_ext}"
            local final_thumb="${target_dir}/${final_base}-part${part}-thumb.${thumb_ext}"
            log "  Phase1: $(basename "$thumb") -> $(basename "$tmp_thumb")"
            mv "$thumb" "$tmp_thumb"
            phase2+=("${tmp_thumb}|${final_thumb}")
        done
    done

    local pair
    for pair in "${phase2[@]}"; do
        local tmp_path="${pair%%|*}"
        local final_path="${pair##*|}"
        log "  Phase2: $(basename "$tmp_path") -> $(basename "$final_path")"
        mv "$tmp_path" "$final_path"
    done

    log "════════ Post-processing complete ════════"
    log "Final files:"
    for f in "${target_dir}/${final_base}-part"*.*; do
        [[ -f "$f" ]] && log "  $(basename "$f")"
    done
}

main "$@"
