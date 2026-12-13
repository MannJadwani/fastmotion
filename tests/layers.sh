#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
deps=$(cd "${1:?Pass a Remotion 4.0.532 project}/node_modules" && pwd -P)
mkdir -p .work
work=$(mktemp -d "$PWD/.work/layers.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
ln -s "$deps" "$work/node_modules"
mkdir "$work/public"
echo '{}' > "$work/package.json"
cp tools/layer.ts "$work/"
cat >"$work/index.tsx" <<'JS'
import React from 'react';
import {AbsoluteFill,Composition,registerRoot,useCurrentFrame} from 'remotion';
import {motionTrack} from './layer';
const pose=motionTrack(25,f=>({
  x:4*f, y: f>=10?30:0, scale:f>=15?1.5:1, rotation:f>=5?90:0, opacity:f>=20?0.5:1
}));
function Scene(){
  const f=useCurrentFrame();
  return <AbsoluteFill data-fm-overlay="">
    <AbsoluteFill data-fm-camera="" />
    <div style={{position:'absolute',left:0,top:0,width:328,height:192,background:'black'}}/>
    <div style={{position:'absolute',left:8,top:8,width:24,height:24,background:'lime'}}/>
    {f!==23 && <div data-fm-layer={pose(f)} style={{position:'absolute',left:64,top:56,width:72,height:24,background:f===24?'blue':'red'}}/>}
  </AbsoluteFill>;
}
registerRoot(()=> <Composition id="test" component={Scene} width={328} height={192} fps={25} durationInFrames={25}/>);
JS
ffmpeg -nostdin -v error -f lavfi -i 'color=white:s=328x192:r=25:d=1' -c:v libx264 \
  -bsf:v h264_metadata=colour_primaries=1:transfer_characteristics=1:matrix_coefficients=1:video_full_range_flag=0 "$work/cam.mp4"
movie=(node tools/hybrid.mjs --project "$work" --comp test --workers 2 --camera "$work/cam.mp4")
"${movie[@]}" --entry index.tsx --layers --sync-frame --regions --deduplicate --record "$work/art" --out "$work/movie.mp4" >"$work/report.json"
"${movie[@]}" --replay "$work/art" --out "$work/copy.mp4" >/dev/null
cmp "$work/movie.mp4" "$work/copy.mp4"
python3 - "$work" <<'PY'
from pathlib import Path
import json,sys,subprocess
p=Path(sys.argv[1])
s=json.loads((p/'report.json').read_text())
assert s['layerCaptures']==2 and s['layerFrames']==24 and s['captured']<=2,s
rgb=subprocess.check_output(['ffmpeg','-v','error','-i',p/'movie.mp4','-pix_fmt','rgb24','-f','rawvideo','-'])
for f in range(25):
    def pixel(x,y):
        i=((f*192+y)*328+x)*3
        return tuple(rgb[i:i+3])
    x,y=100+4*f,68+30*(f>=10)
    assert pixel(20,20)[1]>230
    if f==23:
        assert max(pixel(x,y))<15
        continue
    c=2 if f==24 else 0
    assert abs(pixel(x,y)[c]-(128 if f>=20 else 255))<18
    assert (pixel(x+25,y)[c]>95)==(f<5)
    assert (pixel(x,y+25)[c]>95)==(f>=5)
    assert (pixel(x,y+44)[c]>95)==(f>=15)
print('All 25 frames passed translation, rotation, scale, opacity, occlusion and replay checks.')
PY
