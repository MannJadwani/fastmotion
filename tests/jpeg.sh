#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
modules=$(cd "${1:?Supply a project with Remotion 4.0.532}/node_modules" && pwd)
export REMOTION_TELEMETRY_DISABLED=1 npm_config_offline=true
work=$(mktemp -d .work/jpeg-test-XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir "$work/public"
ln -s "$modules" "$work/node_modules"
printf '{"private":true}\n' > "$work/package.json"
# Width deliberately not divisible by 16 to exercise the Metal BT.709 converter.
ffmpeg -nostdin -v error -f lavfi -i testsrc2=size=328x192:rate=25,setparams=range=limited:color_primaries=bt709:color_trc=bt709:colorspace=bt709 \
    -frames:v 36 -c:v libx264 -pix_fmt yuv420p -colorspace bt709 -color_trc bt709 \
    -color_primaries bt709 -color_range tv "$work/public/clip.mp4"
ffprobe -v error -select_streams v:0 -show_entries stream=color_space,color_transfer,color_primaries \
    -of csv=p=0 "$work/public/clip.mp4" | grep -qx 'bt709,bt709,bt709'
cat > "$work/index.tsx" <<'TSX'
import React from 'react';
import {AbsoluteFill, Composition, OffthreadVideo, registerRoot, staticFile} from 'remotion';
const Video = () => <AbsoluteFill>
  <OffthreadVideo src={staticFile('clip.mp4')} muted style={{width:328,height:192}}/>
</AbsoluteFill>;
registerRoot(() => <Composition id="Video" component={Video} durationInFrames={36}
  fps={25} width={328} height={192}/>);
TSX
for color in bt601 bt709; do
    rate=(--bitrate 3M)
    if [[ "$color" = bt601 ]]; then rate=(--crf 14 --x264-preset fast); fi
    args=(node tools/render.mjs --project "$work" --entry index.tsx --comp Video --workers 3
          --color-space "$color" "${rate[@]}" --muted --development)
    "${args[@]}" --mode remotion --out "$work/ref-$color.mp4"
    "${args[@]}" --mode native --jpeg-capture --out "$work/test-$color.mp4" \
        --compare-with "$work/ref-$color.mp4" --report "$work/$color.json"
    python3 - "$work/$color.json" <<'PY'
import json, sys
info = json.load(open(sys.argv[1]))
assert info["jpegCapture"] and info["mode"] == "native" and info["comparison"]["passed"]
v = info["comparison"]["video"]
assert v["frames_compared"] == 36 and v["max_pts_drift_us"] == 0
print("Mean SSIM", v["mean_ssim"])
PY
done
echo 'Native JPEG tests passed'
