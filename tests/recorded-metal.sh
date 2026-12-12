#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
binary=${FASTMOTION_BINARY:-.build/release/fastmotion}
modules="$PWD/.work/reference/examples/node_modules"
if [[ ! -x $binary || ! -d $modules/@remotion/bundler ]]; then
    echo 'Run ./build.sh and ./tools/prepare.sh first.' >&2
    exit 1
fi
work=$(mktemp -d .work/recorded-metal-XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir "$work/public"
ln -s "$modules" "$work/node_modules"
printf '{"private":true}\n' > "$work/package.json"
# Asymmetric moving picture makes using stale crop coordinates visible.
ffmpeg -nostdin -v error -f lavfi -i 'testsrc2=size=320x180:rate=24,format=gray,format=yuv420p' \
    -frames:v 24 -c:v libx264 -crf 13 -colorspace bt709 "$work/public/camera.mp4"
ffmpeg -nostdin -v error -f lavfi -i 'color=white:size=160x90:rate=24' -frames:v 24 -c:v libx264 -colorspace bt709 "$work/public/second.mp4"
cat > "$work/index.tsx" <<'TSX'
import React from 'react';
import {AbsoluteFill, Composition, OffthreadVideo, registerRoot, staticFile, useCurrentFrame} from 'remotion';
const Shot = () => {
  const f = useCurrentFrame();
  // Pan during a punch-in. Frames 10..13 expose a moving edge of the background.
  const x = f >= 10 && f < 14 ? 6 * (f - 9) : -f;
  const scale = f >= 10 && f < 14 ? 1 : 1 + f / 48;
  return <AbsoluteFill style={{backgroundColor:'#333333'}}>
    <OffthreadVideo src={staticFile('camera.mp4')} muted
      style={{width:320,height:180,objectFit:'cover',transform:`translateX(${x}px) scale(${scale})`}} />
    <div style={{position:'absolute',bottom:18,left:24,width:180,height:24,backgroundColor:'#171717'}}/>
    <div style={{position:'absolute',bottom:26,left:32,width:150,height:8,backgroundColor:'#eeeeee'}}/>
  </AbsoluteFill>;
};
const Inset = () => {
  const f = useCurrentFrame();
  const full = f >= 12;
  return <AbsoluteFill>
    <OffthreadVideo src={staticFile('camera.mp4')} muted style={{width:320,height:180}} />
    <OffthreadVideo src={staticFile('second.mp4')} muted style={{
      position:'absolute', left:full?0:4*f, top:full?0:20,
      width:full?320:128, height:full?180:72, opacity:full?(f-11)/12:1}} />
    <div style={{position:'absolute',bottom:12,left:24,width:120,height:12,backgroundColor:'#171717'}}/>
  </AbsoluteFill>;
};
registerRoot(() => <>
  <Composition id="Inset" component={Inset} width={320} height={180} durationInFrames={24} fps={24}/>
  <Composition id="Shot" component={Shot} width={320} height={180} durationInFrames={24} fps={24}/></>);
TSX
node tools/bundle.mjs "$work" index.tsx "$work/bundle"
for mode in off auto; do
    FASTMOTION_NATIVE=off FASTMOTION_CACHE=all FASTMOTION_METAL=$mode "$binary" \
        --bundle "$work/bundle" --comp Shot --codec x264 --bitrate 8M --out "$work/$mode.mp4" > "$work/$mode.log"
    grep 'Direct Metal frames:' "$work/$mode.log"
done
# Two 10-frame full-coverage runs use one plate each after the warm-up frame.
grep -qF 'Direct Metal frames: 18 | Static textures built: 2' "$work/auto.log"
grep -qF 'Direct Metal frames: 0' "$work/off.log"
python3 tools/compare.py "$work/off.mp4" "$work/auto.mp4" --max-pts-ms 0 --check-frames 9,10,13,14,15

for mode in off auto; do
    FASTMOTION_NATIVE=off FASTMOTION_CACHE=all FASTMOTION_METAL=$mode "$binary" \
        --bundle "$work/bundle" --comp Inset --codec x264 --bitrate 8M --out "$work/inset-$mode.mp4" > "$work/inset-$mode.log"
    grep 'Direct Metal frames:' "$work/inset-$mode.log"
done
grep -qF 'Direct Metal frames: 23 | Static textures built: 1' "$work/inset-auto.log"
python3 tools/compare.py "$work/inset-off.mp4" "$work/inset-auto.mp4" --max-pts-ms 0 --check-frames 0,11,12,17,23
