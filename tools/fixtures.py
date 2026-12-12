#!/usr/bin/env python3
"""Make the local, synthetic video and audio used in our Remotion benchmarks."""

import argparse
import json
import subprocess
import tempfile
from pathlib import Path

DEFAULT_DIR = Path(__file__).resolve().parents[1] / ".work/reference/examples/public/media"

# Keep the marker in view even after LongForm crops the input to portrait.
VIDEO = [
    "-filter_complex_threads", "1",
    "-filter_complex",
    "testsrc2=size=1920x1080:rate=30[grid];"
    "color=c=white:size=86x86:rate=30,drawbox=x=4:y=4:w=78:h=78:c=black:t=8[marker];"
    "[grid][marker]overlay=x='917+310*sin(2*PI*n/500)':"
    "y='497+390*cos(4*PI*n/500)'[video]",
    "-map", "[video]", "-an", "-frames:v", "500",
    "-c:v", "libx264", "-threads:v", "3", "-preset", "veryfast",
    "-crf", "20", "-pix_fmt", "yuv420p",
]

# Linear chirp, 220 to 880 Hz. Non-repeating samples expose time shifts.
AUDIO = [
    "-filter_threads", "1", "-f", "lavfi",
    "-i", "aevalsrc=0.06*sin(2*PI*(220*t+55*t*t)):s=48000:d=6",
    "-af", "afade=t=in:d=0.01,afade=t=out:st=5.99:d=0.01",
    "-vn", "-ac", "1", "-c:a", "pcm_s16le", "-threads:a", "1",
]


def verify(path, expected):
    streams = json.loads(subprocess.check_output([
        "ffprobe", "-v", "error", "-threads", "2", "-count_frames",
        "-show_streams", "-of", "json", str(path),
    ]))["streams"]
    if len(streams) != 1 or any(streams[0].get(k) != v for k, v in expected.items()):
        raise ValueError(f"Unexpected media in {path}: {streams}")


def generate(directory, filename, args, expected):
    output = directory / filename
    if not output.exists():
        with tempfile.TemporaryDirectory(dir=directory) as work:
            tmp = Path(work) / filename
            subprocess.run(
                ["ffmpeg", "-nostdin", "-loglevel", "error", "-n", *args, str(tmp)],
                check=True,
            )
            verify(tmp, expected)
            tmp.rename(output)
    else:
        verify(output, expected)
    print(f"Verified {output}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--media-dir", type=Path, default=DEFAULT_DIR)
    directory = parser.parse_args().media_dir.resolve()
    directory.mkdir(parents=True, exist_ok=True)
    generate(directory, "talking-head.mp4", VIDEO, {
        "codec_name": "h264", "width": 1920, "height": 1080,
        "pix_fmt": "yuv420p", "avg_frame_rate": "30/1", "nb_read_frames": "500",
    })
    generate(directory, "tone.wav", AUDIO, {
        "codec_name": "pcm_s16le", "channels": 1, "sample_rate": "48000",
        "duration_ts": 288000,
    })


if __name__ == "__main__":
    main()
