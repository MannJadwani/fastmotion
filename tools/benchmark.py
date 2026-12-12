#!/usr/bin/env python3
"""Time whole render processes, including startup and finalizing the MP4."""
import argparse
import json
import os
import re
import subprocess
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT / ".work"


def render(engine, bundle, comp, output, workers):
    binary = (WORK / "reference/.build/release/metalreel" if engine == "baseline"
              else ROOT / ".build/release/fastmotion")
    command = [str(binary)]
    if engine == "baseline":
        command += ["render"]
    else:
        command += ["--workers", str(workers), "--codec", engine]
    command += ["--bundle", str(bundle), "--comp", comp, "--out", str(output)]
    logs = output.parent / "results"
    logs.mkdir(parents=True, exist_ok=True)
    log = logs / (output.stem + ".log")
    with log.open("wb") as stream:
        start = time.perf_counter()
        subprocess.run(command, stdout=stream, stderr=subprocess.STDOUT, check=True)
        seconds = time.perf_counter() - start
    (logs / (output.stem + ".seconds")).write_text(f"{seconds}\n")
    info = json.loads(subprocess.check_output([
        "ffprobe", "-v", "error", "-show_streams", "-of", "json", str(output)
    ]))["streams"]
    video = next(s for s in info if s["codec_type"] == "video")
    expected = (9000, 1920, 1080, 300) if comp == "LongForm" else (180, 640, 360, 6)
    if (int(video["nb_frames"]), video["width"], video["height"], float(video["duration"])) != expected:
        raise ValueError(f"Unexpected video in {output}")
    if comp == "AudioCheck" and not any(s["codec_type"] == "audio" for s in info):
        raise ValueError("Missing audio")
    result = {"engine": engine, "workers": 1 if engine == "baseline" else workers,
              "composition": comp, "seconds": seconds, "frames": expected[0],
              "frames_per_second": expected[0] / seconds, "bytes": output.stat().st_size,
              "video_bps": int(video["bit_rate"])}
    if engine != "baseline":
        result["cache"] = os.getenv("FASTMOTION_CACHE", "all")
        if engine == "x264":
            result["x264"] = os.getenv("FASTMOTION_X264", "fast")
        result["native"] = os.getenv("FASTMOTION_NATIVE", "auto")
        result["metal"] = os.getenv("FASTMOTION_METAL", "auto")
        report = log.read_text()
        for name, pattern, parser in [
            ("native_frames", r"Native frames: ([0-9]+)", int),
            ("react_frames", r"React frames: ([0-9]+)", int),
            ("metal_frames", r"Direct Metal frames: ([0-9]+)", int),
            ("held_frames", r"Held frames: ([0-9]+)", int),
            ("vector_layers", r"Metal vectors: ([0-9]+)", int),
            ("filter_groups", r"Filter groups: ([0-9]+)", int),
            ("webkit_loads", r"WebKit loads: ([0-9]+)", int),
            ("webkit_snapshots", r"Snapshots: ([0-9]+)", int),
            ("static_textures", r"Static textures built: ([0-9]+)", int),
            ("layout_seconds", r"Layout ([0-9.]+) s", float),
            ("incremental_layouts", r"Incremental layouts: ([0-9]+)", int),
            ("rebuilds", r"Rebuilds: ([0-9]+)", int),
            ("reused_boxes", r"Reused boxes: ([0-9]+)", int),
            ("gpu_hits", r"GPU hits: ([0-9]+)", int),
            ("gpu_cache_bytes_at_finish", r"Bytes: ([0-9]+)", int),
        ]:
            match = re.search(pattern, report)
            if match:
                result[name] = parser(match[1])
    (logs / (output.stem + ".timing.json")).write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", choices=["baseline", "x264", "h264"])
    parser.add_argument("output", type=Path)
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--audio", action="store_true")
    parser.add_argument("--bundle", type=Path)
    args = parser.parse_args()
    bundle = args.bundle or WORK / ("audio-bundle" if args.audio else "bundle")
    render(args.engine, bundle.absolute(), "AudioCheck" if args.audio else "LongForm",
           args.output.absolute(), args.workers)
