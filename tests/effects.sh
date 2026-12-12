#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
binary=./.build/release/fastmotion
modules="$PWD/.work/reference/examples/node_modules"
work=$(mktemp -d .work/effects-XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir "$work/public"
ln -s "$modules" "$work/node_modules"
printf '{"private":true}\n' > "$work/package.json"
cp fixtures/EffectsCheck.tsx "$work/index.tsx"
ffmpeg -nostdin -v error -f lavfi -i 'color=0x2193ed:s=96x64' -frames:v 1 "$work/public/tile.png"
node tools/bundle.mjs "$work" index.tsx "$work/bundle"
for codec in x264 h264; do
    "$binary" --bundle "$work/bundle" --comp Effects --out "$work/$codec.mp4" --bitrate 4M --codec "$codec" >"$work/$codec.log" 2>&1 || { cat "$work/$codec.log"; exit 1; }
    cat "$work/$codec.log"
    grep -q 'Held frames: 37$' "$work/$codec.log"
    grep -q 'Metal vectors: 3 .*Filter groups: 6 ' "$work/$codec.log"
    grep -q 'WebKit loads: 1 | Snapshots: 2 | Reused: 1 | Failures: 0' "$work/$codec.log"
    python3 - "$work/$codec.mp4" <<'PY'
import sys,subprocess
pixels = subprocess.check_output(['ffmpeg','-nostdin','-v','error','-i',sys.argv[1],
    '-f','rawvideo','-pix_fmt','rgb24','-'])
stride = 320 * 192 * 3
assert len(pixels) == stride * 40
def sample(f,x,y):
    i = f * stride + (320*y+x)*3
    return tuple(pixels[i:i+3])
def test(f,x,y,expected,delta=22):
    got = sample(f,x,y)
    assert max(abs(a-b) for a,b in zip(got,expected)) <= delta, (f,x,y,expected,got)
white=(238,238,238)
red=(229,37,36)
for f in range(40):
    on=16 <= f < 32
    test(f,40,30, (224,255,255) if on else (33,147,237))
    test(f,124,26,(255,255,255))
    test(f,188,26,(0,0,0))
    test(f,240,30,white if on else red)
    test(f,298,30,red if on else white)
    test(f,100,136,white)
    test(f,100,102,(20,36,202))
    test(f,54,96,white)
    test(f,232,108,red if on else (35,102,236))
    test(f,294,156,white)
def shift(a,b):
    return sum(abs(sample(a,x,y)[0]-sample(b,x,y)[0])
        for y in range(8,56) for x in range(143,166)) / (48*23)
assert shift(0,16) > 12, 'Changing the turbulence seed had no effect'
assert shift(0,32) < 6, 'Returning to the first seed produced a different shape'
print('Filter branches, changed seeds, held frames, clipping, shadows and WebKit reuse passed.')
PY
done

"$binary" --bundle "$work/bundle" --comp Tiles --out "$work/tiles.mp4" --bitrate 4M >"$work/tiles.log" 2>&1
grep -q 'Filter groups: 1 ' "$work/tiles.log"
python3 - "$work/tiles.mp4" <<'PY'
import sys,subprocess
pixels = subprocess.check_output(['ffmpeg','-nostdin','-v','error','-i',sys.argv[1],
    '-f','rawvideo','-pix_fmt','rgb24','-'])
for f in range(8):
    for x,y,rgb in [(118,44,(255,203,0)), (245,149,(229,37,36)), (180,16,(32,32,32))]:
        offset = ((192*f + y)*320 + x)*3
        got = tuple(pixels[offset:offset+3])
        assert len(got) == 3 and max(abs(a-b) for a,b in zip(got,rgb)) < 20,(f,x,y,got)
print('Rotated children extend above and below the filter group.')
PY
