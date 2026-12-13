#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
rev=30c376c2e1256a4059354684c1128a7e7d4596a7
checksum=fc460cff9273bab7b30eae5b061d5448a4d2f2a5a01a5ba474488c3fd484637a
mkdir -p .work/engine
if [[ ! -f .work/metalreel.tar.gz ]]; then
    curl -fsSL "https://codeload.github.com/cahitatlas/metalreel/tar.gz/$rev" -o .work/archive.tmp
    mv .work/archive.tmp .work/metalreel.tar.gz
fi
echo "$checksum  .work/metalreel.tar.gz" | shasum -a 256 -c -
if [[ ! -f .work/reference/.revision ]] || [[ "$(cat .work/reference/.revision)" != "$rev" ]]; then
    mkdir -p .work/reference
    tar -xzf .work/metalreel.tar.gz -C .work/reference --strip-components=1
    (cd .work/reference/js && npm ci --ignore-scripts --no-audit --no-fund && node build.mjs)
    echo "$rev" > .work/reference/.revision
fi
# MetalReel exposes internal Swift types only. Compile its engine components
# alongside our driver, without importing its CLI, examples or repository.
for file in CSS Encoder JSRuntime Layout Painter Stability Text WebFallback; do
    cp ".work/reference/Sources/metalreel/$file.swift" .work/engine/
done
cp -R .work/reference/Sources/metalreel/Resources .work/engine/
patch -s -V none -F 0 .work/engine/Encoder.swift < tools/encoder.patch
patch -s -V none -F 0 .work/engine/Encoder.swift < tools/metal.patch
patch -s -V none -F 0 .work/engine/Layout.swift < tools/layout.patch
patch -s -V none -F 0 .work/engine/Painter.swift < tools/painter.patch
(cd .work/engine && patch -s -V none -F 0 -p0 < ../../tools/media.patch)
patch -s -V none -F 0 .work/engine/Layout.swift < tools/fit-layout.patch
patch -s -V none -F 0 .work/engine/Painter.swift < tools/fit-painter.patch
(cd .work/engine && patch -s -V none -F 0 -p0 < ../../tools/text-fidelity.patch)
(cd .work/engine && patch -s -V none -F 0 -p0 < ../../tools/surface.patch)
patch -s -V none -F 0 .work/engine/Painter.swift < tools/video-color.patch
(cd .work/engine && patch -s -V none -F 0 -p0 < ../../tools/effects.patch)
patch -s -V none -F 0 .work/engine/Painter.swift < tools/sprites.patch
patch -s -V none -F 0 .work/engine/Encoder.swift < tools/hold.patch
patch -s -V none -F 0 .work/engine/Encoder.swift < tools/jpeg.patch
patch -s -V none -F 0 .work/engine/Painter.swift < tools/video-timing.patch
cp Sources/*.swift .work/engine/
cargo build --locked --release
swift build -j 5 -c release
