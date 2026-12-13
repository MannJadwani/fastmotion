#!/usr/bin/env python3
"""Measure warm, fresh exports of the two upstream camera compositions."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
CASES = {"TalkingHead": "talking-head.mp4", "VerticalClip": "vertical.mp4"}
METHODS = ["remotion", "software", "videotoolbox"]


def digest(movie):
    # Hash the elementary stream, excluding MP4 author and muxer metadata.
    proc = subprocess.Popen(
        ["ffmpeg", "-v", "error", "-nostdin", "-i", movie, "-map", "0:v:0",
         "-c:v", "copy", "-f", "h264", "-"], stdout=subprocess.PIPE)
    with proc, proc.stdout:
        h = hashlib.sha256()
        for block in iter(lambda: proc.stdout.read(1024 * 1024), b""):
            h.update(block)
    if proc.returncode:
        raise RuntimeError(f"Could not read the H.264 stream in {movie}")
    return h.hexdigest()


def run(args, comp, method, iteration, reference):
    tag = f"{comp}-{method}-{iteration}"
    movie = args.out / (tag + ".mp4")
    stats = movie.with_suffix(".stats.json")
    if method == "remotion":
        cmd = ["npx", "remotion", "render", comp, movie, "--log=error",
               "--browser-executable=" + str(args.chrome)]
        if args.hardware_bps:
            cmd.extend([f"--concurrency={args.workers}", "--color-space=bt709",
                        "--hardware-acceleration=required", f"--video-bitrate={args.hardware_bps // 1000}K"])
    else:
        cmd = ["node", ROOT / "tools/hybrid.mjs", "--scene",
               "--project", args.project, "--entry", "src/index.ts", "--comp", comp,
               "--camera", args.project / "public/media" / CASES[comp],
               "--chrome", args.chrome, "--workers", str(args.workers),
               "--assume-bt709", "--decoder", method, "--out", movie, "--report", stats]
        if args.hardware_bps:
            cmd.extend(["--hardware-bps", str(args.hardware_bps)])
        if args.font_dir:
            cmd.extend(["--font-dir", args.font_dir])
    print(f"Exporting {tag}", flush=True)
    with movie.with_suffix(".log").open("xb") as log:
        start = time.perf_counter()
        subprocess.run(cmd, check=True, cwd=args.project, stdin=subprocess.DEVNULL,
                       stdout=log, stderr=subprocess.STDOUT,
                       env={**os.environ, "npm_config_offline": "true",
                            "REMOTION_TELEMETRY_DISABLED": "1"})
        elapsed = time.perf_counter() - start
    result = dict(composition=comp, method=method, round=iteration, movie=movie.name,
                  seconds=elapsed, bytes=movie.stat().st_size, h264_sha256=digest(movie))
    if method != "remotion":
        result["transport"] = json.loads(stats.read_text())["scene"]["transport"]
    if reference is not None:
        check = movie.with_suffix(".check.json")
        proc = subprocess.run([sys.executable, ROOT / "tools/compare.py",
                               args.out / reference["movie"], movie, "--max-pts-ms", "0",
                               "--output", check], stdout=subprocess.DEVNULL)
        if proc.returncode not in (0, 1):
            raise RuntimeError(f"Could not compare {movie}")
        report = json.loads(check.read_text())
        result.update(passed=report["passed"], comparison=check.name,
                      same_video=result["h264_sha256"] == reference["h264_sha256"])
    movie.with_suffix(".time.json").write_text(json.dumps(result, indent=2) + "\n")
    print(f"{elapsed:.3f} seconds", result.get("passed", "reference"), flush=True)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", type=Path, help="MetalReel examples directory with media and installed dependencies")
    parser.add_argument("chrome", type=Path)
    parser.add_argument("out", type=Path, help="A new directory for MP4s, timings and checks")
    parser.add_argument("--workers", type=int, default=6)
    parser.add_argument("--hardware-bps", type=int,
                        help="Compare Remotion and FastMotion with VideoToolbox and BT.709 at this bitrate")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--cooldown", type=float, default=8)
    parser.add_argument("--comp", choices=CASES)
    parser.add_argument("--font-dir", type=Path)
    args = parser.parse_args()
    if args.rounds < 1 or not 1 <= args.workers <= 12 or args.cooldown < 0:
        parser.error("Use at least one round, 1 to 12 workers and a nonnegative cooldown.")
    if args.hardware_bps is not None and (
        not 100_000 <= args.hardware_bps <= 300_000_000 or args.hardware_bps % 1000
    ):
        parser.error("Use a whole number of kilobits per second, from 100000 to 300000000 bits per second.")
    methods = ["remotion", "videotoolbox"] if args.hardware_bps else METHODS
    for key in ("project", "chrome", "font_dir"):
        if getattr(args, key):
            setattr(args, key, getattr(args, key).resolve(strict=True))
    comps = [args.comp] if args.comp else list(CASES)
    for comp in comps:
        (args.project / "public/media" / CASES[comp]).resolve(strict=True)
    (args.project / "node_modules/.bin/remotion").resolve(strict=True)
    (ROOT / "target/release/fm-camera").resolve(strict=True)
    args.out = args.out.resolve()
    args.out.mkdir(parents=True, exist_ok=False)
    refs = {}
    trials = []
    for iteration in range(args.rounds):
        # Give each variant an early, middle and late slot in successive rounds.
        for step in range(len(methods)):
            for comp in (comps if iteration % 2 == 0 else reversed(comps)):
                if trials:
                    time.sleep(args.cooldown)
                method = methods[(step + iteration) % len(methods)]
                result = run(args, comp, method, iteration + 1, refs.get(comp))
                refs.setdefault(comp, result)
                trials.append(result)
    medians = {}
    for comp in comps:
        medians[comp] = {}
        for method in methods:
            group = [t for t in trials if t["composition"] == comp and t["method"] == method]
            if all(t.get("passed", True) for t in group):
                medians[comp][method] = statistics.median(t["seconds"] for t in group)
    summary = {"median_seconds": medians, "trials": trials}
    if args.hardware_bps:
        summary.update(hardware_bps=args.hardware_bps, workers=args.workers, color_space="bt709")
    (args.out / "results.json").write_text(json.dumps(summary, indent=2) + "\n")
    print(json.dumps(medians, indent=2))
    return int(any(not t.get("passed", True) for t in trials))


if __name__ == "__main__":
    sys.exit(main())
