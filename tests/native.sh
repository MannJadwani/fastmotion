#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
project=.work/reference/examples
binary=.build/release/fastmotion
if [[ ! -x $binary || ! -d $project/node_modules/@remotion/bundler ]]; then
    echo 'Run ./build.sh and ./tools/prepare.sh first.' >&2
    exit 1
fi

# Resolve React and Remotion from the pinned example project. Use a private
# entry directory so we never overwrite a developer's own sample.
work=$(mktemp -d .work/native-test-XXXXXXXX)
entry=$(mktemp -d "$project/src/native-test-XXXXXXXX")
trap 'rm -rf "$work" "$entry"' EXIT
cp fixtures/NativeCheck.tsx "$entry/"
node tools/bundle.mjs "$project" "src/$(basename "$entry")/NativeCheck.tsx" "$work/bundle"
mkdir -p out/results
for comp in NativeCheck FallbackCheck; do
    for mode in off auto; do
        log="out/results/$comp-$mode.log"
        FASTMOTION_NATIVE=$mode FASTMOTION_METAL=off "$binary" --bundle "$work/bundle" \
            --comp "$comp" --workers 4 --out "out/$comp-$mode.mp4" 2>&1 | tee "$log"
        # A renderer that silently uses React for both runs could produce a
        # perfect visual comparison without exercising the native path.
        python3 - "$comp" "$mode" "$log" <<'PY'
import re
import sys
from pathlib import Path

comp, mode, log = sys.argv[1:]
counts = re.findall(r'Native frames: (\d+) \| React frames: (\d+)', Path(log).read_text())
if len(counts) != 1:
    raise SystemExit(f"Missing or ambiguous frame counters in {log}")
native, react = map(int, counts[0])
expect_native = comp == "NativeCheck" and mode == "auto"
if native + react != 120 or (native < 100 if expect_native else native != 0):
    raise SystemExit(f"Unexpected frame counts in {log}: {native} native and {react} React")
PY
    done
    python3 tools/compare.py "out/$comp-off.mp4" "out/$comp-auto.mp4" \
        --output "out/results/$comp.json" --max-pts-ms 0 \
        --check-frames 0,4,5,6,16,17,18,21,22,23,29,30,31,55,56,57,59,60,61,72,73,74,89,90,91,119 \
        --min-ssim 0.9999 --min-frame-ssim 0.998 --min-psnr 50
done

# Start inside an animation and cross both sequence boundaries. A bad binding
# first visible at 17 must resume JS at 18 with no dropped or duplicated frame.
export FASTMOTION_METAL=off FASTMOTION_NATIVE=auto
range_check() {
    "$binary" --bundle "$work/bundle" --comp NativeCheck --frames 12-59 \
        --out "$work/$1.mp4" >"out/results/$1.log" 2>&1
    grep -F "Native frames: $2 | React frames: $3" "out/results/$1.log"
}
range_check partial 44 4
python3 - "$work/bundle/fastmotion.json" <<'PY'
import json, sys
from pathlib import Path
file = Path(sys.argv[1])
manifest = json.loads(file.read_text())
plan = manifest['plans']['NativeCheck']
last = plan['tracks'][-1]
assert last['name'] == 'width'
plan['expressions'][last['expr']] = ['+', ['frame'], 99]
file.write_text(json.dumps(manifest))
PY
range_check resume 4 44
grep -F 'Using React for remaining frames after checking frame 17' out/results/resume.log
printf '\n// Rebuilt bundle\n' >>"$work/bundle/bundle.js"
range_check stale 0 48
cmp "$work/partial.mp4" "$work/stale.mp4"
cmp "$work/resume.mp4" "$work/stale.mp4"
echo 'Native tests passed'
