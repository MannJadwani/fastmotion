#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
bin=target/release/fastcut
mkdir -p .work
tmp=$(mktemp -d .work/cuts-XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
ffmpeg -v error -nostdin -f lavfi -i testsrc2=s=320x180:r=30:d=5 -f lavfi -i sine=f=500:d=5:r=48000 \
    -c:v libx264 -pix_fmt yuv420p -g 30 -bf 0 -sc_threshold 0 -colorspace bt709 -color_primaries bt709 \
    -bsf:v h264_metadata=colour_primaries=1:transfer_characteristics=1:matrix_coefficients=1:video_full_range_flag=0 -color_trc bt709 -color_range tv -c:a aac "$tmp/footage one.mp4"
cat > "$tmp/trim.json" <<'JSON'
{"fps":30,"clips":[{"source":"footage one.mp4","start_ms":1000,"end_ms":2000}]}
JSON
"$bin" "$tmp/trim.json" "$tmp/copy.mp4" smart | grep '"copied_video":true'
# Verify every retained frame against the raw recording, including the last.
hashes() {
    ffmpeg -v error -nostdin -i "$1" -an -vf "$2,setpts=PTS-STARTPTS" -f framemd5 - | grep '^0,'
}
hashes "$tmp/footage one.mp4" 'trim=start=1:end=2' > "$tmp/expected"
hashes "$tmp/copy.mp4" null > "$tmp/actual"
diff "$tmp/expected" "$tmp/actual"
cat > "$tmp/cuts.json" <<'JSON'
{"fps":30,"clips":[{"source":"footage one.mp4","start_ms":3850,"end_ms":4720},
                  {"source":"footage one.mp4","start_ms":130,"end_ms":820}]}
JSON
"$bin" "$tmp/cuts.json" "$tmp/edit.mp4" smart | grep '"copied_video":false'
ffmpeg -v error -nostdin -i "$tmp/footage one.mp4" -filter_complex \
'[0:v]trim=start=3.85:end=4.72,setpts=PTS-STARTPTS[v0];[0:a]atrim=start=3.85:end=4.72,asetpts=PTS-STARTPTS,afade=t=in:d=0.01,afade=t=out:st=0.86:d=0.01[a0];
[0:v]trim=start=0.13:end=0.82,setpts=PTS-STARTPTS[v1];[0:a]atrim=start=0.13:end=0.82,asetpts=PTS-STARTPTS,afade=t=in:d=0.01,afade=t=out:st=0.68:d=0.01[a1];
[v0][a0][v1][a1]concat=n=2:v=1:a=1[v][a]' -map '[v]' -map '[a]' -c:v libx264 -preset medium -crf 16 -threads 10 \
-pix_fmt yuv420p -colorspace bt709 -color_primaries bt709 -color_trc bt709 -r 30 -c:a aac -b:a 192k -movflags +faststart "$tmp/control.mp4"
python3 tools/compare.py "$tmp/control.mp4" "$tmp/edit.mp4" --max-pts-ms 0 --min-ssim 1 --min-frame-ssim 1 --output "$tmp/check.json" >/dev/null
if "$bin" "$tmp/cuts.json" "$tmp/edit.mp4"; then exit 1; fi
sed 's/2000/9000/' "$tmp/trim.json" > "$tmp/bad.json"
if "$bin" "$tmp/bad.json" "$tmp/bad.mp4"; then exit 1; fi
test ! -e "$tmp/bad.mp4"
echo 'Packet copy, reordered cuts, audio fades, timing and failure checks passed.'
