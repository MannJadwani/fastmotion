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
check=$(mktemp -d .work/muted-test-XXXXXXXX)
trap 'rm -rf "$check"' EXIT
node tools/render.mjs --bundle .work/audio-bundle --mode native --comp AudioCheck \
    --frames 4-13 --muted --out "$check/muted.mp4" --report "$check/muted.json"
python3 - "$check" <<'PY'
import json, subprocess, sys
from pathlib import Path
p = Path(sys.argv[1])
report = json.loads((p/'muted.json').read_text())
assert report['audio'] == 'muted' and report['gpu']['renderer']
assert 'muxSeconds' not in report
streams = json.loads(subprocess.check_output(['ffprobe','-v','error','-show_streams','-of','json',p/'muted.mp4']))['streams']
assert len(streams) == 1 and streams[0]['codec_type'] == 'video' and int(streams[0]['nb_frames']) == 10
PY
echo 'Smoke tests passed'
