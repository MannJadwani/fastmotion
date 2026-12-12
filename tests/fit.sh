#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
binary=${FASTMOTION_BINARY:-.build/release/fastmotion}
modules="$PWD/.work/reference/examples/node_modules"
if [[ ! -x $binary || ! -d $modules/@remotion/bundler ]]; then
    echo 'Run ./build.sh and ./tools/prepare.sh first.' >&2
    exit 1
fi
work=$(mktemp -d .work/fit-test-XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir "$work/public"
ln -s "$modules" "$work/node_modules"
printf '{"private":true}\n' > "$work/package.json"
# A white left half and a white top half give measurable crop boundaries.
ffmpeg -nostdin -loglevel error -f lavfi -i 'color=black:s=256x128:r=25,drawbox=0:0:128:128:white:t=fill' \
    -frames:v 4 -c:v libx264 -pix_fmt yuv420p "$work/public/wide.mp4"
ffmpeg -nostdin -loglevel error -f lavfi -i 'color=black:s=128x256,drawbox=0:0:128:128:white:t=fill' \
    -frames:v 1 "$work/public/tall.png"
cat > "$work/index.tsx" <<'TSX'
import React from 'react';
import {AbsoluteFill, Composition, Img, OffthreadVideo, registerRoot, staticFile} from 'remotion';
const Cover = () => (
  <AbsoluteFill>
    <OffthreadVideo src={staticFile('wide.mp4')} muted style={{width:128,height:128,objectFit:'cover',objectPosition:'62% 50%'}} />
  </AbsoluteFill>
);
const Images = () => (
  <AbsoluteFill style={{backgroundColor:'black'}}>
    <Img src={staticFile('tall.png')} style={{width:128,height:128,objectFit:'cover',objectPosition:'center 75%'}} />
    <Img src={staticFile('tall.png')} style={{width:128,height:128,objectFit:'contain',objectPosition:'right 6px top 4px'}} />
  </AbsoluteFill>
);
const Root = () => <>
  <Composition id="Cover" component={Cover} width={128} height={128} durationInFrames={4} fps={25} />
  <Composition id="Images" component={Images} width={128} height={256} durationInFrames={1} fps={25} />
</>;
registerRoot(Root);
TSX
node tools/bundle.mjs "$work" index.tsx "$work/bundle"
for mode in off auto; do
    FASTMOTION_NATIVE=auto FASTMOTION_CACHE=all FASTMOTION_METAL=$mode "$binary" --bundle "$work/bundle" --comp Cover --out "$work/$mode.mp4" > "$work/$mode.log"
done
grep -E 'Direct Metal frames: [1-9]' "$work/auto.log"
grep -F 'Direct Metal frames: 0' "$work/off.log"
"$binary" --bundle "$work/bundle" --comp Images --out "$work/images.mp4"
python3 - "$work" <<'PY'
from pathlib import Path
import subprocess, sys
path = Path(sys.argv[1])
def pixels(name):
    return subprocess.check_output(['ffmpeg', '-nostdin', '-v', 'error', '-i', path / (name+'.mp4'),
                                    '-pix_fmt', 'gray', '-f', 'rawvideo', '-'])
for mode in ('off', 'auto'):
    data = pixels(mode)
    assert len(data) == 4 * 128 * 128
    for frame in range(4):
        start = (frame * 128 + 64) * 128
        width = sum(v > 127 for v in data[start:start+128])
        assert abs(width - 128 * .38) <= 1, (mode, frame, width)
img = pixels('images')
assert len(img) == 128 * 256
assert [i for i,v in enumerate(img[64:128*128:128]) if v > 127] == list(range(32))
assert [i for i,v in enumerate(img[148*128:149*128]) if v > 127] == list(range(58,122))
assert [i for i,v in enumerate(img[128*128+90::128]) if v > 127] == list(range(4,68))
print('Media position tests passed')
PY
