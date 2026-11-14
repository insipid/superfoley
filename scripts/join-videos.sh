#!/usr/bin/env bash
# join-videos.sh: safely join several videos into one browser-friendly MP4.
#
# Every input is first re-encoded to the same frame size, frame rate and audio format
# (taken from the first input unless overridden), cut to a whole number of frames, and then
# the parts are joined without re-encoding, with the index at the front. Inputs may differ
# in size, frame rate or audio layout. Needs ffmpeg and ffprobe.
#
# Usage:
#   join-videos.sh -o out.mp4 a.mp4 b.mp4 c.mp4
#   join-videos.sh -o out.mp4 -l list.txt          # list file: one path per line
#   some-command | join-videos.sh -o out.mp4       # paths on stdin, one per line
#   join-videos.sh -o out.mp4 -l list.txt -S 720x1280 -r 30 -q 23
#
# A list may also use the ffmpeg concat format ("file '/path/x.mp4'" lines); blank lines
# and lines starting with # are ignored.
#
# Options:
#   -o FILE    output file (required)
#   -l FILE    read input paths from FILE ("-" means stdin)
#   -S WxH     output frame size (default: first input's)
#   -r FPS     output frame rate (default: first input's)
#   -q CRF     x264 quality, lower is better (default 20)
#   -f         overwrite the output if it exists

set -euo pipefail

out="" listfile="" size="" fps="" crf=20 force=0
while getopts "o:l:S:r:q:fh" opt; do
  case "$opt" in
    o) out=$OPTARG ;; l) listfile=$OPTARG ;; S) size=$OPTARG ;; r) fps=$OPTARG ;;
    q) crf=$OPTARG ;; f) force=1 ;;
    h|*) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
  esac
done
shift $((OPTIND - 1))

[ -n "$out" ] || { echo "error: -o OUTPUT is required (see -h)" >&2; exit 2; }
if [ -e "$out" ] && [ "$force" -eq 0 ]; then
  echo "error: $out exists (use -f to overwrite)" >&2; exit 1
fi

# ---- collect the input paths -------------------------------------------------------------
inputs=()
add_line() {
  local l=$1
  case "$l" in ''|'#'*) return ;; esac
  case "$l" in "file '"*"'") l=${l#file \'}; l=${l%\'} ;; esac   # concat-list format
  inputs+=("$l")
}
if [ $# -gt 0 ]; then
  for a in "$@"; do inputs+=("$a"); done
elif [ -n "$listfile" ] && [ "$listfile" != "-" ]; then
  while IFS= read -r line || [ -n "$line" ]; do add_line "$line"; done < "$listfile"
else
  [ -t 0 ] && { echo "error: no inputs (give files, -l LIST, or pipe paths on stdin)" >&2; exit 2; }
  while IFS= read -r line || [ -n "$line" ]; do add_line "$line"; done
fi
[ "${#inputs[@]}" -ge 1 ] || { echo "error: no input files" >&2; exit 2; }
for f in "${inputs[@]}"; do
  [ -f "$f" ] || { echo "error: not a file: $f" >&2; exit 1; }
done

# ---- target format, from the first input -------------------------------------------------
probe() { ffprobe -v error -select_streams "$1" -show_entries "stream=$2" -of csv=p=0 "$3" | head -1 | cut -d, -f1; }
first=${inputs[0]}
if [ -z "$size" ]; then
  size="$(probe v:0 width "$first")x$(probe v:0 height "$first")"
fi
w=${size%x*}; h=${size#*x}
[ -n "$fps" ] || fps=$(probe v:0 r_frame_rate "$first")        # e.g. 25/1
rate=$(probe a:0 sample_rate "$first")
chans=$(probe a:0 channels "$first")
[ -n "$w" ] && [ -n "$h" ] && [ -n "$fps" ] && [ -n "$rate" ] && [ -n "$chans" ] || {
  echo "error: could not read video/audio settings from $first (does it have audio?)" >&2; exit 1; }
layout=stereo; [ "$chans" = "1" ] && layout=mono
fps_val=$(awk -v f="$fps" 'BEGIN{n=split(f,a,"/"); print (n==2 ? a[1]/a[2] : f)}')
echo "joining ${#inputs[@]} files -> ${w}x${h} @ ${fps_val} fps, ${rate} Hz ${layout}" >&2

# ---- normalise each input, then join -----------------------------------------------------
outdir=$(cd "$(dirname "$out")" && pwd)
tmp=$(mktemp -d "$outdir/.join-videos.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
: > "$tmp/list.txt"

n=0
for f in "${inputs[@]}"; do
  n=$((n + 1))
  vdur=$(probe v:0 duration "$f")
  case "$vdur" in ''|N/A) vdur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$f") ;; esac
  nframes=$(awk -v d="$vdur" -v f="$fps_val" 'BEGIN{n=int(d*f+0.5); print (n<1 ? 1 : n)}')
  length=$(awk -v n="$nframes" -v f="$fps_val" 'BEGIN{printf "%.6f", n/f}')
  part=$(printf "%s/%05d.ts" "$tmp" "$n")
  echo "[$n/${#inputs[@]}] $f" >&2
  ffmpeg -nostdin -v error -y -i "$f" -map 0:v:0 -map 0:a:0 \
    -vf "scale=${w}:${h}:force_original_aspect_ratio=decrease,pad=${w}:${h}:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=${fps},tpad=stop_mode=clone:stop_duration=1,format=yuv420p" \
    -c:v libx264 -preset veryfast -crf "$crf" -pix_fmt yuv420p -frames:v "$nframes" \
    -af "aresample=${rate}:async=1:first_pts=0,aformat=channel_layouts=${layout},apad" \
    -c:a aac -ar "$rate" -t "$length" -f mpegts "$part"
  printf "file '%s'\n" "$part" >> "$tmp/list.txt"
done

ffmpeg -nostdin -v error -y -f concat -safe 0 -i "$tmp/list.txt" -c copy -bsf:a aac_adtstoasc \
  -movflags +faststart -f mp4 "$tmp/out.mp4"
mv -f "$tmp/out.mp4" "$out"
echo "wrote $out" >&2
