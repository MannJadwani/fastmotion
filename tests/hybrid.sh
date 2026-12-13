#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
deps=$(cd "${1:?Pass the path to a Remotion 4.0.532 project}/node_modules" && pwd -P)
mkdir -p .work
work=$(mktemp -d "$PWD/.work/hybrid-test.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
ln -s "$deps" "$work/node_modules"
mkdir "$work/public"
echo '{}' > "$work/package.json"
cat > "$work/index.tsx" <<'JS'
import React from 'react';
import {AbsoluteFill, Composition, registerRoot, useCurrentFrame, delayRender, continueRender} from 'remotion';
const Scene = ({color = 'red'}) => {
  const frame = useCurrentFrame();
  // A frame-specific change arrives after React commits. The fast path must wait.
  const [readyFrame, setReadyFrame] = React.useState(-1);
  React.useLayoutEffect(() => {
    const handle = delayRender('test delayed graphic');
    setTimeout(() => {
      setReadyFrame(frame);
      requestAnimationFrame(() => continueRender(handle));
    }, 8);
  }, [frame]);
  return <AbsoluteFill data-fm-overlay="">
    <AbsoluteFill data-fm-camera="" />
    {frame < 20 && <div style={{position:'absolute',left:frame<8?0:80,top:10,width:64,height:64,background:readyFrame===frame?color:"blue"}} />}
  </AbsoluteFill>;
};
registerRoot(() => <Composition id="test" component={Scene} width={328} height={192} fps={25} durationInFrames={25} />);
JS
ffmpeg -nostdin -v error -f lavfi -i 'testsrc2=s=328x192:r=25:d=1' -c:v libx264 \
  -bsf:v h264_metadata=colour_primaries=1:transfer_characteristics=1:matrix_coefficients=1:video_full_range_flag=0 "$work/cam.mp4"
base=(node tools/hybrid.mjs --project "$work" --comp test --workers 2)
movie=("${base[@]}" --camera "$work/cam.mp4")
"${movie[@]}" --entry index.tsx --record "$work/art" --sync-frame --regions --deduplicate --out "$work/base.mp4" > "$work/base.json"
"${movie[@]}" --replay "$work/art" --out "$work/copy.mp4" >/dev/null
cmp "$work/base.mp4" "$work/copy.mp4"
"${movie[@]}" --entry index.tsx --deduplicate --out "$work/full.mp4" >/dev/null
cmp "$work/base.mp4" "$work/full.mp4"
"${base[@]}" --entry index.tsx --graphics-only --frames 8-12 --props '{"color":"lime"}' --record "$work/change" >/dev/null
"${movie[@]}" --replay "$work/art" --patch "$work/change" --out "$work/revised.mp4" >/dev/null
python3 - "$work" <<'PY'
import pathlib,sys,json,subprocess
root=pathlib.Path(sys.argv[1])
stats=json.loads((root/'base.json').read_text())
assert stats['syncFrame'] and stats['timings']['seekAndInspect']['count']==25
assert stats['cacheHits']>0 and stats['cropped']>=2 and stats['capturedPixels']<stats['fullPixels']/2
for name in ['base','revised']:
    rgb=subprocess.check_output(['ffmpeg','-v','error','-i',root/(name+'.mp4'),'-pix_fmt','rgb24','-f','rawvideo','-'])
    assert len(rgb)==328*192*3*25
    for frame in range(20):
        i=((frame*192+36)*328+(32 if frame<8 else 112))*3
        red,green,blue=rgb[i:i+3]
        assert (green>200 and red<60) if name=='revised' and 8<=frame<=12 else (red>200 and green<60)
next((root/'art').glob('*.png')).write_bytes(b'corrupt')
PY
if "${movie[@]}" --replay "$work/art" --out "$work/bad.mp4" >"$work/error" 2>&1; then exit 1; fi
grep -q 'Damaged overlay' "$work/error"
test ! -e "$work/bad.mp4"
echo 'Passed synchronous capture, delayed graphics, reuse, byte-identical replay, five-frame patch and damaged cache rejection.'
