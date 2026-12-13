#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Borrow only an installed toolchain. No footage or source from the host
# project enters this test. This exercises the version-specific capture path.
project=${1:?Supply a project with Remotion 4.0.532 installed}
modules=$(cd "$project/node_modules" && pwd)
if [[ ! -d "$modules/.remotion/chrome-headless-shell" ]]; then
    echo "Install Remotion 4.0.532 and its headless shell in the supplied project first." >&2
    exit 2
fi
export REMOTION_TELEMETRY_DISABLED=1 npm_config_offline=true
mkdir -p .work
work=$(mktemp -d .work/match-test-XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir "$work/public"
ln -s "$modules" "$work/node_modules"
printf '{"private":true}\n' >"$work/package.json"
# One eligible clip and one that has no explicit color tags. The second
# should use the original extractor even on machines with a hardware decoder.
for clip in tagged plain; do
    color=(-colorspace unknown)
    if [[ $clip == tagged ]]; then
        color=(-colorspace bt709 -color_trc bt709 -color_primaries bt709 -color_range tv)
    fi
    ffmpeg -v error -nostdin -f lavfi -i testsrc2=size=320x180:rate=25 \
        -frames:v 64 -c:v libx264 -pix_fmt yuv420p "${color[@]}" "$work/public/$clip.mp4"
done
cat >"$work/index.tsx" <<'TSX'
import React from 'react';
import {AbsoluteFill, Composition, OffthreadVideo, registerRoot, staticFile, useCurrentFrame} from 'remotion';
const Test = ({shift}) => {
  const f = useCurrentFrame();
  return <AbsoluteFill style={{backgroundColor: f === 12 ? 'red' : 'navy'}}>
    {f >= 18 && <OffthreadVideo muted src={staticFile(f < 37 ? 'tagged.mp4' : 'plain.mp4')}/>}
    <div style={{position:'absolute',top:25,left:20 + shift + (f < 18 ? 0 : f),width:36,height:24,background:'white'}}/>
  </AbsoluteFill>;
};
registerRoot(() => <Composition id="Test" component={Test} durationInFrames={50} fps={25}
  width={320} height={180} defaultProps={{shift:0}}/>);
TSX
args=(node tools/render.mjs --project "$work" --entry index.tsx --comp Test --workers 3 --bitrate 2M --muted --development)
"${args[@]}" --frames 4-46 --mode remotion --out "$work/reference.mp4"
"${args[@]}" --frames 4-46 --deduplicate --out "$work/actual.mp4" --report "$work/actual.json" --compare-with "$work/reference.mp4"
python3 - "$work/actual.json" <<'PY'
import json,sys
v = json.load(open(sys.argv[1]))
check = v["comparison"]
assert check["candidate"]["file"] == "actual.mp4"
assert check["passed"] and check["video"]["frames_compared"] == 43
assert check["video"]["max_pts_drift_us"] == 0
assert v["mode"] == "match" and v["capture"]["active"]
for field in ("streamedFrames", "stockFrames", "duplicateFrames", "peakBacklog"):
    assert v["capture"][field] > 0, v
PY
# A camera switches on mid-shot and is then replaced by another source.
# Leave normal Remotion video extraction in place for the other source.
"${args[@]}" --frames 4-46 --stream-camera tagged.mp4 --out "$work/stream.mp4" \
    --report "$work/stream.json" --compare-with "$work/reference.mp4"
python3 - "$work/stream.json" <<'PY'
import json,sys
report = json.load(open(sys.argv[1]))
assert report['camera']['frames'] == 19, report
assert report['capture']['stockFrames'] > 0 and report['comparison']['passed']
assert report['comparison']['video']['max_pts_drift_us'] == 0
PY
expect_failure() {
    expected=$1
    shift
    code=0
    "${args[@]}" "$@" >"$work/error.log" 2>&1 || code=$?
    if [[ $code -ne $expected ]]; then
        cat "$work/error.log" >&2
        exit 1
    fi
}
# A wrong picture returns 1 and keeps the result for inspection.
expect_failure 1 --frames 4-46 --props '{"shift":70}' --out "$work/changed.mp4" \
    --report "$work/changed.json" --compare-with "$work/reference.mp4"
test -s "$work/changed.mp4"
python3 - "$work/changed.json" <<'PY'
import json,sys
v = json.load(open(sys.argv[1]))
assert v["comparison"]["passed"] is False and v["comparison"]["errors"]
assert v["capture"]["duplicateFrames"] == 0
PY
before=$(shasum -a 256 "$work/actual.mp4")
expect_failure 2 --out "$work/actual.mp4"
test "$before" = "$(shasum -a 256 "$work/actual.mp4")"
expect_failure 2 --out "$work/public/nested.mp4"
expect_failure 2 --out "$work/bad.mp4" --frames 27-19
expect_failure 2 --out "$work/bad.mp4" --audio-from "$work/actual.mp4"
expect_failure 2 --out "$work/bad.mp4" --mode native --deduplicate
expect_failure 2 --out "$work/bad.mp4" --crf 14
expect_failure 2 --out "$work/bad.mp4" --x264-preset bad
expect_failure 2 --out "$work/bad.mp4" --mode native --x264-preset fast
expect_failure 2 --out "$work/bad.mp4" --mode native --color-space bt601
expect_failure 2 --out "$work/bad.mp4" --jpeg-capture
expect_failure 2 --out "$work/bad.mp4" --mode native --jpeg-capture --codec h264
expect_failure 2 --out "$work/bad.mp4" --single-ref
expect_failure 2 --out "$work/bad.mp4" --mode remotion --stream-camera tagged.mp4
expect_failure 2 --out "$work/bad.mp4" --decoder software
expect_failure 2 --out "$work/bad.mp4" --prefetch-camera
expect_failure 2 --out "$work/bad.mp4" --stream-camera plain.mp4
test ! -e "$work/bad.mp4"
node tools/render.mjs --project "$work" --entry index.tsx --comp Test --frames 20-34 \
    --workers 3 --color-space bt601 --crf 14 --x264-preset fast --single-ref --development --muted \
    --report "$work/quality.json" --out "$work/quality.mp4"
python3 - "$work" <<'PY'
import json, subprocess, sys
from pathlib import Path
p = Path(sys.argv[1])
info = json.loads((p/"quality.json").read_text())
assert info["crf"] == 14 and info["colorSpace"] == "bt601" and info["preset"] == "fast"
assert info["capture"]["streamedFrames"] > 0 and info["singleRef"]
assert b"ref=1 " in (p/"quality.mp4").read_bytes()
stream = json.loads(subprocess.check_output(["ffprobe","-v","error","-show_streams","-of","json",p/"quality.mp4"]))["streams"][0]
assert stream["nb_frames"] == "15" and stream["color_space"] == "bt470bg" and stream["color_range"] == "pc"
PY
test -z "$(find "$work" -name '.fastmotion-*' -print -quit)"
echo 'Match tests passed'
