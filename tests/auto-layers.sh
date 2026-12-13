#!/bin/bash
# Exercise the original TSX, including a retimed insert and a one-frame cover.
set -euo pipefail
cd "$(dirname "$0")/.."
deps=$(cd "$1/node_modules" && pwd -P)
chrome=$(cd "$(dirname "$2")" && pwd -P)/$(basename "$2")
mkdir -p .work
work=$(mktemp -d "$PWD/.work/automatic.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export REMOTION_TELEMETRY_DISABLED=1 npm_config_offline=true
ln -s "$deps" "$work/node_modules"
mkdir "$work/public"
echo '{"private":true}' > "$work/package.json"
cat > "$work/index.tsx" <<'JS'
import React from 'react';
import {AbsoluteFill, Composition, registerRoot, staticFile, OffthreadVideo, Sequence, useCurrentFrame} from 'remotion';
const Camera = () => <AbsoluteFill style={{backgroundColor:'black'}}>
  <OffthreadVideo src={staticFile('camera.mp4')} muted style={{width:'100%',height:'100%',objectFit:'cover'}} />
</AbsoluteFill>;
const Scene = ({bad=false, motion=false, behind=false}) => {
  const f=useCurrentFrame();
  return <AbsoluteFill style={{background:bad?'red':'black'}}>
    {behind && <div style={{position:'absolute',inset:0,background:'red'}}/>}
    <AbsoluteFill style={{transform:'scale(1.1)'}}>
      <OffthreadVideo muted src={staticFile('camera.mp4')} playbackRate={motion?0.5:1}
        style={{width:328,height:192}} />
    </AbsoluteFill>
    {f>=4 && f<20 && <div style={{position:'absolute',left:0,top:0,width:328,height:64,background:'black',overflow:'hidden'}}>
      <Sequence from={4} layout="none"><OffthreadVideo src={staticFile('cut.mp4')} muted startFrom={3}
        playbackRate={0.5} style={{width:328,height:64,objectFit:'cover',display:'block'}}/></Sequence>
    </div>}
    <div style={{position:'absolute',left:60,top:96,opacity:f/24,transform:'scale('+(0.9+f*0.01)+')'}}>
      <span style={{fontSize:23,color:'white'}}>Hello</span>
    </div>
    {f===17 && <div style={{position:'absolute',left:0,top:0,width:328,height:192,background:'white'}}/>}
  </AbsoluteFill>;
};
registerRoot(()=> <>
  <Composition id="Main" component={Scene} width={328} height={192} fps={25} durationInFrames={25}/>
  <Composition id="Camera" component={Camera} width={328} height={192} fps={25} durationInFrames={25}/>
</>);
JS
movie=(node tools/hybrid.mjs --project "$work" --camera "$work/public/camera.mp4" --workers 2)
for src in camera cut; do
  color=red
  if [[ $src == cut ]]; then color=blue; fi
  ffmpeg -nostdin -v error -f lavfi -i "color=$color:s=328x192:r=25:d=1" -c:v libx264 \
    -bsf:v h264_metadata=colour_primaries=1:transfer_characteristics=1:matrix_coefficients=1:video_full_range_flag=0 "$work/public/$src.mp4"
done
input=$(shasum -a 256 "$work/index.tsx")
automatic=("${movie[@]}" --entry index.tsx --comp Main --auto-layers --deduplicate --regions --layers --chrome "$chrome")
"${automatic[@]}" --decode-ahead 4 --record "$work/art" --out "$work/main.mp4" >"$work/auto.json"
"${movie[@]}" --comp Main --inserts "[\"$work/public/cut.mp4\"]" --replay "$work/art" \
  --decode-ahead 0 --out "$work/replay.mp4" > /dev/null
cmp "$work/main.mp4" "$work/replay.mp4"
if [[ $# -ge 3 ]]; then
  # Same browser and graphics, once via PNG and once through raw BGRA slots.
  shared=("${movie[@]}" --entry index.tsx --comp Main --auto-layers --deduplicate --regions --layers --chrome "$3")
  "${shared[@]}" --out "$work/png.mp4" >/dev/null
  "${shared[@]}" --shared-graphics --decode-ahead 4 --out "$work/raw.mp4" >"$work/raw.json"
  cmp "$work/png.mp4" "$work/raw.mp4"
  python3 -c "import json,sys; assert json.load(open(sys.argv[1]))['sharedGraphicsBytes']>0" "$work/raw.json"
  echo 'Transparent shared graphics match PNG frames byte for byte.'
  "${shared[@]}" --rspack --shared-graphics --decode-ahead 4 --out "$work/rspack.mp4" >"$work/rspack.json"
  cmp "$work/raw.mp4" "$work/rspack.mp4"
  python3 -c "import json,sys; assert json.load(open(sys.argv[1]))['bundler']=='rspack'" "$work/rspack.json"
  echo 'Rspack and Webpack rendered the same 25-frame movie.'
fi
for bad in '{"bad":true}' '{"motion":true}' '{"behind":true}'; do
  if "${automatic[@]}" --props "$bad" --out "$work/rejected.mp4" >"$work/error" 2>&1; then exit 1; fi
  grep -Eq 'plain black|composition clock|Keep the camera first' "$work/error" || { cat "$work/error"; exit 1; }
  test ! -f "$work/rejected.mp4"
done
bare=("${movie[@]}" --comp Camera --scene --painter metal --entry index.tsx)
"${bare[@]}" --chrome "$chrome" --no-reuse --out "$work/full.mp4" >/dev/null
"${bare[@]}" --decode-ahead 4 --chrome "$work/no-browser" --out "$work/bare.mp4" >"$work/bare.json"
cmp "$work/full.mp4" "$work/bare.mp4"
test "$input" = "$(shasum -a 256 "$work/index.tsx")"
python3 - "$work" <<'PY'
import json, subprocess, sys
from pathlib import Path
p = Path(sys.argv[1])
auto = json.loads((p/'auto.json').read_text())
assert auto['syncFrame'] and auto['cameraFrames']==25 and auto['insertFrames']==16,auto
assert auto['autoLayers'] and auto['layerFrames']==24 and auto['layerCaptures']==1,auto
assert auto['captured'] < 12 and auto['decodeAhead']==4,auto
bare = json.loads((p/'bare.json').read_text())
assert not bare['scene']['needsBrowser'] and bare['captured']==0,bare
frames = json.loads((p/'art/manifest.json').read_text())['frames']
rgb = subprocess.check_output(['ffmpeg','-v','error','-i',p/'main.mp4','-f','rawvideo','-pix_fmt','rgb24','-'])
assert len(rgb)==328*192*3*25
for f,entry in enumerate(frames):
    g=entry['geometry']
    assert abs(g[2]-328*1.1)<0.001,g
    if f!=17: assert abs(entry['layer']['pose'][6]-f/24)<1e-5, (f,entry)
    if 4<=f<20:
        assert g[7]==1 and abs(g[8]-(3+(f-4)*0.5)/25)<1e-6, (f,g)
    else:
        assert len(g)==7, (f,g)
    i=((f*192+24)*328+100)*3
    r,g,b=rgb[i:i+3]
    if f==17: assert min(r,g,b)>238
    elif 4<=f<20: assert b>210 and r<30
    else: assert r>210 and b<30
assert not list(p.glob('.hybrid-*'))
print('All 25 frames passed camera, cutaway, caption, occlusion and replay checks.')
print('Camera-only Metal matched the full browser pass byte for byte without starting Chromium.')
PY
