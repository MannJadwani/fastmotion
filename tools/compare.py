#!/usr/bin/env python3
"""Check two MP4 exports frame by frame using only Python, FFmpeg and ffprobe.

Exit 0 for parity, 1 for a measured mismatch, 2 for an invalid input or tool
failure. Frame numbers are zero-based. --check-frames adds individual results
for selected boundaries without excluding any other frames.
"""
import argparse
import json
import math
import re
import subprocess
import sys
import tempfile
from itertools import zip_longest
from pathlib import Path


def probe(path):
    fields = ("codec_type,codec_name,width,height,pix_fmt,start_time,duration,"
              "color_range,color_space,color_transfer,color_primaries,"
              "avg_frame_rate,nb_read_packets,sample_rate,channels,channel_layout")
    data = subprocess.check_output([
        "ffprobe", "-v", "error", "-count_packets", "-show_entries",
        f"stream={fields}", "-of", "json", str(path)
    ])
    streams = json.loads(data)["streams"]
    video = [s for s in streams if s["codec_type"] == "video"]
    if len(video) != 1:
        raise ValueError(f"{path} must contain one video stream")
    v = video[0]
    # These are encoded packets. Separately verify that FFmpeg actually
    # decoded and compared the same number of frames.
    v["frames"] = int(v.pop("nb_read_packets"))
    audio = [s for s in streams if s["codec_type"] == "audio"]
    return {"file": path.name, "video": v, "audio": audio}


def ffmpeg(paths, work, graph, log=None):
    cmd = ["ffmpeg", "-nostdin", "-nostats", "-hide_banner", "-xerror",
           "-loglevel", "info" if log else "error", "-filter_complex_threads", "4",
           "-copyts"]
    for path in paths:
        cmd.extend(["-threads", "4", "-i", str(path)])
    cmd.extend(["-filter_complex", graph, "-map", "[out]", "-f", "null", "-"])
    subprocess.run(cmd, cwd=work, stderr=log, check=True)


def db(value):
    # JSON has no representation for positive or negative infinity.
    return round(value, 4) if math.isfinite(value) else str(value)


def pictures(paths, work, count, args, errors):
    # Preserve original presentation times at microsecond precision. Assign
    # matching ordinal timestamps only AFTER logging, so a dropped frame
    # cannot cause FFmpeg to duplicate a neighbour to conceal the mismatch.
    graph = "".join(
        f"[{i}:v:0]settb=AVTB,metadata=mode=add:key=check:value=1,"
        f"metadata=mode=print:key=check:file=pts{i},setpts=N*1000000[v{i}];"
        for i in range(2)
    )
    graph += ("[v0]split=2[r1][r2];"
              "[v1][r1]ssim=stats_file=ssim:shortest=1[measured];"
              "[measured][r2]psnr=stats_file=psnr:shortest=1[out]")
    ffmpeg(paths, work, graph)

    def times(i):
        with (work / f"pts{i}").open() as stream:
            for line in stream:
                if line.startswith("frame:"):
                    pts = re.search(r"pts:\s*(-?\d+)", line)
                    if not pts:
                        raise ValueError("Missing presentation timestamp")
                    yield int(pts[1])

    n = max_drift = 0
    prev = None
    worst = lowest = None
    total_ssim = relative_mse = 0.0
    boundaries = {}
    with (work / "ssim").open() as ssim, (work / "psnr").open() as psnr:
        for i, row in enumerate(zip_longest(times(0), times(1), ssim, psnr)):
            if None in row:
                errors.append(f"Decoded frame count differs at frame {i}")
                break
            a, b, s, p = row
            if prev and (a <= prev[0] or b <= prev[1]) and "Nonincreasing video PTS" not in errors:
                errors.append("Nonincreasing video PTS")
            prev = a, b
            max_drift = max(max_drift, abs(a - b))
            score = float(re.search(r"All:(\S+)", s)[1])
            quality = float(re.search(r"psnr_avg:(\S+)", p)[1])
            if not math.isfinite(score) or math.isnan(quality):
                raise ValueError(f"Invalid FFmpeg metrics at frame {i}")
            total_ssim += score
            relative_mse += 10 ** (-quality / 10)
            sample = {"frame": i, "ssim": score, "psnr_db": db(quality),
                      "reference_pts_us": a, "candidate_pts_us": b}
            if worst is None or score < worst["ssim"]:
                worst = sample
            if lowest is None or quality < float(lowest["psnr_db"]):
                lowest = sample
            if i in args.check_frames:
                boundaries[i] = sample
            n += 1
    if n != count:
        errors.append(f"Compared {n} frames, expected {count}")
    if n == 0:
        raise ValueError("No decoded frames to compare")
    if max_drift > args.max_pts_ms * 1000:
        errors.append(f"Maximum video PTS drift is {max_drift} µs")
    mean = total_ssim / n
    aggregate = -10 * math.log10(relative_mse / n) if relative_mse else math.inf
    if mean < args.min_ssim:
        errors.append(f"Mean SSIM {mean:.6f} is below {args.min_ssim}")
    if worst["ssim"] < args.min_frame_ssim:
        errors.append(f"Frame {worst['frame']} has SSIM {worst['ssim']}")
    if aggregate < args.min_psnr:
        errors.append(f"PSNR {aggregate:.3f} dB is below {args.min_psnr} dB")
    return {"frames_compared": n, "max_pts_drift_us": max_drift,
            "mean_ssim": round(mean, 8), "psnr_db": db(aggregate),
            "worst_ssim": worst, "worst_psnr": lowest,
            "check_frames": list(boundaries.values())}


def audio(paths, work, index, rate, args, errors):
    # Float PCM subtraction preserves the channels and detects sample shifts,
    # including those that leave the duration and stream headers unchanged.
    graph = (
        f"[0:a:{index}]aformat=sample_fmts=fltp,asettb=1/{rate},ashowinfo@reference[a];"
        f"[1:a:{index}]aformat=sample_fmts=fltp,asettb=1/{rate},ashowinfo@candidate,volume=-1[b];"
        "[a][b]amix=inputs=2:normalize=0:duration=longest,"
        "astats=measure_perchannel=none:measure_overall=Peak_level+RMS_level[out]"
    )
    tracks = {k: {"samples": 0, "max_gap_samples": 0} for k in ("reference", "candidate")}
    levels = {}
    with (work / "audio.log").open("w+") as log:
        ffmpeg(paths, work, graph, log)
        log.seek(0)
        for line in log:
            block = re.search(r"ashowinfo@(reference|candidate).*?pts:(-?\d+).*?nb_samples:(\d+)", line)
            if block:
                track = tracks[block[1]]
                pts = int(block[2])
                start = track.setdefault("first_pts_samples", pts)
                gap = abs(pts - start - track["samples"])
                track["max_gap_samples"] = max(track["max_gap_samples"], gap)
                track["samples"] += int(block[3])
            level = re.search(r"(Peak|RMS) level dB: (\S+)", line)
            if level:
                levels[level[1]] = float(level[2])
    a, b = tracks.values()
    if not a["samples"] or not b["samples"] or len(levels) != 2:
        raise ValueError("Missing audio timing or signal statistics")
    if a["samples"] != b["samples"] or a["first_pts_samples"] != b["first_pts_samples"]:
        errors.append(f"Audio {index} sample count or start time differs")
    if a["max_gap_samples"] or b["max_gap_samples"]:
        errors.append(f"Audio {index} timestamps are discontinuous")
    if not (levels["RMS"] <= args.max_audio_rms_db and levels["Peak"] <= args.max_audio_peak_db):
        errors.append(f"Audio {index} differs at sample level")
    return {"stream": index, **tracks, "difference_rms_dbfs": db(levels["RMS"]),
            "difference_peak_dbfs": db(levels["Peak"])}


def compare(args, work):
    paths = [args.reference.resolve(), args.candidate.resolve()]
    a, b = map(probe, paths)
    errors = []
    report = {
        "reference": a,
        "candidate": b,
        "thresholds": {name: value for name, value in vars(args).items()
                       if name.startswith(("min_", "max_"))},
        "errors": errors,
        "audio": [],
    }
    va, vb = a["video"], b["video"]
    for key in ("frames", "width", "height"):
        if va[key] != vb[key]:
            field = "frame count" if key == "frames" else key
            errors.append(f"Video {field} differs ({va[key]} vs {vb[key]})")
    if any(i < 0 or i >= va["frames"] for i in args.check_frames):
        raise ValueError("A requested check frame falls outside the reference")
    if not errors:
        report["video"] = pictures(paths, work, va["frames"], args, errors)
    for key in ("color_range", "color_space", "color_transfer", "color_primaries"):
        if va.get(key) != vb.get(key):
            errors.append(f"Video {key} metadata differs")
    if len(a["audio"]) != len(b["audio"]):
        errors.append("Audio stream count differs")
    for i, (sa, sb) in enumerate(zip(a["audio"], b["audio"])):
        if any(sa.get(k) != sb.get(k) for k in ("sample_rate", "channels", "channel_layout")):
            errors.append(f"Audio {i} rate or channel layout differs")
            continue
        report["audio"].append(audio(paths, work, i, int(sa["sample_rate"]), args, errors))
    for sa, sb in zip([va] + a["audio"], [vb] + b["audio"]):
        if abs(float(sa["duration"]) - float(sb["duration"])) * 1000 > args.max_pts_ms:
            errors.append(f"{sa['codec_type']} duration differs")
    report["passed"] = not errors
    return report


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("reference", type=Path)
    cli.add_argument("candidate", type=Path)
    cli.add_argument("--output", type=Path)
    cli.add_argument("--check-frames", type=lambda s: set(map(int, s.split(","))), default=set())
    cli.add_argument("--max-pts-ms", type=float, default=0.5)
    cli.add_argument("--min-ssim", type=float, default=0.995)
    cli.add_argument("--min-frame-ssim", type=float, default=0.97)
    cli.add_argument("--min-psnr", type=float, default=35.0)
    cli.add_argument("--max-audio-rms-db", type=float, default=-60)
    cli.add_argument("--max-audio-peak-db", type=float, default=-35)
    args = cli.parse_args()
    if not all(math.isfinite(v) for v in vars(args).values() if isinstance(v, float)):
        cli.error("Thresholds must be finite numbers")
    if args.max_pts_ms < 0:
        cli.error("Timestamp tolerance cannot be negative")
    try:
        if args.output:
            if args.output.resolve() in (args.reference.resolve(), args.candidate.resolve()):
                cli.error("Output would overwrite an input")
            args.output.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=args.output.parent if args.output else None) as tmp:
            report = compare(args, Path(tmp))
        data = json.dumps(report, indent=2, allow_nan=False)
        if args.output:
            args.output.write_text(data + "\n")
        print(data)
        return 0 if report["passed"] else 1
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as exc:
        print(f"Render comparison failed: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
