#!/bin/bash
set -euo pipefail
export FASTMOTION_NATIVE=off FASTMOTION_METAL=off
cd "$(dirname "$0")/.."
project=.work/reference/examples
binary=.build/release/fastmotion
if [[ ! -x $binary || ! -d $project/node_modules/@remotion/bundler || ! -s $project/public/media/talking-head.mp4 ]]; then
    echo 'Run ./build.sh and ./tools/prepare.sh first.' >&2
    exit 1
fi
work=$(mktemp -d .work/cache-test-XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir -p out/results
cp fixtures/CacheCheck.tsx "$project/src/CacheCheck.tsx"
node tools/bundle.mjs "$project" src/CacheCheck.tsx "$work/bundle"
for mode in off layout all; do
    FASTMOTION_CACHE=$mode "$binary" --bundle "$work/bundle" --comp CacheCheck --workers 4 \
        --out "out/cache-$mode.mp4" 2>&1 | tee "out/results/cache-$mode.log"
done
# Layout reuse must introduce no pixel changes. GPU persistence can change
# rounding, so compare it separately with the frame thresholds below.
python3 tools/compare.py out/cache-off.mp4 out/cache-layout.mp4 --output out/results/cache-layout.json \
    --max-pts-ms 0 --min-ssim 1 --min-frame-ssim 1 --min-psnr 100
# Fail if a stale binary ignores the switch or this fixture stops hitting a cache.
for counter in 'Incremental layouts' 'GPU hits'; do
    grep -Eq "$counter: 0([^0-9]|$)" out/results/cache-off.log || {
        echo "Expected zero $counter with caching disabled" >&2
        exit 1
    }
    grep -Eq "$counter: [1-9]" out/results/cache-all.log || {
        echo "Expected a positive count for $counter with caching enabled" >&2
        exit 1
    }
done
python3 tools/compare.py out/cache-off.mp4 out/cache-all.mp4 --output out/results/cache.json \
    --check-frames 0,1,15,16,22,23,24,41,42,45,46,47,48,52,53,54,55,56,59,60,62,63,68,69,71,72,74,83,84,87,88,91,92,95,96,110,111,112,119 \
    --max-pts-ms 0 --min-ssim 0.999 --min-frame-ssim 0.995 --min-psnr 42
