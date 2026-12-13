#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
jpeg=${JPEG_PREFIX:-/opt/homebrew/opt/jpeg-turbo}
png=${PNG_PREFIX:-/opt/homebrew/opt/libpng}
mkdir -p .build
work=$(mktemp -d .build/hybrid.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
clang -O3 -DFM_TURBOJPEG -ISources/CMovie/include -I"$jpeg/include" -c Sources/CMovie/jpeg.c -o "$work/jpeg.o"
clang -O3 -ISources/CMovie/include -I"$png/include" -c Hybrid/png.c -o "$work/png.o"
swiftc -swift-version 5 -O -whole-module-optimization -Xcc -ISources/CMovie/include \
    -import-objc-header Hybrid/bridge.h Sources/VideoColor.swift Hybrid/MoviePool.swift Hybrid/SampleQueue.swift Hybrid/GraphicsPool.swift Hybrid/main.swift \
    "$work/jpeg.o" "$work/png.o" -L"$jpeg/lib" -lturbojpeg -L"$png/lib" -lpng -lz -o "$work/hybrid"
mv "$work/hybrid" .build/hybrid
