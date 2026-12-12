# FastMotion

Render a Remotion composition to MP4 on Apple silicon. Four JavaScriptCore workers evaluate React frames in parallel. A Rust queue hands those frames to Swift in order. Metal draws into NV12 video buffers that FFmpeg can pass directly to its x264 encoder.

FastMotion builds against [MetalReel](https://github.com/cahitatlas/metalreel/tree/30c376c2e1256a4059354684c1128a7e7d4596a7). The build verifies the archive, uses the native rendering components and applies a small encoder patch in the build directory. The upstream CLI stays intact for comparison. This repo has its own history.

## Build

The tested machine ran macOS 26.6 on an M4 Pro. Install Xcode with Swift 6, Rust with Cargo, Node 22 with npm, Python 3 and Homebrew FFmpeg with libx264. The build looks for FFmpeg under `/opt/homebrew/opt/ffmpeg`. Set `FFMPEG_PREFIX` to your installation directory if it lives elsewhere.

```sh
./build.sh
.build/release/fastmotion --help
```

## Render your own composition

Install your project's dependencies first. It needs `@remotion/bundler` matching the project's Remotion version. The example suite uses Remotion 4.0.539 and React 19.3.1. Only run projects you trust. Their JavaScript can read local assets and download remote resources.

```sh
node tools/bundle.mjs /path/to/project src/index.ts .work/my-bundle
.build/release/fastmotion --bundle .work/my-bundle --comp MyVideo --out out/video.mp4
```

The entry path is relative to the project. Pick a new bundle directory after editing the source. The bundle links to the project's public assets, so keep them in place. Reuse the bundle for different props or frame ranges.

```sh
.build/release/fastmotion --bundle .work/my-bundle --comp MyVideo \
  --props '{"title":"Demo"}' --frames 0-59 --workers 4 --bitrate 6M --out out/sample.mp4
```

Frames start at zero and both endpoints are included. The default encoder is `--codec x264` with the superfast preset and six encoder threads. It needs even frame dimensions. Use `--codec h264` or `--codec hevc` for Apple hardware encoding. At 1080p the default target is 6 Mb/s. Changing encoder can change file size, quality and CPU load.

## Run the same tests

```sh
./tools/prepare.sh
./tests/smoke.sh
python3 tools/benchmark.py x264 out/fastmotion.mp4
python3 tools/benchmark.py baseline out/metalreel.mp4
python3 tools/benchmark.py x264 out/repeat.mp4
python3 tools/compare.py out/metalreel.mp4 out/fastmotion.mp4 \
  --output out/results/longform.json --check-frames 0,14,15,149,150,499,500,899,900,4499,4500,8999
```

The setup builds the reference CLI, generates local synthetic media and bundles the examples. First use may download fonts. Each timing includes process startup, frame rendering, encoding and file close. Installation, bundling and the separate comparison are outside the timer. The comparison decodes every frame. The listed boundaries add individual scores to the JSON.

## What the result covers

The [five-minute LongForm composition](https://github.com/cahitatlas/metalreel/blob/30c376c2e1256a4059354684c1128a7e7d4596a7/examples/src/compositions/LongForm.tsx) has fades, chapter changes, captions, a progress bar and a looping video. Both engines use the same prebuilt bundle, warm font cache and synthetic moving test pattern in the video slot. Both produce 9,000 frames at 1920 × 1080, 30 fps, H.264 and a 6 Mb/s target. The [published 33.21 second result](https://github.com/cahitatlas/metalreel/blob/30c376c2e1256a4059354684c1128a7e7d4596a7/bench/results/results.json#L453-L465) used different hardware and media.

On the M4 Pro, FastMotion took 13.31 and 13.43 seconds. MetalReel took 38.20 seconds between those trials. The FastMotion average of **13.37 seconds** saved 65.0% of the elapsed time. Both FastMotion exports had the same SHA-256. Compared with MetalReel, mean frame similarity was 0.9981 SSIM and all timestamps matched. The files were 225.4 MB and 222.7 MB respectively.

LongForm is silent. A separate six-second composition has a moving block, a one-frame flash every second and a synthetic frequency sweep. The test checks that the audio stream exists and compares decoded samples and timestamps. See [the measured results](results/benchmark.json), [the frame comparison](results/longform.json) and [the audio comparison](results/audio-check.json).

## Limits

The native renderer supports a subset of browser behavior. MetalReel provides layout, text, media, audio mixing and a WebKit fallback for some elements. The checks compare against MetalReel in native mode. Browser rendering can differ. Each worker runs the project in a separate JavaScript environment. Use deterministic frame-based compositions. Try `--workers 1` for projects that depend on state shared between successive frames. Check custom fonts, remote assets, complex CSS and audio edits on your own footage.

The queue holds at most three waiting snapshots per worker. A single consumer owns layout, painting and the output timeline. Failed renders leave an existing output in place. Use distinct output names for concurrent runs.

## Credits

MetalReel and its bundled Yoga sources carry the [MetalReel](licenses/MetalReel.txt) and [Yoga](licenses/Yoga.txt) MIT notices. FastMotion uses the project's Remotion packages and dynamically links your local FFmpeg libraries. This repository contains source and small test reports. It does not distribute those dependencies or rendered media.
