#!/bin/bash
# A landscape <Video> in a portrait composition with nested relative captions.
# Pass an installed Remotion project with @remotion/media and a headless shell.
set -euo pipefail
cd "$(dirname "$0")/.."
deps=$(cd "${1:?Pass an installed Remotion project}/node_modules" && pwd -P)
chrome=$(cd "$(dirname "${2:?Pass a headless shell}")" && pwd -P)/$(basename "$2")
mkdir -p .work
work=$(mktemp -d "$PWD/.work/media-test.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export REMOTION_TELEMETRY_DISABLED=1 npm_config_offline=true
ln -s "$deps" "$work/node_modules"
mkdir "$work/public"
echo '{"private":true}' > "$work/package.json"
cat > "$work/index.tsx" <<'JS'
import React from 'react';
import {Video} from '@remotion/media';
import {AbsoluteFill, Composition, Sequence, registerRoot, staticFile, useCurrentFrame, useVideoConfig} from 'remotion';
const Mark = () => {
  const f = useCurrentFrame();
  const cfg = useVideoConfig();
  return <div style={{position:'absolute',top:0,left:0,width:160,height:64,
      background:cfg.durationInFrames===6 ? (f < 3 ? 'blue' : 'red') : 'black'}}/>;
};
const Edit = ({trim=false}) => (
  <AbsoluteFill style={{background:'#000'}}>
    <Video muted src={staticFile('wide.mp4')} style={{width:160,height:240}}
      objectFit="cover" {...(trim ? {trimBefore:1} : {})} />
    <Sequence from={2} durationInFrames={10} layout="none">
      <Sequence from={2} durationInFrames={6} layout="none"><Mark/></Sequence>
    </Sequence>
  </AbsoluteFill>
);
registerRoot(()=> <Composition id="Wide" component={Edit} width={160} height={240} fps={25} durationInFrames={16}/>);
JS
# The yellow edges disappear with a centered cover crop. Stretching leaves yellow bands.
ffmpeg -nostdin -v error -f lavfi -i 'color=yellow:s=320x192:r=25:d=1,drawbox=x=88:y=0:w=144:h=192:c=white:t=fill' \
  -pix_fmt yuv420p -c:v libx264 -colorspace bt709 -color_primaries bt709 -color_trc bt709 -color_range tv "$work/public/wide.mp4"
(cd "$work" && node_modules/.bin/remotion render index.tsx Wide ref.mp4 --browser-executable="$chrome" \
  --concurrency=2 --disable-shared-memory-capture --crf=18 --muted --log=error >render.log)
scene=(node tools/hybrid.mjs --project "$work" --entry index.tsx --comp Wide --scene --painter metal \
  --camera "$work/public/wide.mp4" --decode-ahead 4 --workers 2 --chrome "$chrome" --crf 18)
"${scene[@]}" --record "$work/art" --out "$work/out.mp4" --report "$work/out.json" --compare-with "$work/ref.mp4" > /dev/null
replay=(node tools/hybrid.mjs --project "$work" --comp Wide --camera "$work/public/wide.mp4" --replay "$work/art")
"${replay[@]}" --out "$work/replay.mp4" >/dev/null
cmp "$work/out.mp4" "$work/replay.mp4"
# An OffthreadVideo patch uses a different color transform. Reject it before
# any of its stored artwork can be spliced into the media Video recording.
mkdir "$work/incompatible"
python3 - "$work" <<'PY'
import json,sys
from pathlib import Path
p=Path(sys.argv[1])
d=json.loads((p/'art/manifest.json').read_text())
assert d.pop('mediaCover') is True
(p/'incompatible/manifest.json').write_text(json.dumps(d))
PY
if "${replay[@]}" --patch "$work/incompatible" --out "$work/changed.mp4" >"$work/error" 2>&1; then exit 1; fi
grep -q 'Incompatible overlay patch' "$work/error"
test ! -e "$work/changed.mp4"
echo 'The media replay matched, and an incompatible camera patch was rejected.'
if "${scene[@]}" --props '{"trim":true}' --out "$work/bad.mp4" >"$work/error" 2>&1; then exit 1; fi
test ! -e "$work/bad.mp4"
grep -q untrimmed "$work/error"
python3 - "$work" <<'PY'
from pathlib import Path
import json, subprocess, sys
p = Path(sys.argv[1])
d = json.loads((p/'out.json').read_text())
assert d['count'] == 16 and d['captured'] == 4, d
frames = subprocess.check_output(['ffmpeg','-nostdin','-v','error','-i',p/'out.mp4',
                                  '-pix_fmt','rgb24','-f','rawvideo','-'])
assert len(frames) == 16*160*240*3
def pixel(frame,x,y):
    n = ((frame*240+y)*160+x)*3
    return tuple(frames[n:n+3])
for i in range(16):
    for x in [8, 80, 150]:
        assert min(pixel(i,x,150)) > 235, (i,x,pixel(i,x,150))
    r,g,b = pixel(i,80,32)
    if 4 <= i < 7: assert b > 210 and r < 40, (i,r,g,b)
    elif 7 <= i < 10: assert r > 210 and b < 40, (i,r,g,b)
    else: assert min(r,g,b) > 235, (i,r,g,b)
print('All 16 frames matched Remotion. Cover crop, nested sequence timing and trim rejection passed.')
PY
