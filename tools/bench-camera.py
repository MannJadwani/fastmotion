#!/usr/bin/env python3
"""Time full Remotion and Match exports, then rank only the ones that pass."""
import argparse
import json
import math
import os
from pathlib import Path
import statistics
import subprocess
import sys
import time

TOOLS = Path(__file__).resolve().parent
MODES = ("match", "stream", "preload", "match-fast", "stream-fast", "preload-fast")


def arguments():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project", type=Path, required=True)
    parser.add_argument("--entry", default="src/index.ts")
    parser.add_argument("--comp", required=True)
    parser.add_argument("--stream-camera", required=True, help="Path relative to public/")
    parser.add_argument("--out", type=Path, required=True, help="New folder for all movies, logs and results")
    parser.add_argument("--workers", type=int, nargs="+", default=[6], help="First value also sets reference workers")
    parser.add_argument("--methods", choices=MODES, nargs="+", default=MODES)
    parser.add_argument("--rounds", type=int, default=1)
    parser.add_argument("--cooldown", type=float, default=10, help="Seconds between commands")
    parser.add_argument("--crf", type=int, required=True)
    parser.add_argument("--color-space", choices=["bt601", "bt709"], required=True)
    parser.add_argument("--chrome", type=Path)
    parser.add_argument("--frames")
    parser.add_argument("--props")
    audio = parser.add_mutually_exclusive_group()
    audio.add_argument("--audio-from", type=Path)
    audio.add_argument("--muted", action="store_true")
    args = parser.parse_args()
    if not 0 <= args.crf <= 51 or not all(1 <= w <= 16 for w in args.workers):
        parser.error("Use CRF 0–51 and 1–16 workers")
    if args.rounds < 1 or not math.isfinite(args.cooldown) or args.cooldown < 0:
        parser.error("Use at least one round and a nonnegative cooldown")
    if len(set(args.workers)) != len(args.workers) or len(set(args.methods)) != len(args.methods):
        parser.error("Choose distinct worker counts and methods")
    if args.audio_from and args.frames:
        parser.error("--audio-from needs a full-length export")
    args.project = args.project.resolve(strict=True)
    (args.project / args.entry).resolve(strict=True)
    public = (args.project / "public").resolve(strict=True)
    camera = (public / args.stream_camera).resolve(strict=True)
    if not camera.is_relative_to(public) or not camera.is_file():
        parser.error("Choose a camera inside the project's public folder")
    args.out = args.out.resolve()
    if args.out.is_relative_to(public):
        parser.error("Choose an output folder outside public")
    if not (TOOLS.parent / "target/release/fm-camera").is_file():
        parser.error("Build fm-camera first with cargo build --release --locked --bin fm-camera")
    args.out.mkdir(parents=True, exist_ok=False)
    return args


def capture(args, method, workers, iteration):
    tag = f"{iteration}-{method}-{workers}"
    movie = args.out / f"{tag}.mp4"
    stats = args.out / f"{tag}.stats.json"
    cmd = ["node", TOOLS / "render.mjs", "--mode", "remotion" if method == "remotion" else "match",
           "--project", args.project, "--entry", args.entry, "--comp", args.comp, "--workers", str(workers),
           "--color-space", args.color_space, "--crf", str(args.crf), "--out", movie, "--report", stats]
    for name in ("chrome", "audio_from", "frames", "props"):
        value = getattr(args, name)
        if value is not None:
            cmd.extend(["--" + name.replace("_", "-"), value])
    if args.muted:
        cmd.append("--muted")
    if method.startswith(("stream", "preload")):
        cmd.extend(["--stream-camera", args.stream_camera])
    if method.startswith("preload"):
        cmd.append("--prefetch-camera")
    if method.endswith("-fast"):
        cmd.extend(["--x264-preset", "fast", "--single-ref"])
    print(f"Exporting {tag}", flush=True)
    log = args.out / f"{tag}.log"
    with log.open("xb") as output:
        start = time.perf_counter()
        proc = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
                              env={**os.environ, "REMOTION_TELEMETRY_DISABLED": "1", "npm_config_offline": "true"})
        elapsed = time.perf_counter() - start
    record = dict(method=method, workers=workers, round=iteration, wall_seconds=elapsed, log=log.name)
    if proc.returncode:
        if method == "remotion":
            raise RuntimeError(f"Reference export failed. See {log}")
        return dict(record, passed=False, error="Export failed")
    return dict(record, movie=movie.name, report=stats.name, bytes=movie.stat().st_size)


def check(directory, reference, candidate):
    path = directory / candidate["movie"]
    report = path.with_suffix(".check.json")
    proc = subprocess.run([sys.executable, TOOLS / "compare.py", directory / reference["movie"], path,
                           "--max-pts-ms", "0", "--output", report], stdout=subprocess.DEVNULL)
    if proc.returncode not in (0, 1):
        raise RuntimeError(f"Comparison failed to run for {path}")
    result = json.loads(report.read_text())
    candidate.update(passed=result["passed"], comparison=report.name, errors=result["errors"])


def rank(trials, rounds):
    ranking = []
    for method, workers in sorted({(t["method"], t["workers"]) for t in trials}):
        jobs = [t for t in trials if t["method"] == method and t["workers"] == workers]
        if len(jobs) != rounds or not all(t.get("passed", method == "remotion") for t in jobs):
            continue
        ranking.append(dict(method=method, workers=workers,
                            median_seconds=statistics.median(t["wall_seconds"] for t in jobs)))
    return sorted(ranking, key=lambda r: r["median_seconds"])


def main():
    args = arguments()
    variants = [(m, w) for w in args.workers for m in args.methods]
    reference = ("remotion", args.workers[0])
    trials = []
    for i in range(args.rounds):
        # Start the first round with the reference. Reverse the order on
        # alternate rounds to reduce bias from warm-up and thermal changes.
        order = [reference, *variants]
        batch = []
        for method, workers in (reversed(order) if i % 2 else order):
            if trials:
                time.sleep(args.cooldown)
            record = capture(args, method, workers, i + 1)
            batch.append(record)
            trials.append(record)
        stock = next(j for j in batch if j["method"] == "remotion")
        for job in batch:
            if job is not stock and "movie" in job:
                check(args.out, stock, job)
        summary = dict(rounds_completed=i + 1, crf=args.crf, color_space=args.color_space,
                       trials=trials, ranking=rank(trials, i + 1))
        (args.out / "results.json").write_text(json.dumps(summary, indent=2) + "\n")
        for row in summary["ranking"]:
            print(f"{row['median_seconds']:.3f}s  {row['method']} with {row['workers']} workers")
        for job in batch:
            if job.get("passed") is False:
                print("Excluded", job.get("comparison", job["log"]), file=sys.stderr)
    return int(any(job.get("passed") is False for job in trials))


if __name__ == "__main__":
    sys.exit(main())
