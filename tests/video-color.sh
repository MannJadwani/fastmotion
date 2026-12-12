#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .work
work=$(mktemp -d .work/video-color-XXXXXXXX)
trap 'rm -rf "$work"' EXIT
swiftc -O Sources/VideoColor.swift tests/VideoColorCheck.swift -o "$work/check"
export FASTMOTION_COLOR=auto FASTMOTION_METAL=auto
make_clip() {
    local src="nullsrc=s=${2}x96:r=25,geq=lum='mod(X+Y*3+N*5,256)':cb='mod(X*7+Y,256)':cr='mod(X*3+Y*2,256)'"
    ffmpeg -nostdin -v error -f lavfi -i "$src,setparams=range=$3:color_primaries=bt709:color_trc=$4:colorspace=${5:-bt709}" \
        -frames:v 3 -threads 1 -pix_fmt "${6:-yuv420p}" -c:v libx264 -crf 15 "$work/$1.mp4"
}
make_clip limited 1080 limited bt709
make_clip aligned 1088 limited bt709
# Strip the two optional H.264 tags explicitly, preserving the BT.709 matrix.
ffmpeg -nostdin -v error -i "$work/limited.mp4" -c copy \
    -bsf:v h264_metadata=colour_primaries=2:transfer_characteristics=2 \
    -color_primaries unknown -color_trc unknown "$work/matrix.mp4"
make_clip full 1080 full bt709
make_clip hlg 1080 limited arib-std-b67
make_clip bt601 1080 limited bt709 smpte170m
if ffmpeg -hide_banner -h encoder=libx264 2>&1 | grep "Supported pixel formats:" | grep -q yuv420p10le; then
    make_clip ten 1080 limited bt709 bt709 yuv420p10le
    "$work/check" "$work/ten.mp4"
fi
ffmpeg -nostdin -v error -threads 1 -i "$work/limited.mp4" -pix_fmt rgb24 -f rawvideo "$work/expected.rgb"
"$work/check" "$work/limited.mp4" "$work/expected.rgb"
ffprobe -v error -select_streams v:0 -show_entries stream=color_space,color_transfer,color_primaries \
    -of csv=p=0 "$work/matrix.mp4" | grep -qx 'bt709,unknown,unknown'
"$work/check" "$work/matrix.mp4" "$work/expected.rgb"
for name in aligned full hlg bt601; do "$work/check" "$work/$name.mp4"; done
FASTMOTION_COLOR=system "$work/check" "$work/limited.mp4"
FASTMOTION_METAL=off "$work/check" "$work/limited.mp4"
echo 'Source checks passed for unsupported formats and both opt-outs.'
