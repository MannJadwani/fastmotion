#!/bin/bash
# Run one job at a time. The pauses are outside the render timers.
set -euo pipefail
export FASTMOTION_NATIVE=off FASTMOTION_METAL=off
cd "$(dirname "$0")/.."
dir=out/incremental
mkdir -p "$dir/results"
run() {
    FASTMOTION_CACHE=$2 FASTMOTION_X264=$3 python3 tools/benchmark.py x264 "$dir/$1.mp4"
}
run fast-1 all fast
sleep 5
run original off classic
sleep 5
run fast-2 all fast
sleep 5
run caches-only all classic
sleep 5
run fast-3 all fast
python3 - <<'PY'
import hashlib
import json
from pathlib import Path
from statistics import mean
base = Path("out/incremental")
logs = base / "results"
names = ["fast-1", "original", "fast-2", "caches-only", "fast-3"]
trials = {n: json.loads((logs / f"{n}.timing.json").read_text()) for n in names}
fast = [r for name, r in trials.items() if name.startswith("fast-")]
if any(not r["incremental_layouts"] or not r["gpu_hits"] for r in fast):
    raise SystemExit("Missing cache hits")
if trials["original"]["incremental_layouts"] or trials["original"]["gpu_hits"]:
    raise SystemExit("Expected both caches to be disabled for the original settings")
def sha(name):
    h = hashlib.sha256()
    with (base / f"{name}.mp4").open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()
avg = mean(r["seconds"] for r in fast)
report = {"trials": trials, "mean_seconds": avg,
          "time_saved_percent": 100 * (1 - avg / trials["original"]["seconds"]),
          "sha256": {n:sha(n) for n in names}}
(logs / "timings.json").write_text(json.dumps(report,indent=2) + "\n")
print(f"Three default renders averaged {avg:.3f} s")
PY
for name in fast-1 fast-2 fast-3; do
    if [[ $name != fast-1 ]] && cmp -s "$dir/fast-1.mp4" "$dir/$name.mp4"; then
        echo "The $name export is byte identical to fast-1."
        continue
    fi
    python3 tools/compare.py "$dir/original.mp4" "$dir/$name.mp4" \
        --output "$dir/results/$name.json" --max-pts-ms 0 \
        --check-frames 0,14,15,149,150,499,500,899,900,4499,4500,8999 > /dev/null
done
echo 'Full video comparison passed.'
