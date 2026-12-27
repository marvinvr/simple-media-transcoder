#!/bin/zsh
set -u

# Apple VideoToolbox quality scale: higher = better quality and larger files.
# 80 measured near-transparent on 1080p Blu-ray remuxes (VMAF ~97-98, grainy
# film included); 65-70 visibly smeared grain and dark scenes. Files where 80
# is not smaller than the source are kept untouched anyway.
QUALITY="${QUALITY:-80}"

# Maximum keyframe interval in frames (~5 s at 23.976 fps). Without it ffmpeg's
# default of 12 put a keyframe every 0.5 s, wasting ~15-20% of the bits.
GOP_FRAMES="${GOP_FRAMES:-120}"

# Width of the terminal progress bar.
BAR_WIDTH="${BAR_WIDTH:-32}"

case "$QUALITY" in
  ''|*[!0-9]*)
    echo "ERROR: QUALITY must be an integer between 1 and 100."
    exit 1
    ;;
esac

if (( QUALITY < 1 || QUALITY > 100 )); then
  echo "ERROR: QUALITY must be between 1 and 100."
  exit 1
fi

case "$BAR_WIDTH" in
  ''|*[!0-9]*)
    echo "ERROR: BAR_WIDTH must be a positive integer."
    exit 1
    ;;
esac

if (( BAR_WIDTH < 1 )); then
  echo "ERROR: BAR_WIDTH must be a positive integer."
  exit 1
fi

if ! command -v ffmpeg >/dev/null 2>&1 || \
   ! command -v ffprobe >/dev/null 2>&1; then
  echo "ERROR: ffmpeg and ffprobe are required. Install them with:"
  echo "       brew install ffmpeg"
  exit 1
fi

if ! ffmpeg -hide_banner -encoders 2>/dev/null | \
     grep -q "hevc_videotoolbox"; then
  echo "ERROR: This FFmpeg installation does not expose hevc_videotoolbox."
  exit 1
fi

# Use a progress bar in Terminal, but keep redirected cron logs readable.
INTERACTIVE=0
[[ -t 1 ]] && INTERACTIVE=1
PROGRESS_ACTIVE=0

# Machine-readable event output for the SMT background service. When SMT_MACHINE=1
# (set by the daemon) the script emits one structured "@@SMT" line per event on
# stdout, in addition to the normal human output, so the daemon can drive a live
# web UI and persist results. Interactive and cron behavior are unchanged when
# SMT_MACHINE is unset.
SMT_MACHINE="${SMT_MACHINE:-0}"
case "$SMT_MACHINE" in
  ''|*[!0-9]*) SMT_MACHINE=0 ;;
esac

# Operating mode for the SMT daemon. Empty = legacy standalone behavior (scan
# every library argument, then transcode serially in one process). The daemon
# drives two narrower modes so it can run several encodes at once:
#   scan  — scan ONE library and emit a "queue_item" event for every file that
#           needs transcoding (after pre-filtering the worklog), then exit.
#   file  — transcode exactly ONE already-scanned file, described via SMT_FILE,
#           SMT_LIBRARY, SMT_CODEC, SMT_RES and SMT_DURATION, then exit.
SMT_MODE="${SMT_MODE:-}"

# Worklog skip set, loaded from SMT_SKIP_FILE (written by the daemon): maps a
# library-relative path to the file size that was skipped at the current quality
# on a previous run. A file lands here for one of two reasons (SMT_SKIP_REASONS):
#   kept   — HEVC output was not smaller, so we deliberately kept the original.
#   failed — it kept failing to encode, so we stop retrying it every run.
#   settled — stage 2 (x265) already had its attempt.
# A fourth reason is the opposite of a skip: "stage2" lists a file (possibly an
# earlier HEVC output of this tool) that stage 1 handled and that still needs its
# one x265 attempt; it is queued with stage=2 after passing the usual guards.
# Otherwise we skip it during scanning so we never waste time re-probing or
# re-encoding a file we already decided not to touch. Keying on the relative path
# (not the absolute host path) keeps the skip set valid even if the library is
# mounted at a different location; matching on size means a file swapped in under
# the same name is re-evaluated.
typeset -gA SMT_SKIP_SIZES
typeset -gA SMT_SKIP_REASONS
typeset -gA SMT_SKIP_S1
SMT_SKIP_LOADED=0

# Which decode path produced the last successful encode (hardware|software|-).
LAST_DECODE_MODE="-"

# The temp output and error log of the file currently being encoded. A TERM/INT
# from the daemon uses these to clean up a half-written sidecar before exiting.
CURRENT_TEMP=""
CURRENT_ERROR_LOG=""

# Video encoder encode_file uses: videotoolbox (stage 1) or x265 (stage 2), and
# the audio arguments plan_audio chose for stage 2.
ENCODER="videotoolbox"
typeset -ga AUDIO_ARGS EXPECTED_AUDIO CONVERTED_AUDIO

# Encode an arbitrary string for safe single-line transport (paths may contain
# spaces, tabs, quotes, or non-UTF8 bytes). The daemon base64-decodes it.
smt_b64() {
  printf '%s' "$1" | base64 | tr -d '\n'
}

# Emit one tab-delimited event line: "@@SMT<TAB>type<TAB>k=v<TAB>k=v...".
emit() {
  (( SMT_MACHINE )) || return 0
  local LINE="@@SMT"$'\t'"$1"
  shift
  local FIELD
  for FIELD in "$@"; do
    LINE+=$'\t'"$FIELD"
  done
  printf '%s\n' "$LINE"
}

# Load the worklog skip set from SMT_SKIP_FILE. Each line is
# "<size><TAB><base64 relative path>[<TAB><reason>[<TAB><stage 1 size>]]"; base64
# keeps arbitrary bytes in paths intact. The stage 1 size only matters for reason
# "stage2" (see SMT_S1_SIZE). Safe to call repeatedly — reads the file once.
load_skip_set() {
  (( SMT_SKIP_LOADED )) && return 0
  SMT_SKIP_LOADED=1
  local SKIP_FILE="${SMT_SKIP_FILE:-}"
  [[ -n "$SKIP_FILE" && -r "$SKIP_FILE" ]] || return 0
  local SIZE B64 REASON S1 DECODED_REL
  while IFS=$'\t' read -r SIZE B64 REASON S1; do
    [[ -z "$B64" ]] && continue
    DECODED_REL="$(printf '%s' "$B64" | base64 -d 2>/dev/null)" || continue
    [[ -z "$DECODED_REL" ]] && continue
    SMT_SKIP_SIZES[$DECODED_REL]="$SIZE"
    SMT_SKIP_REASONS[$DECODED_REL]="${REASON:-kept}"
    SMT_SKIP_S1[$DECODED_REL]="${S1:-0}"
  done < "$SKIP_FILE"
}

smt_cleanup_on_signal() {
  # Kill the in-flight ffmpeg (and the progress-reading subshell) so the run
  # aborts immediately instead of falling through to the next queued file, then
  # remove the half-written sidecar before exiting.
  pkill -P $$ 2>/dev/null
  [[ -n "$CURRENT_TEMP" ]] && rm -f "$CURRENT_TEMP"
  [[ -n "$CURRENT_ERROR_LOG" ]] && rm -f "$CURRENT_ERROR_LOG" "$CURRENT_ERROR_LOG.verify"
  exit 143
}

if (( SMT_MACHINE )); then
  trap 'smt_cleanup_on_signal' TERM INT
fi

print_banner() {
  if (( INTERACTIVE )); then
    printf '\033[1;36m'
    printf '   _____ __  ________\n'
    printf '  / ___//  |/  /_  __/\n'
    printf '  \\__ \\/ /|_/ / / /\n'
    printf ' ___/ / /  / / / /\n'
    printf '/____/_/  /_/ /_/\n'
    printf '\033[0m\033[1m   simple-media-transcoder\033[0m\n'
    printf '\033[2m   HEVC library cleanup by marvinvr\033[0m\n'
    printf '\033[2m   \033]8;;https://marvinvr.ch\033\\marvinvr.ch\033]8;;\033\\\033[0m\n\n'
  else
    printf 'simple-media-transcoder by marvinvr\n'
    printf 'https://marvinvr.ch\n\n'
  fi
}

video_codec() {
  ffprobe \
    -v error \
    -select_streams V:0 \
    -show_entries stream=codec_name \
    -of default=noprint_wrappers=1:nokey=1 \
    "$1" 2>/dev/null |
    head -n 1
}

video_resolution() {
  ffprobe \
    -v error \
    -select_streams V:0 \
    -show_entries stream=width,height \
    -of csv=s=x:p=0 \
    "$1" 2>/dev/null |
    head -n 1
}

video_duration() {
  ffprobe \
    -v error \
    -show_entries format=duration \
    -of default=noprint_wrappers=1:nokey=1 \
    "$1" 2>/dev/null |
    awk 'NR == 1 && $1 ~ /^[0-9]+([.][0-9]+)?$/ { printf "%.0f\n", $1 }'
}

# Actual length in whole seconds of the primary video stream, measured from its
# packet timestamps: the first packet, and the last packet found by reading from
# FROM seconds to the end of the file. Unlike the container duration this does
# not trust the header, which can be wrong: a 5079 s source whose header said
# 591 s was "verified" against 591 s and replaced by a 591 s encode. If the
# header understates the length, reading from FROM simply continues to EOF.
video_span() {
  local FILE="$1"
  local FROM="${2:-0}"
  local FIRST=""
  local LAST=""

  FIRST="$(ffprobe -v error -select_streams V:0 -read_intervals '%+#1' \
    -show_entries packet=pts_time -of csv=p=0 "$FILE" 2>/dev/null |
    awk '$1 ~ /^-?[0-9]+([.][0-9]+)?$/ { print $1; exit }')"
  LAST="$(ffprobe -v error -select_streams V:0 -read_intervals "${FROM}%" \
    -show_entries packet=pts_time -of csv=p=0 "$FILE" 2>/dev/null |
    awk '$1 ~ /^-?[0-9]+([.][0-9]+)?$/ && ($1 + 0 > M || !N) { M = $1 + 0; N = 1 } END { print M + 0 }')"

  awk -v f="${FIRST:-0}" -v l="${LAST:-0}" \
    'BEGIN { s = l - f; printf "%d\n", (s > 0 ? s : 0) }'
}

# Number of packets (= frames for progressive sources) in the primary video
# stream, counted by demuxing the whole file. Prints 0 if it cannot be read.
video_packet_count() {
  ffprobe \
    -v error \
    -select_streams V:0 \
    -count_packets \
    -show_entries stream=nb_read_packets \
    -of csv=p=0 \
    "$1" 2>/dev/null |
    awk -F',' 'NR == 1 && $1 ~ /^[0-9]+$/ { print $1; exit } END { if (NR == 0) print 0 }'
}

# Average frame rate of the primary video stream as a decimal (e.g. 23.976).
# Used to derive encode progress from the frame counter when ffmpeg reports
# out_time as "N/A" — common with the VideoToolbox hardware-decode pipeline,
# which leaves out_time/speed/bitrate as N/A while frame/fps keep counting.
# Prints 0 when the rate cannot be determined.
video_frame_rate() {
  ffprobe \
    -v error \
    -select_streams V:0 \
    -show_entries stream=avg_frame_rate \
    -of default=noprint_wrappers=1:nokey=1 \
    "$1" 2>/dev/null |
    awk -F'/' 'NR == 1 {
      if ($2 + 0 > 0) { printf "%.6f\n", $1 / $2; }
      else if ($1 ~ /^[0-9.]+$/) { printf "%.6f\n", $1; }
      else { print "0"; }
      exit
    }'
}

# List input stream indices whose codec ffmpeg cannot identify (codec_name
# "unknown"). Such streams — e.g. subtitle tracks tagged [0][0][0][0] in some
# WEBDL remuxes — carry no usable data and cannot be stream-copied: copying one
# makes the muxer abort the WHOLE file with "Subtitle codec none (0) is not
# supported" / "Could not write header". We drop them from the output with
# negative maps (see encode_file). Prints one index per line, empty if none.
unmuxable_stream_indices() {
  ffprobe \
    -v error \
    -show_entries stream=index,codec_name \
    -of csv=p=0 \
    "$1" 2>/dev/null |
    awk -F',' '$2 == "unknown" { print $1 }'
}

# Print why a (non-HEVC) source must NOT be re-encoded, or nothing if it is
# safe. The encode is a plain 8-bit SDR 4:2:0 progressive HEVC encode, so
# anything else would be degraded: 10-bit/4:2:2 gets banding, HDR10/HLG/Dolby
# Vision loses its metadata and tone, interlaced video gets its fields baked in
# as progressive frames, >1080p is out of scope, and AV1/VP9 are already as
# efficient as HEVC (re-encoding only adds generation loss).
unsafe_source_reason() {
  ffprobe \
    -v error \
    -select_streams V:0 \
    -show_entries stream=codec_name,width,height,pix_fmt,color_transfer,color_primaries,field_order:stream_side_data=side_data_type \
    -of default=noprint_wrappers=1 \
    "$1" 2>/dev/null |
    awk -F'=' '
      $1 == "codec_name" && C == "" { C = $2 }
      $1 == "width" && W == "" { W = $2 }
      $1 == "height" && H == "" { H = $2 }
      $1 == "pix_fmt" && P == "" { P = $2 }
      $1 == "color_transfer" && T == "" { T = $2 }
      $1 == "color_primaries" && PR == "" { PR = $2 }
      $1 == "field_order" && F == "" { F = $2 }
      $1 == "side_data_type" && $2 ~ /DOVI|Dolby/ { DV = 1 }
      END {
        if (C == "av1" || C == "vp9") { print "Already efficient codec (" C ")"; exit }
        if (W + 0 > 1920 || H + 0 > 1080) { print "Larger than 1080p (" W "x" H ")"; exit }
        if (P != "yuv420p" && P != "yuvj420p") { print "Not 8-bit 4:2:0 (" P ")"; exit }
        if (T == "smpte2084" || T == "arib-std-b67" || PR == "bt2020" || DV) { print "HDR / wide gamut / Dolby Vision"; exit }
        if (F == "tt" || F == "bb" || F == "tb" || F == "bt") { print "Interlaced (" F ")"; exit }
      }'
}

# Count the audio and subtitle streams ffmpeg can identify, printed as
# "<audio> <subtitle>". Streams with codec_name "unknown" are excluded because
# encode_file drops them (see unmuxable_stream_indices), so a source and a
# complete encode of it always produce the same counts.
stream_counts() {
  ffprobe \
    -v error \
    -show_entries stream=codec_name,codec_type \
    -of compact=p=0 \
    "$1" 2>/dev/null |
    awk -F'|' '
      {
        NAME = ""; TYPE = ""
        for (I = 1; I <= NF; I++) {
          split($I, KV, "=")
          if (KV[1] == "codec_name") NAME = KV[2]
          else if (KV[1] == "codec_type") TYPE = KV[2]
        }
        if (NAME == "unknown") next
        if (TYPE == "audio") A++
        else if (TYPE == "subtitle") S++
      }
      END { printf "%d %d\n", A, S }'
}

relative_path() {
  local FILE="$1"

  if [[ "$LIBRARY" == "/" ]]; then
    printf '%s' "${FILE#/}"
  else
    printf '%s' "${FILE#"$LIBRARY"/}"
  fi
}

show_progress() {
  local COMPLETED="$1"
  local TOTAL="$2"
  local STATUS="${3:-}"
  local DETAIL="${4:-}"
  local PERCENT=0
  local FILLED=0
  local EMPTY=0
  local BAR=""
  local PREFIX=""
  local I

  if (( ! INTERACTIVE )); then
    return
  fi

  if (( TOTAL > 0 )); then
    PERCENT=$(( COMPLETED * 100 / TOTAL ))
  fi

  FILLED=$(( PERCENT * BAR_WIDTH / 100 ))
  EMPTY=$(( BAR_WIDTH - FILLED ))

  for (( I = 0; I < FILLED; I++ )); do
    BAR+="█"
  done

  for (( I = 0; I < EMPTY; I++ )); do
    BAR+="░"
  done

  PREFIX="$(printf '[%s] %3d%%  %d/%d  ' \
    "$BAR" "$PERCENT" "$COMPLETED" "$TOTAL")"

  printf '\033[u\033[J'
  printf '%s\n%s' "$PREFIX" "$STATUS"
  if [[ -n "$DETAIL" ]]; then
    printf '\n%s' "$DETAIL"
  fi
  PROGRESS_ACTIVE=1
}

finish_item() {
  local COMPLETED="$1"
  local TOTAL="$2"
  local STATUS="$3"
  local PERCENT=0

  if (( TOTAL > 0 )); then
    PERCENT=$(( COMPLETED * 100 / TOTAL ))
  fi

  if (( INTERACTIVE )); then
    show_progress "$COMPLETED" "$TOTAL" "$STATUS"
  else
    printf '[%3d%%] %d/%d  %s\n' \
      "$PERCENT" "$COMPLETED" "$TOTAL" "$STATUS"
  fi
}

finish_progress() {
  if (( INTERACTIVE && PROGRESS_ACTIVE )); then
    printf '\n'
    printf '\033[s'
    PROGRESS_ACTIVE=0
  fi
}

print_detail() {
  local MESSAGE="$1"

  if (( INTERACTIVE )); then
    finish_progress
    printf '%s\n' "$MESSAGE"
    printf '\033[s'
  else
    printf '%s\n' "$MESSAGE"
  fi
}

format_duration() {
  local TOTAL_SECONDS="${1:-0}"
  local HOURS=0
  local MINUTES=0
  local SECONDS=0

  case "$TOTAL_SECONDS" in
    ''|*[!0-9]*)
      printf '%s' '--:--:--'
      return
      ;;
  esac

  HOURS=$(( TOTAL_SECONDS / 3600 ))
  MINUTES=$(( (TOTAL_SECONDS % 3600) / 60 ))
  SECONDS=$(( TOTAL_SECONDS % 60 ))

  printf '%02d:%02d:%02d' "$HOURS" "$MINUTES" "$SECONDS"
}

show_encode_progress() {
  local COMPLETED="$1"
  local TOTAL="$2"
  local STATUS="$3"
  local DURATION_SECONDS="$4"
  local OUT_TIME_US="${5:-0}"
  local FPS="${6:-?}"
  local SPEED="${7:-?}"
  local OUT_SECONDS=0
  local FILE_PERCENT_TEXT=""
  local DETAIL=""

  case "$OUT_TIME_US" in
    ''|*[!0-9]*)
      OUT_TIME_US=0
      ;;
  esac

  OUT_SECONDS=$(( OUT_TIME_US / 1000000 ))

  if [[ "$FPS" == "N/A" || -z "$FPS" ]]; then
    FPS="?"
  fi

  if [[ "$SPEED" == "N/A" || -z "$SPEED" ]]; then
    SPEED="?"
  fi

  case "$DURATION_SECONDS" in
    ''|*[!0-9]*|0)
      FILE_PERCENT_TEXT="--%"
      ;;
    *)
      if (( OUT_SECONDS > DURATION_SECONDS )); then
        OUT_SECONDS="$DURATION_SECONDS"
      fi
      FILE_PERCENT_TEXT="$(( OUT_SECONDS * 100 / DURATION_SECONDS ))%"
      ;;
  esac

  DETAIL="$(printf 'Current file: %s  %s / %s  %s fps  %s' \
    "$FILE_PERCENT_TEXT" \
    "$(format_duration "$OUT_SECONDS")" \
    "$(format_duration "$DURATION_SECONDS")" \
    "$FPS" \
    "$SPEED")"

  show_progress "$COMPLETED" "$TOTAL" "$STATUS" "$DETAIL"
}

encode_file() {
  local DECODE_MODE="$1"
  local INPUT="$2"
  local OUTPUT="$3"
  local MUXER="$4"
  local COMPLETED="$5"
  local TOTAL="$6"
  local STATUS="$7"
  local DURATION_SECONDS="$8"
  shift 8

  local -a EXTRA_ARGS
  local -a INPUT_ARGS
  local KEY=""
  local VALUE=""
  local OUT_TIME_US=0
  local FRAME=0
  local FPS="?"
  local SPEED="?"
  local -a PIPE_STATUS

  EXTRA_ARGS=("$@")
  INPUT_ARGS=()

  if [[ "$DECODE_MODE" == "hardware" ]]; then
    INPUT_ARGS=(
      -hwaccel videotoolbox
      -hwaccel_output_format videotoolbox_vld
    )
  fi

  # Source frame rate and a wall-clock anchor, used to keep progress moving when
  # ffmpeg reports out_time/speed as N/A (see video_frame_rate). Resolved before
  # the encode so they are visible inside the progress-reading subshell below.
  local FRAME_RATE
  FRAME_RATE="$(video_frame_rate "$INPUT")"
  local PROG_START=$SECONDS

  # Drop any streams ffmpeg cannot identify (see unmuxable_stream_indices) with
  # negative maps, so a single junk track does not abort the whole encode.
  local -a DROP_ARGS
  local DROP_IDX
  DROP_ARGS=()
  for DROP_IDX in ${(f)"$(unmuxable_stream_indices "$INPUT")"}; do
    [[ -n "$DROP_IDX" ]] && DROP_ARGS+=(-map "-0:$DROP_IDX")
  done

  # Stage 2 trades speed for size: x265 handles film grain at a fraction of the
  # bitrate VideoToolbox needs (10-bit also avoids banding). log-level=error
  # keeps its banner out of the error log, where any line counts as a failure.
  # The copied BPS/size tags would describe the old video track.
  local -a VIDEO_ARGS
  if [[ "$ENCODER" == "x265" ]]; then
    VIDEO_ARGS=(
      -c:V:0 libx265
      -preset:V:0 medium
      -crf:V:0 24
      -pix_fmt:V:0 yuv420p10le
      -x265-params:V:0 log-level=error
      -metadata:s:v:0 BPS= -metadata:s:v:0 NUMBER_OF_BYTES=
      -metadata:s:v:0 BPS-eng= -metadata:s:v:0 NUMBER_OF_BYTES-eng=
      "${AUDIO_ARGS[@]}"
    )
  else
    VIDEO_ARGS=(-c:V:0 hevc_videotoolbox -q:V:0 "$QUALITY" -g:V:0 "$GOP_FRAMES")
  fi

  # Map every stream EXCEPT attached pictures (cover art / poster thumbnails).
  # Lowercase v selects those too; uppercase V excludes them. Some libraries ship
  # remuxes whose embedded MJPEG cover art has an unreadable/oversized JPEG header,
  # and copying it makes the matroska muxer abort the whole file with
  # "dimensions not set" -> "Could not write header". Cover art is cosmetic and
  # regenerated by media servers, so dropping it is safe and unblocks the encode.
  # The "?" on each map keeps the file valid when a stream type is absent. NOTE:
  # the specifiers MUST stay single-quoted — this is zsh, where a bare "?" is a
  # glob and an unquoted 0:V? aborts the command with "no matches found".
  ffmpeg \
    -hide_banner \
    -loglevel error \
    -stats_period 1 \
    -progress pipe:1 \
    -nostdin \
    -y \
    "${INPUT_ARGS[@]}" \
    -i "$INPUT" \
    -map '0:V?' \
    -map '0:a?' \
    -map '0:s?' \
    -map '0:t?' \
    -map '0:d?' \
    "${DROP_ARGS[@]}" \
    -map_metadata 0 \
    -map_chapters 0 \
    -c copy \
    "${VIDEO_ARGS[@]}" \
    "${EXTRA_ARGS[@]}" \
    -f "$MUXER" \
    "$OUTPUT" |
    while IFS='=' read -r KEY VALUE; do
      case "$KEY" in
        frame)
          FRAME="$VALUE"
          ;;
        fps)
          FPS="$VALUE"
          ;;
        out_time_ms|out_time_us)
          OUT_TIME_US="$VALUE"
          ;;
        speed)
          SPEED="$VALUE"
          ;;
        progress)
          # Output position in whole seconds. ffmpeg's VideoToolbox HW-decode
          # pipeline frequently reports out_time as N/A even while frame/fps
          # keep advancing, so fall back to (frame / source fps) to keep the
          # percentage and ETA from stalling at zero.
          local PROG_OUT=0
          case "$OUT_TIME_US" in
            ''|*[!0-9]*) PROG_OUT=0 ;;
            *) PROG_OUT=$(( OUT_TIME_US / 1000000 )) ;;
          esac
          if (( PROG_OUT == 0 )) && [[ "$FRAME" == <-> ]] && (( FRAME > 0 )); then
            PROG_OUT=$(awk -v f="$FRAME" -v r="$FRAME_RATE" \
              'BEGIN { if (r + 0 > 0) printf "%d", f / r; else print 0 }')
          fi
          if (( DURATION_SECONDS > 0 && PROG_OUT > DURATION_SECONDS )); then
            PROG_OUT=$DURATION_SECONDS
          fi

          # Prefer ffmpeg's speed; when it is N/A, derive it from output
          # position versus wall-clock time so the ETA can still be computed.
          local PROG_SPEED="$SPEED"
          if [[ "$SPEED" == "N/A" || "$SPEED" == "?" || -z "$SPEED" ]]; then
            local WALL=$(( SECONDS - PROG_START ))
            if (( WALL > 0 && PROG_OUT > 0 )); then
              PROG_SPEED="$(awk -v o="$PROG_OUT" -v w="$WALL" \
                'BEGIN { printf "%.2fx", o / w }')"
            else
              PROG_SPEED="?"
            fi
          fi

          show_encode_progress "$COMPLETED" "$TOTAL" "$STATUS" \
            "$DURATION_SECONDS" "$(( PROG_OUT * 1000000 ))" "$FPS" "$PROG_SPEED"
          if (( SMT_MACHINE )); then
            local PROG_PCT=0
            if (( DURATION_SECONDS > 0 )); then
              PROG_PCT=$(( PROG_OUT * 100 / DURATION_SECONDS ))
            fi
            emit file_prog "pct=$PROG_PCT" "out=$PROG_OUT" \
              "dur=$DURATION_SECONDS" "fps=$FPS" "speed=$PROG_SPEED"
          fi
          ;;
      esac
    done

  PIPE_STATUS=("${pipestatus[@]}")
  return "${PIPE_STATUS[1]}"
}

# Map a lowercase file extension to its ffmpeg muxer and any container-specific
# encoder arguments. Sets MUXER and EXTRA_ARGS in the caller's scope and returns
# non-zero for unsupported containers. Shared by the library run and the tryout.
select_muxer() {
  local EXT="$1"

  case "$EXT" in
    mkv)
      MUXER="matroska"
      EXTRA_ARGS=()
      ;;
    mp4|m4v)
      MUXER="mp4"
      EXTRA_ARGS=(-tag:V:0 hvc1)
      ;;
    mov)
      MUXER="mov"
      EXTRA_ARGS=(-tag:V:0 hvc1)
      ;;
    *)
      return 1
      ;;
  esac
}

# Encode INPUT to OUTPUT, trying hardware decoding first and falling back to
# software decoding (HEVC encoding stays on the hardware encoder either way).
# ffmpeg stderr is captured in ERROR_LOG. Returns the encoder's exit status.
# Shared by the library run and the single-file tryout.
encode_with_fallback() {
  local INPUT="$1"
  local OUTPUT="$2"
  local MUXER="$3"
  local COMPLETED="$4"
  local TOTAL="$5"
  local STATUS="$6"
  local DURATION_SECONDS="$7"
  local ERROR_LOG="$8"
  local RETRY_STATUS="$9"
  shift 9

  local -a EXTRA_ARGS
  EXTRA_ARGS=("$@")

  # Attempt hardware decoding and hardware encoding first. ffmpeg runs with
  # -loglevel error, so anything in the log means something went wrong even when
  # it exits 0 — VideoToolbox decode errors can leave corrupt or missing frames
  # without failing the encode. Only a clean hardware run is trusted; otherwise
  # the file is re-encoded with the more forgiving software decoder. [mjpeg]
  # lines are ignored: they come from probing broken embedded cover art, which
  # encode_file drops anyway, and would otherwise force every such file through
  # a pointless second encode.
  # x265 needs the frames in main memory anyway, so it only decodes in software.
  if [[ "$ENCODER" != "x265" ]] && encode_file hardware \
    "$INPUT" "$OUTPUT" "$MUXER" \
    "$COMPLETED" "$TOTAL" "$STATUS" \
    "$DURATION_SECONDS" \
    "${EXTRA_ARGS[@]}" \
    2>"$ERROR_LOG"
  then
    if ! grep -qv '^\[mjpeg @' "$ERROR_LOG" 2>/dev/null; then
      LAST_DECODE_MODE="hardware"
      return 0
    fi
    printf '%s\n' "--- hardware decode exited 0 but reported errors; retrying with software decode ---" >> "$ERROR_LOG"
  fi

  rm -f "$OUTPUT"

  show_progress "$COMPLETED" "$TOTAL" "$RETRY_STATUS"

  # Lines already in the log belong to the hardware attempt; only lines the
  # software attempt adds are judged below.
  local HW_LOG_LINES=0
  [[ -f "$ERROR_LOG" ]] && HW_LOG_LINES=$(( $(wc -l < "$ERROR_LOG") ))

  # Fall back to software decoding, but continue using hardware HEVC encoding.
  # Like the hardware run, an exit 0 is only trusted when the software decoder
  # logged nothing either: errors here mean the source itself does not decode
  # cleanly, and the original is kept rather than baking the damage in.
  if encode_file software \
    "$INPUT" "$OUTPUT" "$MUXER" \
    "$COMPLETED" "$TOTAL" "$RETRY_STATUS" \
    "$DURATION_SECONDS" \
    "${EXTRA_ARGS[@]}" \
    2>>"$ERROR_LOG"
  then
    LAST_DECODE_MODE="software"
    if ! tail -n +$(( HW_LOG_LINES + 1 )) "$ERROR_LOG" 2>/dev/null | \
         grep -qv '^\[mjpeg @'; then
      return 0
    fi
    printf '%s\n' "--- software decode also reported errors; keeping the original ---" >> "$ERROR_LOG"
  fi

  return 1
}

# Fully decode the primary video stream of FILE in software, exiting on the
# first decode error (-xerror). Prints the number of decoded frames. Returns
# non-zero when ffmpeg fails or logs anything at error level (written to LOG).
decode_check() {
  local FILE="$1"
  local LOG="$2"
  local PROGRESS=""
  local RC=0

  PROGRESS="$(ffmpeg \
    -hide_banner \
    -nostdin \
    -nostats \
    -loglevel error \
    -xerror \
    -i "$FILE" \
    -map '0:V:0' \
    -f null \
    -progress pipe:1 \
    - 2>"$LOG")"
  RC=$?

  printf '%s\n' "$PROGRESS" | awk -F'=' '$1 == "frame" { F = $2 } END { printf "%d\n", F + 0 }'

  (( RC == 0 )) || return 1
  [[ -s "$LOG" ]] && return 1
  return 0
}

print_section() {
  local TITLE="$1"

  finish_progress
  if (( INTERACTIVE )); then
    printf '\033[1m== %s ==\033[0m\n' "$TITLE"
    printf '\033[s'
  else
    printf '== %s ==\n' "$TITLE"
  fi
}

# Probe one media file and classify it. Emits exactly one machine event:
#   queue_item  — needs transcoding (carries codec/res/dur)
#   scan_skip   — skipped, with reason=worklog|hevc|other
# It also appends to the TRANSCODE_* arrays and bumps the SKIPPED_* counters, but
# those parent-side effects only take hold when the probe runs in the foreground
# (serial scan). In a background probe job they are discarded with the subshell;
# the daemon instead tallies everything from the emitted events. SCAN_TOTAL and
# the counters/arrays are resolved via the caller's (scan_library) scope.
scan_probe_one() {
  local FILE="$1"
  local INDEX="$2"
  local LIBRARY="$3"
  local RELATIVE_PATH CODEC RESOLUTION DURATION EXT CURRENT_SIZE
  local STAGE=1 S1_SIZE=0

  RELATIVE_PATH="$(relative_path "$FILE")"

  # Worklog skip: same file (relative path + size) was already handled at this
  # quality on a previous run and flagged not to retry — either the HEVC output
  # was not smaller (kept) or it kept failing to encode (failed). Keying on the
  # relative path survives library mount-point changes.
  if [[ -n "${SMT_SKIP_SIZES[$RELATIVE_PATH]:-}" ]]; then
    CURRENT_SIZE="$(stat -f '%z' "$FILE" 2>/dev/null || printf '0')"
    if [[ "${SMT_SKIP_SIZES[$RELATIVE_PATH]}" != "$CURRENT_SIZE" ]]; then
      : # Different bytes under the same name: evaluate it from scratch.
    elif [[ "${SMT_SKIP_REASONS[$RELATIVE_PATH]}" == "stage2" ]]; then
      STAGE=2
      S1_SIZE="${SMT_SKIP_S1[$RELATIVE_PATH]:-0}"
    else
      SKIPPED_WORKLOG=$(( SKIPPED_WORKLOG + 1 ))
      emit scan_skip "reason=worklog" "rel_b64=$(smt_b64 "$RELATIVE_PATH")"
      local SKIP_MSG
      if [[ "${SMT_SKIP_REASONS[$RELATIVE_PATH]:-kept}" == "failed" ]]; then
        SKIP_MSG="SCAN SKIP: Kept failing on previous runs (q$QUALITY): $RELATIVE_PATH"
      elif [[ "${SMT_SKIP_REASONS[$RELATIVE_PATH]:-kept}" == "settled" ]]; then
        SKIP_MSG="SCAN SKIP: Settled by stage 2: $RELATIVE_PATH"
      else
        SKIP_MSG="SCAN SKIP: Kept on a previous run (q$QUALITY): $RELATIVE_PATH"
      fi
      finish_item "$INDEX" "$SCAN_TOTAL" "$SKIP_MSG"
      return 0
    fi
  fi

  CODEC="$(video_codec "$FILE")"
  RESOLUTION="$(video_resolution "$FILE")"
  DURATION="$(video_duration "$FILE")"
  [[ -z "$DURATION" ]] && DURATION=0

  if [[ -z "$CODEC" || -z "$RESOLUTION" ]]; then
    SKIPPED_OTHER=$(( SKIPPED_OTHER + 1 ))
    emit scan_skip "reason=other" "rel_b64=$(smt_b64 "$RELATIVE_PATH")"
    finish_item "$INDEX" "$SCAN_TOTAL" \
      "SCAN SKIP: Could not inspect: $RELATIVE_PATH"
    return 0
  fi

  # ffprobe reports both H.265 and HEVC as "hevc". Only an own stage 1 output
  # that still needs its x265 attempt may pass.
  if [[ "$CODEC" == "hevc" && "$STAGE" != "2" ]]; then
    SKIPPED_HEVC=$(( SKIPPED_HEVC + 1 ))
    emit scan_skip "reason=hevc" "rel_b64=$(smt_b64 "$RELATIVE_PATH")"
    finish_item "$INDEX" "$SCAN_TOTAL" \
      "SCAN SKIP: Already HEVC: $RELATIVE_PATH"
    return 0
  fi

  local UNSAFE_REASON
  UNSAFE_REASON="$(unsafe_source_reason "$FILE")"
  if [[ -n "$UNSAFE_REASON" ]]; then
    SKIPPED_OTHER=$(( SKIPPED_OTHER + 1 ))
    emit scan_skip "reason=other" "rel_b64=$(smt_b64 "$RELATIVE_PATH")"
    finish_item "$INDEX" "$SCAN_TOTAL" \
      "SCAN SKIP: $UNSAFE_REASON: $RELATIVE_PATH"
    return 0
  fi

  # A file written in the last hour may still be mid-import (download client or
  # Sonarr/Radarr copying it in). Leave it for the next run.
  local MTIME NOW
  MTIME="$(stat -f '%m' "$FILE" 2>/dev/null || printf '0')"
  NOW="$(date +%s)"
  if (( NOW - MTIME < 3600 )); then
    SKIPPED_OTHER=$(( SKIPPED_OTHER + 1 ))
    emit scan_skip "reason=other" "rel_b64=$(smt_b64 "$RELATIVE_PATH")"
    finish_item "$INDEX" "$SCAN_TOTAL" \
      "SCAN SKIP: Modified in the last hour (may still be importing): $RELATIVE_PATH"
    return 0
  fi

  EXT="$(printf '%s' "${FILE##*.}" | tr '[:upper:]' '[:lower:]')"

  case "$EXT" in
    mkv|mp4|m4v|mov)
      TRANSCODE_FILES+=("$FILE")
      TRANSCODE_LIBRARIES+=("$LIBRARY")
      TRANSCODE_CODECS+=("$CODEC")
      TRANSCODE_RESOLUTIONS+=("$RESOLUTION")
      TRANSCODE_DURATIONS+=("$DURATION")
      emit queue_item "codec=$CODEC" "res=$RESOLUTION" "dur=$DURATION" \
        "stage=$STAGE" "s1=$S1_SIZE" \
        "rel_b64=$(smt_b64 "$RELATIVE_PATH")" "path_b64=$(smt_b64 "$FILE")"
      finish_item "$INDEX" "$SCAN_TOTAL" \
        "QUEUE: $RELATIVE_PATH ($CODEC -> hevc, $RESOLUTION)"
      ;;
    *)
      SKIPPED_OTHER=$(( SKIPPED_OTHER + 1 ))
      emit scan_skip "reason=other" "rel_b64=$(smt_b64 "$RELATIVE_PATH")"
      finish_item "$INDEX" "$SCAN_TOTAL" \
        "SCAN SKIP: Unsupported container: $RELATIVE_PATH"
      ;;
  esac
  return 0
}

scan_library() {
  local LIBRARY_INPUT="$1"
  local LIBRARY=""
  local FILE=""
  local SCAN_CURRENT=0
  local SCAN_TOTAL=0
  local QUEUED_BEFORE=0
  local SCAN_JOBS=1
  local -a FILES

  # Normalize the path so displayed filenames can be relative to the library root.
  LIBRARY="$(cd "$LIBRARY_INPUT" && pwd -P)"
  print_section "Scanning: $LIBRARY"

  emit scan_start "lib_b64=$(smt_b64 "$LIBRARY")"
  load_skip_set

  FILES=()
  while IFS= read -r -d '' FILE; do
    FILES+=("$FILE")
  done < <(
    find "$LIBRARY" -type f \( \
      -iname "*.mkv" -o \
      -iname "*.mp4" -o \
      -iname "*.m4v" -o \
      -iname "*.mov" \
    \) -print0
  )

  SCAN_TOTAL=${#FILES[@]}
  TOTAL_FILES=$(( TOTAL_FILES + SCAN_TOTAL ))
  QUEUED_BEFORE=${#TRANSCODE_FILES[@]}

  emit scan_total "total=$SCAN_TOTAL"

  if (( SCAN_TOTAL == 0 )); then
    emit scan_done "queued=${#TRANSCODE_FILES[@]}" "total=$SCAN_TOTAL"
    echo "No supported media files found."
    return
  fi

  show_progress 0 "$SCAN_TOTAL" "Scanning"

  # How many files to probe at once. Parallel probing is only used when the
  # daemon drives the scan (SMT_MACHINE); interactive/standalone scans stay
  # serial so the live progress bar and printed summary stay coherent (and the
  # SKIPPED_* counters, which a background subshell cannot propagate, are right).
  SCAN_JOBS="${SMT_SCAN_JOBS:-1}"
  case "$SCAN_JOBS" in ''|*[!0-9]*) SCAN_JOBS=1 ;; esac
  (( SCAN_JOBS < 1 )) && SCAN_JOBS=1

  if (( SCAN_JOBS <= 1 || ! SMT_MACHINE )); then
    for FILE in "${FILES[@]}"; do
      SCAN_CURRENT=$(( SCAN_CURRENT + 1 ))
      show_progress $(( SCAN_CURRENT - 1 )) "$SCAN_TOTAL" \
        "Scanning: $(relative_path "$FILE")"
      scan_probe_one "$FILE" "$SCAN_CURRENT" "$LIBRARY"
    done
  else
    # Probe up to SCAN_JOBS files concurrently. Each job writes its event lines
    # to its own temp file; the parent prints them in order once a batch finishes
    # so the daemon never sees interleaved partial lines from concurrent writers.
    local SCAN_TMPDIR="" IDX INFLIGHT=0
    local -a BATCH
    SCAN_TMPDIR="$(mktemp -d "${TMPDIR:-/tmp}/smt-scan.XXXXXX" 2>/dev/null)" || SCAN_TMPDIR=""

    if [[ -z "$SCAN_TMPDIR" ]]; then
      for FILE in "${FILES[@]}"; do
        SCAN_CURRENT=$(( SCAN_CURRENT + 1 ))
        scan_probe_one "$FILE" "$SCAN_CURRENT" "$LIBRARY"
      done
    else
      BATCH=()
      for FILE in "${FILES[@]}"; do
        SCAN_CURRENT=$(( SCAN_CURRENT + 1 ))
        scan_probe_one "$FILE" "$SCAN_CURRENT" "$LIBRARY" \
          > "$SCAN_TMPDIR/$SCAN_CURRENT" 2>/dev/null &
        BATCH+=("$SCAN_CURRENT")
        if (( ++INFLIGHT >= SCAN_JOBS )); then
          wait
          for IDX in "${BATCH[@]}"; do
            cat "$SCAN_TMPDIR/$IDX" 2>/dev/null
            rm -f "$SCAN_TMPDIR/$IDX"
          done
          BATCH=()
          INFLIGHT=0
        fi
      done
      wait
      for IDX in "${BATCH[@]}"; do
        cat "$SCAN_TMPDIR/$IDX" 2>/dev/null
        rm -f "$SCAN_TMPDIR/$IDX"
      done
      rmdir "$SCAN_TMPDIR" 2>/dev/null
    fi
  fi

  emit scan_done "queued=${#TRANSCODE_FILES[@]}" "total=$SCAN_TOTAL"

  if (( INTERACTIVE )); then
    show_progress "$SCAN_CURRENT" "$SCAN_TOTAL" \
      "Scan complete: $((${#TRANSCODE_FILES[@]} - QUEUED_BEFORE)) queued from this path"
    finish_progress
  else
    echo
  fi
}

# ---------------------------------------------------------------------------
# Stage 2 (x265). Only the daemon turns it on; without these variables the
# script behaves as a plain one-stage VideoToolbox transcoder.
#   SMT_STAGE                   1 = VideoToolbox (default), 2 = x265 attempt
#   SMT_STAGE2                  1 = stage 1 may hand a file over to stage 2
#   SMT_STAGE2_MIN_SAVED_PCT    stage 1 must save at least this much ...
#   SMT_STAGE2_MAX_KBPS         ... and end up at or below this total bitrate
#   SMT_STAGE2_MIN_SOURCE_KBPS  sources at or below this never go to stage 2
#   SMT_STAGE2_GAIN_PCT         x265 must save at least this much of the source
#   SMT_S1_SIZE                 stage 2: size of the discarded stage 1 output
#   SMT_AUDIO_DTSHD             stage 2: "eac3" converts DTS-HD MA (TV only)
#   SMT_ORIGINALS_DIR           move replaced originals here instead of
#                               overwriting them (must be on the same volume)
# ---------------------------------------------------------------------------

# True when the stage 1 output SIZE saves too little or is still too large, and
# the source is big enough for a slow x265 encode to be worth it.
wants_stage2() {
  local SOURCE_SIZE="$1" SIZE="$2" SECONDS_LONG="$3"

  [[ "${SMT_STAGE2:-0}" == "1" ]] || return 1
  [[ "$SECONDS_LONG" == <-> ]] && (( SECONDS_LONG > 0 && SOURCE_SIZE > 0 )) || return 1
  (( SOURCE_SIZE * 8 / SECONDS_LONG / 1000 > ${SMT_STAGE2_MIN_SOURCE_KBPS:-6000} )) || return 1
  (( SIZE * 100 > SOURCE_SIZE * (100 - ${SMT_STAGE2_MIN_SAVED_PCT:-30}) )) && return 0
  (( SIZE * 8 / SECONDS_LONG / 1000 > ${SMT_STAGE2_MAX_KBPS:-8000} ))
}

# Codec names of all audio streams ffmpeg can identify, space separated.
audio_codecs() {
  ffprobe -v error -select_streams a -show_entries stream=codec_name \
    -of csv=p=0 "$1" 2>/dev/null |
    awk -F',' '$1 != "unknown" && $1 != "" { printf "%s%s", (N++ ? " " : ""), $1 }'
}

# Timestamp in whole seconds of the last packet of audio stream N, read from
# FROM seconds to the end of the file.
audio_end() {
  ffprobe -v error -select_streams "a:$2" -read_intervals "${3}%" \
    -show_entries packet=pts_time -of csv=p=0 "$1" 2>/dev/null |
    awk '$1 + 0 > M { M = $1 + 0 } END { printf "%d\n", M }'
}

# Decide what stage 2 does with each audio stream. Everything is copied, except
# that with SMT_AUDIO_DTSHD=eac3 lossless DTS-HD MA becomes E-AC-3 640k. The
# profile must match exactly: object audio (Atmos in TrueHD/E-AC-3, DTS:X, which
# ffprobe reports as "DTS-HD MA + DTS:X") and every other codec stay untouched.
# Sets AUDIO_ARGS (ffmpeg arguments), EXPECTED_AUDIO (codecs the output must
# have) and CONVERTED_AUDIO ("<source index>:<output index>" pairs).
plan_audio() {
  local LINE NAME PROFILE CHANNELS TITLE
  local IN=-1 OUT=-1

  AUDIO_ARGS=()
  EXPECTED_AUDIO=()
  CONVERTED_AUDIO=()

  while IFS= read -r LINE; do
    [[ "$LINE" == *codec_name=* ]] || continue
    IN=$(( IN + 1 ))
    NAME="${${LINE#*codec_name=}%%|*}"
    # Unidentified streams are dropped from the output (see encode_file).
    [[ "$NAME" == "unknown" ]] && continue
    OUT=$(( OUT + 1 ))
    PROFILE="${${LINE#*profile=}%%|*}"
    CHANNELS="${${LINE#*channels=}%%|*}"

    if [[ "${SMT_AUDIO_DTSHD:-}" == "eac3" && "$NAME" == "dts" && "$PROFILE" == "DTS-HD MA" ]]; then
      EXPECTED_AUDIO+=(eac3)
      CONVERTED_AUDIO+=("$IN:$OUT")
      AUDIO_ARGS+=("-c:a:$OUT" eac3 "-b:a:$OUT" 640k)
      # The encoder tops out at 5.1.
      [[ "$CHANNELS" == <-> ]] && (( CHANNELS > 6 )) && AUDIO_ARGS+=("-ac:a:$OUT" 6)
      # The copied statistics tags describe the old track.
      AUDIO_ARGS+=("-metadata:s:a:$OUT" BPS= "-metadata:s:a:$OUT" NUMBER_OF_BYTES=
                   "-metadata:s:a:$OUT" BPS-eng= "-metadata:s:a:$OUT" NUMBER_OF_BYTES-eng=)
      if [[ "$LINE" == *"tag:title="* ]]; then
        TITLE="${LINE#*tag:title=}"
        TITLE="${TITLE//DTS-HD Master Audio/E-AC-3}"
        TITLE="${TITLE//DTS-HD MA/E-AC-3}"
        [[ "$CHANNELS" == "8" ]] && TITLE="${TITLE//7.1/5.1}"
        AUDIO_ARGS+=("-metadata:s:a:$OUT" "title=$TITLE")
      fi
    else
      EXPECTED_AUDIO+=("$NAME")
    fi
  done < <(ffprobe -v error -select_streams a \
    -show_entries stream=codec_name,profile,channels:stream_tags=title \
    -of compact=p=0 "$1" 2>/dev/null)
}

# Check the finished encode in TEMP before it may replace FILE. Sets REJECT to
# the reason it must not, or leaves it empty. Works on the variables of
# transcode_one_file, its only caller.
verify_output() {
  # ffmpeg can exit 0 yet leave a truncated file (e.g. when reading the source
  # over a network share ends early), and a truncated file always passes the "is
  # smaller" check, so the duration and the audio/subtitle stream layout must
  # match the source.
  local OUTPUT_CODEC=""
  local OUTPUT_RESOLUTION=""
  local OUTPUT_DURATION=""
  local DURATION_TOLERANCE=0
  local SOURCE_STREAMS=""
  local OUTPUT_STREAMS=""
  REJECT=""

  OUTPUT_CODEC="$(video_codec "$TEMP")"
  OUTPUT_RESOLUTION="$(video_resolution "$TEMP")"

  if [[ "$OUTPUT_CODEC" != "hevc" ]]; then
    REJECT="Output codec was ${OUTPUT_CODEC:-unknown}, not hevc"
  elif [[ "$OUTPUT_RESOLUTION" != "$RESOLUTION" ]]; then
    REJECT="Resolution changed $RESOLUTION -> $OUTPUT_RESOLUTION"
  fi

  # Allow 1% (at least 2s) of slack for container/rounding differences. Fails
  # closed when the source duration was unknown at scan time: without it a
  # truncated output cannot be told apart from a complete one.
  if [[ -z "$REJECT" ]] && ! { [[ "$DURATION" == <-> ]] && (( DURATION > 0 )); }; then
    REJECT="Source duration unknown, cannot verify the output"
  fi
  # Verify against the LONGER of the header duration and the source video's
  # measured packet span (see video_span), so a header that understates the
  # length cannot make a truncated encode look complete.
  if [[ -z "$REJECT" ]]; then
    local SOURCE_SPAN=0
    SOURCE_SPAN="$(video_span "$FILE" $(( DURATION > 60 ? DURATION - 60 : 0 )))"
    if [[ "$SOURCE_SPAN" == <-> ]] && (( SOURCE_SPAN > DURATION )); then
      DURATION=$SOURCE_SPAN
    fi
  fi
  if [[ -z "$REJECT" ]]; then
    OUTPUT_DURATION="$(video_duration "$TEMP")"
    DURATION_TOLERANCE=$(( DURATION / 100 ))
    (( DURATION_TOLERANCE < 2 )) && DURATION_TOLERANCE=2
    if [[ -z "$OUTPUT_DURATION" ]]; then
      REJECT="Could not read output duration (source ${DURATION}s)"
    elif (( OUTPUT_DURATION + DURATION_TOLERANCE < DURATION )); then
      REJECT="Output truncated: ${OUTPUT_DURATION}s of ${DURATION}s"
    fi
  fi

  if [[ -z "$REJECT" ]]; then
    SOURCE_STREAMS="$(stream_counts "$FILE")"
    OUTPUT_STREAMS="$(stream_counts "$TEMP")"
    if [[ "$SOURCE_STREAMS" != "$OUTPUT_STREAMS" ]]; then
      REJECT="Stream mismatch (audio subtitle): source ${SOURCE_STREAMS:-?}, output ${OUTPUT_STREAMS:-?}"
    fi
  fi

  # Stage 2 may convert audio, so also check that every track is the codec it
  # should be, and that converted tracks reach the end of the source track.
  if [[ -z "$REJECT" && "$ENCODER" == "x265" ]]; then
    local OUTPUT_AUDIO PAIR SOURCE_END OUTPUT_END TAIL_FROM
    OUTPUT_AUDIO="$(audio_codecs "$TEMP")"
    if [[ "$OUTPUT_AUDIO" != "${EXPECTED_AUDIO[*]}" ]]; then
      REJECT="Audio tracks are [$OUTPUT_AUDIO], expected [${EXPECTED_AUDIO[*]}]"
    fi
    TAIL_FROM=$(( DURATION > 60 ? DURATION - 60 : 0 ))
    for PAIR in "${CONVERTED_AUDIO[@]}"; do
      [[ -n "$REJECT" ]] && break
      SOURCE_END="$(audio_end "$FILE" "${PAIR%:*}" "$TAIL_FROM")"
      OUTPUT_END="$(audio_end "$TEMP" "${PAIR#*:}" "$TAIL_FROM")"
      if (( OUTPUT_END + 2 < SOURCE_END )); then
        REJECT="Converted audio track ends at ${OUTPUT_END}s, source at ${SOURCE_END}s"
      fi
    done
  fi

  # Decode the whole output video in software. This catches bitstream errors
  # and, through the frame count, a VIDEO track that ended early: the duration
  # check above reads the container duration, which the stream-copied audio
  # keeps at full length even when the video stops short.
  if [[ -z "$REJECT" ]]; then
    local DECODED_FRAMES="" SOURCE_FPS="" MIN_FRAMES=0
    if ! DECODED_FRAMES="$(decode_check "$TEMP" "$ERROR_LOG.verify")"; then
      REJECT="Output does not decode cleanly: $(head -c 300 "$ERROR_LOG.verify" 2>/dev/null | tr '\n' ' ')"
    else
      SOURCE_FPS="$(video_frame_rate "$FILE")"
      MIN_FRAMES="$(awk -v d="$DURATION" -v t="$DURATION_TOLERANCE" -v r="$SOURCE_FPS" \
        'BEGIN { printf "%d", (d - t) * r }')"
      if (( MIN_FRAMES <= 0 )); then
        REJECT="Could not determine the source frame rate (${SOURCE_FPS:-?})"
      elif (( DECODED_FRAMES < MIN_FRAMES )); then
        REJECT="Output video has too few frames: $DECODED_FRAMES, expected at least $MIN_FRAMES"
      else
        # Frames can also go missing without the length changing (variable
        # frame rate sources lost 7-13% of their frames at full duration), so
        # compare with the source's own frame count too. Allow 0.5% (at least
        # 5 frames) for leading frames a decoder legitimately discards.
        local SOURCE_FRAMES=0 FRAME_SLACK=0
        SOURCE_FRAMES="$(video_packet_count "$FILE")"
        FRAME_SLACK=$(( SOURCE_FRAMES / 200 ))
        (( FRAME_SLACK < 5 )) && FRAME_SLACK=5
        if (( SOURCE_FRAMES <= 0 )); then
          REJECT="Could not count the source's video frames"
        elif (( DECODED_FRAMES + FRAME_SLACK < SOURCE_FRAMES )); then
          REJECT="Output video lost frames: $DECODED_FRAMES of $SOURCE_FRAMES"
        fi
      fi
    fi
    rm -f "$ERROR_LOG.verify"
  fi

  # The source must still be the exact file we encoded. If it was replaced or
  # is still being written (e.g. a re-download landing in the library), moving
  # our encode over it would destroy the new file.
  if [[ -z "$REJECT" ]]; then
    if [[ "$(stat -f '%z' "$FILE" 2>/dev/null)" != "$ORIGINAL_SIZE" || \
          "$(stat -f '%m' "$FILE" 2>/dev/null)" != "$ORIGINAL_MTIME" ]]; then
      REJECT="Source changed during the encode"
    fi
  fi

  [[ -z "$REJECT" ]]
}

# Put the verified TEMP in the place of FILE. Without SMT_ORIGINALS_DIR this is
# one atomic rename over the original. With it, the original is first renamed
# into that folder, so a player that still has it open keeps reading it. A
# journal entry covers the moment in which the library has neither file: if the
# volume drops or the process is killed there, the daemon moves the original
# back (see recoverSwaps in server.ts) and never deletes a journaled file.
# Sets SWAP_ERROR on failure.
swap_in() {
  local ROOT="${SMT_ORIGINALS_DIR:-}"
  local STAMP="$(date +%s)-$$"
  local HELD="" JOURNAL="" OK=0
  SWAP_ERROR="Could not replace original file"

  if [[ -z "$ROOT" ]]; then
    mv -f "$TEMP" "$FILE"
    return
  fi

  if ! mkdir -p "$ROOT/.smt-swap" 2>/dev/null; then
    SWAP_ERROR="Could not create the originals folder: $ROOT"
    return 1
  fi
  if [[ "$(stat -f '%d' "$ROOT")" != "$(stat -f '%d' "$FILE")" ]]; then
    SWAP_ERROR="Originals folder is not on the same volume: $ROOT"
    return 1
  fi

  # Never overwrite an original that is already waiting there.
  HELD="$ROOT/$RELATIVE_PATH"
  [[ -e "$HELD" ]] && HELD="$ROOT/${RELATIVE_PATH:h}/$STAMP/${FILE:t}"
  JOURNAL="$ROOT/.smt-swap/$STAMP"
  mkdir -p "${HELD:h}" 2>/dev/null &&
    printf '%s\t%s\n' "$(smt_b64 "$FILE")" "$(smt_b64 "$HELD")" 2>/dev/null > "$JOURNAL" || {
    SWAP_ERROR="Could not write to the originals folder: $ROOT"
    return 1
  }

  # A stop must not land between the two renames.
  (( SMT_MACHINE )) && trap '' TERM INT
  if mv -n "$FILE" "$HELD" && [[ -e "$HELD" && ! -e "$FILE" ]]; then
    if mv -n "$TEMP" "$FILE" && [[ -e "$FILE" && ! -e "$TEMP" ]]; then
      OK=1
    else
      SWAP_ERROR="Could not move the new file into place; original restored"
      [[ -e "$FILE" ]] || mv -n "$HELD" "$FILE" ||
        SWAP_ERROR="Could not move the new file into place; original is in $HELD"
    fi
  else
    SWAP_ERROR="Could not move the original to $HELD"
  fi
  # Keep the journal entry while the library file is missing.
  [[ -e "$FILE" ]] && rm -f "$JOURNAL"
  (( SMT_MACHINE )) && trap 'smt_cleanup_on_signal' TERM INT

  (( OK ))
}

# Transcode a single, already-scanned file in place. All metadata is passed in
# (no probing here) and the function emits file_start/file_prog/file_done and
# updates the counters. It always returns 0: a per-file failure must never abort
# the caller (the legacy loop or a single daemon worker). Used by both
# transcode_all (legacy serial run) and file mode (one daemon worker).
#
# Stage 1 encodes with VideoToolbox. If the result is too large (wants_stage2)
# it is dropped and reported as "stage2_pending"; the daemon then queues the
# file again with SMT_STAGE=2. Stage 2 encodes the original with x265 and keeps
# that if it is a clear gain, else repeats the stage 1 encode if that was
# smaller than the source, else keeps the original.
transcode_one_file() {
  local FILE="$1"
  local LIBRARY="$2"
  local CODEC="$3"
  local RESOLUTION="$4"
  local DURATION="$5"
  local CURRENT="$6"
  local TRANSCODE_TOTAL="$7"

  local RELATIVE_PATH=""
  local EXT=""
  local MUXER=""
  local TEMP=""
  local ERROR_LOG=""
  local ORIGINAL_SIZE=0
  local ORIGINAL_MTIME=0
  local OUTPUT_SIZE=0
  local ENC_START=0
  local REJECT=""
  local ERROR=""
  local SWAP_ERROR=""
  local ATTEMPT=""
  local STAGE="${SMT_STAGE:-1}"
  local S1_SIZE="${SMT_S1_SIZE:-0}"
  local -a EXTRA_ARGS
  local -a ATTEMPTS

  RELATIVE_PATH="$(relative_path "$FILE")"

  EXT="$(printf '%s' "${FILE##*.}" | tr '[:upper:]' '[:lower:]')"

  if ! select_muxer "$EXT"; then
    SKIPPED_OTHER=$(( SKIPPED_OTHER + 1 ))
    finish_item "$CURRENT" "$TRANSCODE_TOTAL" \
      "SKIP: Unsupported container: $RELATIVE_PATH"
    emit_done skipped_other 0
    return 0
  fi

  # Write the temp output and error log in the SOURCE'S DIRECTORY (same
  # filesystem, so the final rename stays atomic) but under a short, unique name.
  # Appending a suffix to the source filename overflows the 255-byte filename
  # limit for already-long names (e.g. multi-episode packs), which fails the
  # ffmpeg stderr redirect with "file name too long" and aborts the encode. The
  # PID keeps concurrent workers in the same folder from colliding.
  local SRC_DIR="${FILE:h}"
  TEMP="$SRC_DIR/.smt-$$.partial"
  ERROR_LOG="$SRC_DIR/.smt-$$.error.log"

  ORIGINAL_SIZE="$(stat -f '%z' "$FILE" 2>/dev/null || printf '0')"
  ORIGINAL_MTIME="$(stat -f '%m' "$FILE" 2>/dev/null || printf '0')"
  LAST_DECODE_MODE="-"
  ENC_START=$SECONDS
  CURRENT_TEMP="$TEMP"
  CURRENT_ERROR_LOG="$ERROR_LOG"

  ATTEMPTS=(videotoolbox)
  if [[ "$STAGE" == "2" ]]; then
    ATTEMPTS=(x265)
    # The stage 1 result was discarded; repeat it only if x265 is no real gain
    # and it is known to be smaller. Never re-encode an old stage 1 output
    # (already HEVC) with VideoToolbox again.
    if [[ "$S1_SIZE" == <-> && "$CODEC" != "hevc" ]] &&
       (( S1_SIZE > 0 && S1_SIZE < ORIGINAL_SIZE )); then
      ATTEMPTS+=(videotoolbox)
    fi
    plan_audio "$FILE"
  fi

  emit file_start "index=$CURRENT" "total=$TRANSCODE_TOTAL" \
    "size_before=$ORIGINAL_SIZE" "codec=$CODEC" "res=$RESOLUTION" \
    "dur=$DURATION" "encoder=${ATTEMPTS[1]}" \
    "rel_b64=$(smt_b64 "$RELATIVE_PATH")" \
    "path_b64=$(smt_b64 "$FILE")"

  for ATTEMPT in "${ATTEMPTS[@]}"; do
    ENCODER="$ATTEMPT"
    ERROR=""
    rm -f "$TEMP" "$ERROR_LOG"
    emit file_encoder "encoder=$ENCODER"

    show_progress $(( CURRENT - 1 )) "$TRANSCODE_TOTAL" \
      "Encoding: $RELATIVE_PATH ($CODEC -> hevc, $RESOLUTION)"

    if ! encode_with_fallback \
      "$FILE" "$TEMP" "$MUXER" \
      $(( CURRENT - 1 )) "$TRANSCODE_TOTAL" \
      "Encoding: $RELATIVE_PATH ($CODEC -> hevc, $RESOLUTION)" \
      "$DURATION" "$ERROR_LOG" \
      "Retrying with software decode: $RELATIVE_PATH" \
      "${EXTRA_ARGS[@]}"
    then
      ERROR="$(tail -c 800 "$ERROR_LOG" 2>/dev/null)"
      [[ -n "$ERROR" ]] || ERROR="Encode error"
      finish_item "$CURRENT" "$TRANSCODE_TOTAL" \
        "FAILED: Encode error ($ENCODER): $RELATIVE_PATH"
      print_detail "        Error log: $ERROR_LOG"
      continue
    fi

    OUTPUT_SIZE="$(stat -f '%z' "$TEMP" 2>/dev/null || printf '0')"

    if [[ "$STAGE" != "2" ]] && wants_stage2 "$ORIGINAL_SIZE" "$OUTPUT_SIZE" "$DURATION"; then
      finish_item "$CURRENT" "$TRANSCODE_TOTAL" \
        "STAGE 2: VideoToolbox output too large, queued for x265: $RELATIVE_PATH"
      rm -f "$TEMP" "$ERROR_LOG"
      emit_done stage2_pending "$OUTPUT_SIZE"
      return 0
    fi

    # x265 has to be a clear gain over the source and beat stage 1. Checked
    # before the expensive verification: this output is not going to be used.
    if [[ "$ENCODER" == "x265" ]] && (( OUTPUT_SIZE > 0 )) && {
         (( OUTPUT_SIZE * 100 > ORIGINAL_SIZE * (100 - ${SMT_STAGE2_GAIN_PCT:-15}) )) ||
         { (( ${#ATTEMPTS} > 1 )) && (( OUTPUT_SIZE >= S1_SIZE )) }
       }; then
      finish_item "$CURRENT" "$TRANSCODE_TOTAL" \
        "SKIP: x265 output is no real gain: $RELATIVE_PATH"
      continue
    fi

    if ! verify_output; then
      ERROR="$REJECT"
      finish_item "$CURRENT" "$TRANSCODE_TOTAL" \
        "FAILED: $REJECT: $RELATIVE_PATH"
      continue
    fi

    (( OUTPUT_SIZE >= ORIGINAL_SIZE )) && continue

    # Preserve permissions and modification timestamp where possible.
    chmod "$(stat -f '%Lp' "$FILE")" "$TEMP" 2>/dev/null || true
    touch -r "$FILE" "$TEMP" 2>/dev/null || true

    if swap_in; then
      ENCODED=$(( ENCODED + 1 ))
      rm -f "$ERROR_LOG"
      finish_item "$CURRENT" "$TRANSCODE_TOTAL" \
        "DONE: Replaced original ($ENCODER): $RELATIVE_PATH"
      emit_done replaced "$OUTPUT_SIZE"
      return 0
    fi
    ERROR="$SWAP_ERROR"
    finish_item "$CURRENT" "$TRANSCODE_TOTAL" \
      "FAILED: $SWAP_ERROR: $RELATIVE_PATH"
    break
  done

  rm -f "$TEMP"

  if [[ -n "$ERROR" ]]; then
    FAILED=$(( FAILED + 1 ))
    emit_done failed 0 "$ERROR"
    # Keep a non-empty log for inspection; an empty one is just clutter in the
    # library folder.
    [[ -s "$ERROR_LOG" ]] || rm -f "$ERROR_LOG"
    return 0
  fi

  SKIPPED_LARGER=$(( SKIPPED_LARGER + 1 ))
  finish_item "$CURRENT" "$TRANSCODE_TOTAL" \
    "SKIP: HEVC output is not smaller: $RELATIVE_PATH"
  rm -f "$ERROR_LOG"
  emit_done not_smaller "$OUTPUT_SIZE"
  return 0
}

# Report the outcome of the file transcode_one_file is working on and forget its
# temp files: emit_done STATUS SIZE_AFTER [ERROR].
emit_done() {
  local -a FIELDS
  FIELDS=("status=$1" "size_before=${ORIGINAL_SIZE:-0}" "size_after=$2"
    "decode=$LAST_DECODE_MODE" "enc=$(( SECONDS - ENC_START ))"
    "encoder=$ENCODER"
    "rel_b64=$(smt_b64 "$RELATIVE_PATH")" "path_b64=$(smt_b64 "$FILE")")
  [[ -n "${3:-}" ]] && FIELDS+=("err_b64=$(smt_b64 "$3")")
  emit file_done "${FIELDS[@]}"
  CURRENT_TEMP=""
  CURRENT_ERROR_LOG=""
}

transcode_all() {
  local CURRENT=0
  local TRANSCODE_TOTAL=${#TRANSCODE_FILES[@]}

  print_section "Transcoding"

  emit queue_total "total=$TRANSCODE_TOTAL"

  if (( TRANSCODE_TOTAL == 0 )); then
    emit run_end "total=$TOTAL_FILES" "queued=0" "encoded=$ENCODED" \
      "skipped_hevc=$SKIPPED_HEVC" "skipped_larger=$SKIPPED_LARGER" \
      "skipped_other=$SKIPPED_OTHER" "failed=$FAILED"
    echo "Finished processing $TOTAL_FILES files."
    echo "  Queued for transcoding:   0"
    echo "  Encoded and replaced:     $ENCODED"
    echo "  Already HEVC:             $SKIPPED_HEVC"
    echo "  Output was not smaller:   $SKIPPED_LARGER"
    echo "  Other files skipped:      $SKIPPED_OTHER"
    echo "  Failed:                   $FAILED"
    return
  fi

  show_progress 0 "$TRANSCODE_TOTAL" "Transcoding"

  for (( CURRENT = 1; CURRENT <= TRANSCODE_TOTAL; CURRENT++ )); do
    transcode_one_file \
      "${TRANSCODE_FILES[$CURRENT]}" \
      "${TRANSCODE_LIBRARIES[$CURRENT]}" \
      "${TRANSCODE_CODECS[$CURRENT]}" \
      "${TRANSCODE_RESOLUTIONS[$CURRENT]}" \
      "${TRANSCODE_DURATIONS[$CURRENT]}" \
      "$CURRENT" "$TRANSCODE_TOTAL"
  done

  if (( INTERACTIVE )); then
    show_progress "$TRANSCODE_TOTAL" "$TRANSCODE_TOTAL" "Transcoding complete"
    finish_progress
  else
    echo
  fi

  emit run_end "total=$TOTAL_FILES" "queued=$TRANSCODE_TOTAL" \
    "encoded=$ENCODED" "skipped_hevc=$SKIPPED_HEVC" \
    "skipped_larger=$SKIPPED_LARGER" "skipped_other=$SKIPPED_OTHER" \
    "failed=$FAILED"

  echo "Finished processing $TOTAL_FILES files."
  echo "  Queued for transcoding:   $TRANSCODE_TOTAL"
  echo "  Encoded and replaced:     $ENCODED"
  echo "  Already HEVC:             $SKIPPED_HEVC"
  echo "  Output was not smaller:   $SKIPPED_LARGER"
  echo "  Other files skipped:      $SKIPPED_OTHER"
  echo "  Failed:                   $FAILED"
}

# Reset the run/scan counters and the queue accumulator arrays.
smt_init_counters() {
  TOTAL_FILES=0
  ENCODED=0
  SKIPPED_HEVC=0
  SKIPPED_LARGER=0
  SKIPPED_OTHER=0
  SKIPPED_WORKLOG=0
  FAILED=0
  TRANSCODE_FILES=()
  TRANSCODE_LIBRARIES=()
  TRANSCODE_CODECS=()
  TRANSCODE_RESOLUTIONS=()
  TRANSCODE_DURATIONS=()
}

# Legacy / standalone entry point: scan every library argument, then transcode
# the whole queue serially. Used for interactive and cron runs (no SMT_MODE).
run_library() {
  if (( $# == 0 )); then
    echo "Usage: $0 /path/to/library [/path/to/another-library ...]"
    exit 1
  fi

  local -a LIBRARY_INPUTS
  LIBRARY_INPUTS=("$@")

  local LIBRARY_INPUT=""
  for LIBRARY_INPUT in "${LIBRARY_INPUTS[@]}"; do
    if [[ ! -d "$LIBRARY_INPUT" ]]; then
      echo "ERROR: Library folder does not exist: $LIBRARY_INPUT"
      exit 1
    fi
  done

  smt_init_counters

  print_banner
  (( INTERACTIVE )) && printf '\033[s'

  for LIBRARY_INPUT in "${LIBRARY_INPUTS[@]}"; do
    scan_library "$LIBRARY_INPUT"
  done

  transcode_all
}

# Daemon scan mode: scan ONE library and emit a queue_item event per file that
# needs transcoding (worklog hits are pre-filtered inside scan_library). No
# encoding happens here — the daemon drives transcoding separately.
run_scan_mode() {
  local LIBRARY_INPUT="$1"
  if [[ -z "$LIBRARY_INPUT" || ! -d "$LIBRARY_INPUT" ]]; then
    echo "ERROR: Library folder does not exist: $LIBRARY_INPUT"
    exit 1
  fi

  smt_init_counters
  scan_library "$LIBRARY_INPUT"
}

# Daemon worker mode: transcode exactly ONE already-scanned file, described via
# environment variables set by the daemon.
run_file_mode() {
  local FILE="${SMT_FILE:-}"
  local LIBRARY="${SMT_LIBRARY:-}"

  if [[ -z "$FILE" || ! -f "$FILE" ]]; then
    echo "ERROR: SMT_FILE is missing or not a file: $FILE"
    exit 1
  fi

  # Strip a trailing slash so relative paths render cleanly.
  LIBRARY="${LIBRARY%/}"

  smt_init_counters

  transcode_one_file \
    "$FILE" \
    "$LIBRARY" \
    "${SMT_CODEC:-}" \
    "${SMT_RES:-}" \
    "${SMT_DURATION:-0}" \
    "${SMT_INDEX:-1}" \
    "${SMT_TOTAL:-1}"
}

main() {
  case "$SMT_MODE" in
    scan)
      run_scan_mode "$1"
      ;;
    file)
      run_file_mode
      ;;
    *)
      run_library "$@"
      ;;
  esac
}

# Only launch a run when executed directly. tryout.sh sets SMT_SOURCE_ONLY
# before sourcing this file so it can reuse the functions (media probing and the
# ffmpeg encode command) without starting a run.
if [[ -z "${SMT_SOURCE_ONLY:-}" ]]; then
  main "$@"
fi
