#!/bin/bash
# Same bundle, clock and video settings for every run. Separate the compiler
# from the Metal + encoder changes and pause between exports.
set -euo pipefail
cd "$(dirname "$0")/.."
export FASTMOTION_CACHE=all FASTMOTION_X264=fast
dir=out/native/final
mkdir -p "$dir/results"
work=$(mktemp -d .work/native-bench-XXXXXXXX)
trap 'rm -rf "$work"' EXIT
node tools/bundle.mjs .work/reference/examples src/index.ts "$work/bundle"
render() {
    FASTMOTION_NATIVE=$2 FASTMOTION_METAL=$3 python3 tools/benchmark.py x264 "$dir/$1.mp4" --bundle "$work/bundle"
}
render fast-1 auto auto
sleep 5
render previous off off
sleep 5
render fast-2 auto auto
sleep 5
render compiler auto off
sleep 5
render fast-3 auto auto
python3 - "$dir" <<'PY'
import hashlib
import json
import sys
from pathlib import Path
from statistics import mean
directory = Path(sys.argv[1])
reports = directory / 'results'
runs = {}
for name in ['fast-1', 'previous', 'fast-2', 'compiler', 'fast-3']:
    data = json.loads((reports / (name+'.timing.json')).read_text())
    digest = hashlib.sha256()
    with (directory / (name+'.mp4')).open('rb') as stream:
        for block in iter(lambda: stream.read(1<<20), b''):
            digest.update(block)
    data['sha256'] = digest.hexdigest()
    if data['native_frames'] + data['react_frames'] != 9000:
        raise SystemExit('Missing frames in '+name)
    if (data['native_frames'], data['metal_frames']) != (
        0 if name == 'previous' else 8940, 8340 if name.startswith('fast-') else 0
    ):
        raise SystemExit('Unexpected frame counts in '+name)
    runs[name] = data
seconds = mean(data['seconds'] for name,data in runs.items() if name.startswith('fast-'))
result = {'runs': runs, 'mean_seconds':seconds, 'mean_fps':9000/seconds,
          'percent_saved':100*(1-seconds/runs['previous']['seconds'])}
(reports/'timings.json').write_text(json.dumps(result,indent=2)+'\n')
print(f'Mean for three exports: {seconds:.3f} s',flush=True)
if runs['previous']['sha256'] != runs['compiler']['sha256']:
    raise SystemExit('Compiler-only output differs from the React control')
PY
for clip in fast-1 fast-2 fast-3; do
    if [[ $clip != fast-1 ]] && cmp -s "$dir/fast-1.mp4" "$dir/$clip.mp4"; then
        echo "$clip matches fast-1 byte for byte"
        continue
    fi
    python3 tools/compare.py "$dir/previous.mp4" "$dir/$clip.mp4" --output "$dir/results/$clip.json" \
        --max-pts-ms 0 --check-frames 0,14,15,149,150,499,500,899,900,4499,4500,8999 \
        --min-ssim 0.999 --min-frame-ssim 0.995 --min-psnr 45
done
