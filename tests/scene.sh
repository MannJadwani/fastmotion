#!/bin/bash
# Exercise the original composition with Remotion itself, then FastMotion.
set -euo pipefail
cd "$(dirname "$0")/.."
deps=$(cd "${1:?Pass an installed Remotion project}/node_modules" && pwd -P)
chrome=$(cd "$(dirname "${2:?Pass the path to the installed headless shell}")" && pwd -P)/$(basename "$2")
mkdir -p .work
work=$(mktemp -d "$PWD/.work/scene-test.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export REMOTION_TELEMETRY_DISABLED=1 npm_config_offline=true
ln -s "$deps" "$work/node_modules"
mkdir "$work/public"
echo '{"private":true}' > "$work/package.json"
cat > "$work/index.tsx" <<'JS'
import {AbsoluteFill, Composition, OffthreadVideo, registerRoot, staticFile, useCurrentFrame, getInputProps, getRemotionEnvironment} from 'remotion';
const InvalidTiming = () => <AbsoluteFill from={10}>Wrong time</AbsoluteFill>;
const Track = ({tag="demo", invalid=false, timed=false, audible=false}) => {
  const frame = useCurrentFrame();
  return <AbsoluteFill style={{backgroundColor:'black'}}>
    <AbsoluteFill style={{transform:'scale('+(1+frame/1300)+')'}}>
      <OffthreadVideo src={staticFile(audible?'audible.mp4':'camera.mp4')} muted={!audible} {...(invalid?{trimBefore:4}:{})}
        style={{width:'100%',height:'100%',objectFit:'cover'}} />
    </AbsoluteFill>
    <AbsoluteFill style={{background:'linear-gradient(to bottom, rgba(0, 0, 0, 0) 55%, rgba(0, 0, 0, 0.55) 100%)'}}/>
    <div style={{position:'absolute',left:12,top:12,fontSize:20,padding:'4px',backgroundColor:'black',
      color:'white',transform:'translateX('+Math.min(32,frame)+'px)'}}>{getRemotionEnvironment().isRendering ? (getInputProps().tag || tag) : 'preview'}</div>
    <div style={{position:'absolute',bottom:10,left:15,fontSize:25,color:'white'}}>
      <span style={{color:frame>=16?'yellow':'white'}}>Check{' '}</span>
      <span style={{color:frame>=33?'lime':'white'}}>this</span>
    </div>
    {timed && <InvalidTiming />}
    {frame===35?<div style={{position:'absolute',top:60,left:170,width:60,height:60,backgroundColor:'red'}}/>:null}
  </AbsoluteFill>
};
registerRoot(()=><Composition id="Test" durationInFrames={72} fps={30} width={328} height={192} component={Track}/>);
JS
ffmpeg -nostdin -v error -f lavfi -i 'testsrc2=s=328x192:r=24000/1001:d=3' -pix_fmt yuv420p -c:v libx264 \
  -color_range tv -colorspace bt709 -color_primaries bt709 -color_trc bt709 "$work/public/camera.mp4"
base=(node tools/hybrid.mjs --project "$work" --camera "$work/public/camera.mp4" --comp Test --workers 3)
scene=("${base[@]}" --scene --entry index.tsx --chrome "$chrome")
for range in 0-71 30-44; do
  (cd "$work" && ./node_modules/.bin/remotion render index.tsx Test "stock-$range.mp4" --frames="$range" --props='{"tag":"Proof"}' \
    --browser-executable="$chrome" --concurrency=3 --log=error)
  for decoder in software videotoolbox; do
    name="$decoder-$range"
    "${scene[@]}" --decoder "$decoder" --frames "$range" --props '{"tag":"Proof"}' --out "$work/$name.mp4" --report "$work/$name.json" \
      --compare-with "$work/stock-$range.mp4" > /dev/null
    python3 - "$work/$name.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
cmp=d['comparison']
assert cmp['candidate']['file']==sys.argv[1].split('/')[-1].replace('.json','.mp4')
assert cmp['passed'] and cmp['video']['mean_ssim']==1 and cmp['video']['psnr_db']=='inf', cmp
assert d['sharedOutput']==(d['scene']['transport']=='shared-memory')
assert d['scene']['sourceSamples']<d['count'] and d['captured']==d['count']
print(d['scene']['transport'],d['scene']['decoder'],d['first'],d['count'],'exact')
PY
  done
done
# The browser painter can also keep Chromium's final draw while sending
# shared BGRA straight to Remotion's BT.709 VideoToolbox pipeline.
if python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))["sharedOutput"] else 1)' "$work/videotoolbox-0-71.json"; then
  (cd "$work" && ./node_modules/.bin/remotion render index.tsx Test "hardware-ref.mp4" \
    --props='{"tag":"Proof"}' --browser-executable="$chrome" --concurrency=3 --log=error \
    --color-space=bt709 --hardware-acceleration=required --video-bitrate=2000K)
  "${scene[@]}" --decoder videotoolbox --hardware-bps 2000000 --props '{"tag":"Proof"}' \
    --out "$work/hardware.mp4" --report "$work/hardware.json" --compare-with "$work/hardware-ref.mp4" > /dev/null
  python3 - "$work/hardware.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
assert d['painter']=='browser' and d['sharedOutput'] and d['encoder']=={'bps':2000000}
v=d['comparison']['video']
assert d['comparison']['passed'] and v['frames_compared']==72 and v['max_pts_drift_us']==0, v
print('Hardware encoding passed all 72 browser frames at 2 Mbps, SSIM',v['mean_ssim'])
PY
else
  if "${scene[@]}" --frames 0-1 --hardware-bps 2000000 --out "$work/unavailable.mp4" >"$work/failure" 2>&1; then
    echo 'Expected an error without shared capture' >&2
    exit 1
  fi
  grep -q 'Hardware encoding needs shared memory' "$work/failure" || { cat "$work/failure"; exit 1; }
  test ! -e "$work/unavailable.mp4"
  echo 'An older renderer rejected unsupported hardware output without publishing a movie.'
fi
# At this tiny resolution, repeated stock ANGLE exports of the zoom can
# differ by more than the entire quality tolerance. Use deterministic CPU
# rasterization on both sides here and require exact decoded frames.
printf '#!/bin/bash\nexec %q "$@" --disable-gpu-rasterization --disable-gpu-compositing --disable-gpu\n' "$chrome" > "$work/fixed-chrome"
chmod +x "$work/fixed-chrome"
matched=(node tools/render.mjs --project "$work" --entry index.tsx --comp Test --workers 3 --crf 18 --frames 30-44 --muted --chrome "$work/fixed-chrome" --props '{"tag":"Proof"}')
"${matched[@]}" --mode remotion --out "$work/normal.mp4" > /dev/null
"${matched[@]}" --stream-camera camera.mp4 --out "$work/live.mp4" --report "$work/live.json" \
    --compare-with "$work/normal.mp4" > /dev/null
python3 - "$work/live.json" <<'PY'
import json,sys
report=json.load(open(sys.argv[1]))
assert report['camera']['frames']==15 and report['comparison']['passed'], report
assert report['comparison']['video']['mean_ssim']==1 and report['comparison']['video']['psnr_db']=='inf'
print('Match streamed all 15 frames at their original timeline positions with exact pixels')
PY
"${matched[@]}" --stream-camera camera.mp4 --prefetch-camera --out "$work/ahead.mp4" --report "$work/ahead.json" \
    --compare-with "$work/normal.mp4" > /dev/null
python3 - "$work/ahead.json" <<'PY'
import json,sys
report=json.load(open(sys.argv[1]))
assert report['camera']['frames']==15 and report['comparison']['passed'], report
assert report['camera']['prefetchMatches']>0 and report['comparison']['video']['max_pts_drift_us']==0
assert report['comparison']['video']['mean_ssim']==1 and report['comparison']['video']['psnr_db']=='inf'
print('Camera prefetch passed with exact pixels, held frames and a partial range')
PY
if "${scene[@]}" --props '{"invalid":true}' --out "$work/rejected.mp4" > "$work/failure" 2>&1; then exit 1; fi
grep -q 'untrimmed OffthreadVideo' "$work/failure"
test ! -f "$work/rejected.mp4"
if "${scene[@]}" --props '{"timed":true}' --out "$work/early.mp4" > "$work/failure" 2>&1; then exit 1; fi
grep -q 'timed or extended AbsoluteFill' "$work/failure"
test ! -f "$work/early.mp4"
ffmpeg -nostdin -v error -f lavfi -i 'sine=frequency=440:sample_rate=48000:duration=2.4' -c:a aac "$work/mix.m4a"
ffmpeg -nostdin -v error -i "$work/public/camera.mp4" -i "$work/mix.m4a" -c copy "$work/public/audible.mp4"
# Match also has to keep Remotion's audio registration when the camera is
# audible. Exercise the project's own audio mix without --audio-from.
audible=(node tools/render.mjs --project "$work" --entry index.tsx --comp Test --workers 3 --crf 18 --chrome "$work/fixed-chrome" --props '{"audible":true}')
"${audible[@]}" --mode remotion --out "$work/mixed-reference.mp4" >/dev/null
"${audible[@]}" --stream-camera audible.mp4 --prefetch-camera --out "$work/mixed-live.mp4" \
    --report "$work/mixed-live.json" --compare-with "$work/mixed-reference.mp4" >/dev/null
python3 - "$work/mixed-live.json" <<'PY'
import json,sys
r=json.load(open(sys.argv[1]))
check=r['comparison']
assert r['camera']['frames']==72 and r['audio']=='project', r
assert check['passed'] and check['video']['psnr_db']=='inf',check
assert len(check['audio'])==1 and check['audio'][0]['difference_peak_dbfs']=='-inf',check
assert check['audio'][0]['reference']['samples']>0
print('The streamed camera kept all 72 pictures and all samples of the project audio')
PY
audio=(node tools/hybrid.mjs --scene --entry index.tsx --chrome "$chrome" --project "$work" --comp Test --workers 3 --props '{"audible":true}' --camera "$work/public/audible.mp4")
if "${audio[@]}" --out "$work/silent.mp4" > "$work/failure" 2>&1; then exit 1; fi
grep -q 'unmuted camera audio' "$work/failure" || { cat "$work/failure"; exit 1; }
test ! -f "$work/silent.mp4"
ffmpeg -nostdin -v error -i "$work/mix.m4a" -c copy -t 1 "$work/short.m4a"
if "${audio[@]}" --audio-from "$work/short.m4a" --out "$work/short.mp4" > "$work/failure" 2>&1; then exit 1; fi
grep -q 'match the full composition duration' "$work/failure"
test ! -f "$work/short.mp4"
"${audio[@]}" --audio-from "$work/mix.m4a" --out "$work/mixed.mp4" > /dev/null
for file in mix.m4a mixed.mp4; do
  ffmpeg -nostdin -v error -i "$work/$file" -map 0:a:0 -c copy -f adts "$work/$file.aac"
done
cmp "$work/mix.m4a.aac" "$work/mixed.mp4.aac"
echo 'Timed overlays and incomplete audio rejected. Supplied AAC track copied exactly.'
extra=()
if grep -q 'shared-memory' "$work/software-0-71.json"; then extra=(--shared-output); fi
"${scene[@]}" --painter metal --layers --slots 3 --record "$work/art" --out "$work/gpu.mp4" \
  --report "$work/gpu.json" "${extra[@]}" >/dev/null
"${base[@]}" --replay "$work/art" --slots 1 --out "$work/copy.mp4" "${extra[@]}" >/dev/null
cmp "$work/gpu.mp4" "$work/copy.mp4"
python3 - "$work" <<'PY'
from pathlib import Path
import json,sys
p=Path(sys.argv[1])
d=json.loads((p/'gpu.json').read_text())
assert d['layerCaptures']==1 and d['layerFrames']==72 and d['captured']==5, d
assert d['metalGradient'] and d['timedCamera']
assert not list(p.glob('.hybrid-*'))
print('Metal recorded and replayed the same 72 frames, including the one-frame flash')
PY
