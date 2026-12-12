#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
binary=${FASTMOTION_BINARY:-.build/release/fastmotion}
modules="$PWD/.work/reference/examples/node_modules"
if [[ ! -x $binary || ! -d $modules/@remotion/bundler ]]; then
    echo 'Run ./build.sh and ./tools/prepare.sh first.' >&2
    exit 1
fi
work=$(mktemp -d .work/inline-test-XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir "$work/public" "$work/node_modules"
ln -s "$modules"/* "$work/node_modules/"
printf '{"private":true}\n' > "$work/package.json"
cat > "$work/index.tsx" <<'TSX'
import React from 'react';
import {AbsoluteFill, Composition, registerRoot, useCurrentFrame} from 'remotion';

const Inline = () => {
  const frame = useCurrentFrame();
  const phase = Math.floor(frame / 3);
  const block = {display: 'inline-block', width:56, background:'#ff00ff', color:'black'};
  const mark = {background: '#ffff00', color: 'black', padding: '2px 8px', borderRadius: 6};
  return <AbsoluteFill style={{background: '#000', color: 'white', fontFamily: 'Courier New'}}>
    <div style={{position:'absolute', left:64, top:18, width:136, fontSize:40, lineHeight:1.25}}>
      <span style={mark}>AA</span>{' '}<span style={mark}>BB</span>
    </div>
    <div style={{position:'absolute', left:160, top:18, width:62, fontFamily:'Times', fontSize:40, lineHeight:1.25}}>
      <span style={{...mark, margin:'0 -8px'}}>A</span>{' '}
      <span style={{...mark, margin:'0 -8px'}}>T</span>
    </div>
    <div style={{position:'absolute', left:300, top:18, fontSize:40, lineHeight:1.25}}>
      <span style={{...mark, margin:'0 -8px'}}>A<b>B</b></span>
    </div>
    <div style={{position:'absolute', left:400, top:18, fontSize:40, lineHeight:1.25}}>
      <span style={{...mark, background: frame < 10 ? '#ffff00' : 'transparent'}}>C</span>{' '}
      <span style={{...mark, background: frame < 10 ? 'transparent' : '#ffff00'}}>D</span>
    </div>
    <div style={{position:'absolute', top:130, left:18, width:128, textAlign:'center', fontSize:20, lineHeight:'42px'}}>
      <span style={block}>I</span>{'  '}<span style={block}>II</span>{' '}<span style={block}>III</span>
    </div>
    <div style={{position:'absolute', top:130, left:160, width:320, textAlign:'center'}}>
      {['One', 'Two', 'Three'].map((word, i) => <span key={word} style={{
        display:'inline-block', width:132, lineHeight:'50px', fontSize:24, color:'black',
        backgroundColor:'#00ffff', marginRight:i < 2 ? 12 : 0,
      }}>{word}</span>)}
    </div>
    <div style={{position:'absolute', top:130, left:510, width:80, fontSize:40, transform:'scale(1.02)'}}>
      <div style={{position:'absolute', inset:0, background:'#0000ff'}}/>
      <span style={{position:'relative'}}>HI</span>
    </div>
    <div style={{position:'absolute', top:246, left:60, fontSize:104, fontWeight:700,
      WebkitTextStroke: phase === 0 ? '8px #ff0000' : phase === 3 ? '0px' : '8px #00ff00',
      paintOrder: phase === 2 ? 'stroke fill' : 'normal',
    }}><span>HILL</span></div>
    {/* Advance the progress bar so identical-frame reuse cannot bypass texture caching. */}
    <div style={{position:'absolute', left:0, bottom:0, height:6, width:40*(frame+1), background:'white'}}/>
  </AbsoluteFill>;
};
const Root = () => <Composition id="Inline" component={Inline} width={640} height={400}
    durationInFrames={12} fps={25} />;
registerRoot(Root);
TSX
node tools/bundle.mjs "$work" index.tsx "$work/bundle"
for mode in plain cache metal; do
    cache=all
    metal=off
    if [[ $mode == plain ]]; then cache=off; fi
    if [[ $mode == metal ]]; then metal=auto; fi
    FASTMOTION_NATIVE=off FASTMOTION_CACHE=$cache FASTMOTION_METAL=$metal "$binary" --bundle "$work/bundle" \
        --comp Inline --workers 2 --out "$work/$mode.mp4" --bitrate 6M | tee "$work/$mode.log"
done
grep -Eq 'GPU hits: [1-9]' "$work/cache.log"
grep -Eq 'Direct Metal frames: [1-9]' "$work/metal.log"
python3 - "$work" <<'PY'
import subprocess
import sys
from pathlib import Path

for mode in ('plain', 'cache', 'metal'):
    data = subprocess.check_output(['ffmpeg', '-nostdin', '-v', 'error', '-i', Path(sys.argv[1]) / (mode + '.mp4'),
                                    '-pix_fmt', 'rgb24', '-f', 'rawvideo', '-'])
    size = 640 * 400 * 3
    assert len(data) == 12 * size
    for frame in range(12):
        pixels = data[frame * size:(frame + 1) * size]
        def sample(x, y):
            i = 3 * (640 * y + x)
            return tuple(v > 125 for v in pixels[i:i+3])
        def check(x, y, color):
            assert sample(x,y) == color, (mode, frame, x, y, sample(x,y), color)
        check(40 * frame + 20, 396, (1,1,1))
        check(40 * frame + 60, 396, (0,0,0))
        # The padding forces a break. Negative margins offset the second marker.
        for x, y in [(68,42), (68,92), (296,42), (350,42)]:
            check(x, y, (1,1,0))
        for x, y in [(58,42), (136,42), (288,42), (360,42)]:
            check(x, y, (0,0,0))
        # Times kerns the spaces next to A and T. Shaping across these padded
        # spans would squeeze 63.3 px of text into the first 62 px line.
        check(156, 92, (1,1,0))
        check(223, 42, (0,0,0))
        # The positioned letters must paint above the earlier absolute fill.
        check(584, 140, (0,0,1))
        ink = sum(sample(x, y) == (1,1,1) for x in range(510,570) for y in range(130,175))
        assert ink > 100, (mode,frame,ink)
        # The marker changes independently from the outline on frame 10.
        check(404, 42, (1,1,0) if frame < 10 else (0,0,0))
        check(468, 42, (0,0,0) if frame < 10 else (1,1,0))
        # Two boxes fit on the first line, one on the next. Center each line.
        for x, y in [(186,140), (330,140), (448,140), (260,190), (376,190)]:
            check(x, y, (0,1,1))
        for x, y in [(170,140), (314,140), (458,140), (248,190), (392,190)]:
            check(x, y, (0,0,0))
        # Collapsible spaces become gaps between words, never leading spaces.
        for x, y in [(24,138), (94,138), (58,182), (104,182)]:
            check(x, y, (1,0,1))
        for x, y in [(82,138), (46,182), (118,182)]:
            check(x, y, (0,0,0))
        # Reusing the same glyphs and bounds must still respect outline colour,
        # paint order and removal. Each state lasts long enough for a cache hit.
        area = pixels[240 * 640 * 3:]
        red = green = 0
        for r,g,b in zip(area[::3], area[1::3], area[2::3]):
            red += r > 160 and g < 90
            green += g > 160 and r < 90
        if frame < 3:
            assert red > 1500 and green < 100, (mode, frame, red, green)
        elif frame < 6:
            assert green > 1500 and red < 100, (mode, frame, red, green)
            over = green
        elif frame < 9:
            assert 700 < green < over * .8 and red < 100, (mode, frame, red, green)
        else:
            assert red < 100 and green < 100, (mode, frame, red, green)
print('Inline highlight, wrapping, outline and cache checks passed')
PY
