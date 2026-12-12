#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
cargo test --locked
python3 -B tests/test_compare.py -v
binary=.build/release/fastmotion
mkdir -p out/results
python3 tools/benchmark.py baseline out/audio-base.mp4 --audio
python3 tools/benchmark.py x264 out/audio-fastmotion.mp4 --audio
python3 tools/compare.py out/audio-{base,fastmotion}.mp4 --output out/results/audio-check.json --check-frames 0,29,30,60,179
"$binary" --comp AudioCheck --bundle .work/audio-bundle --frames 29-35 --workers 3 --out out/range.mp4
test "$(ffprobe -v error -select_streams v -show_entries stream=nb_frames -of csv=p=0 out/range.mp4)" = 7
before=$(shasum -a 256 out/range.mp4)
for bad in '--frames 15-7' '--frames 0-180' '--workers 0' '--bitrate inf' '--props nope'; do
    if "$binary" --comp AudioCheck --bundle .work/audio-bundle --out out/range.mp4 $bad; then
        echo "Unexpected success for $bad" >&2
        exit 1
    fi
done
test "$before" = "$(shasum -a 256 out/range.mp4)"
echo 'Smoke tests passed'
