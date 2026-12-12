#!/bin/bash
# Build an unmodified comparison binary and two native Remotion bundles.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ -x .build/release/fastmotion ]] || ./build.sh
(cd .work/reference && swift build -j 5 -c release)
project=.work/reference/examples
if [[ ! -d "$project/node_modules/@remotion/bundler" ]]; then
    npm ci --prefix "$project" --ignore-scripts --no-audit --no-fund
fi
python3 tools/fixtures.py
if [[ ! -f .work/bundle/index.html ]]; then
    node tools/bundle.mjs "$project" src/index.ts .work/bundle
fi
if ! cmp -s fixtures/AudioCheck.tsx "$project/src/AudioCheck.tsx" || [[ ! -f .work/audio-bundle/index.html ]]; then
    cp fixtures/AudioCheck.tsx "$project/src/AudioCheck.tsx"
    if [[ -e .work/audio-bundle ]]; then
        mv .work/audio-bundle ".work/audio-bundle.previous-$$"
    fi
    node tools/bundle.mjs "$project" src/AudioCheck.tsx .work/audio-bundle
fi
