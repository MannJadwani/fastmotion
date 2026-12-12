# FastMotion

Render a Remotion composition to MP4 on Apple silicon. **Match** speeds up final exports in your project's Chromium renderer. **Native** draws previews with Metal and uses Rust to evaluate supported animations between React renders.

FastMotion builds against [MetalReel](https://github.com/cahitatlas/metalreel/tree/30c376c2e1256a4059354684c1128a7e7d4596a7). The build verifies the archive, uses the native rendering components and patches layout, painting and encoding in the build directory. The upstream CLI stays intact for comparison. This repo has its own history.

## How fast are repeat exports?

Across three 1080 × 1920 reels on an Apple M4 Pro, [Hybrid](Hybrid/README.md) took **25.68 seconds to export again with saved graphics**. The original Remotion exports took 69.30 seconds and Match took 52.93 seconds. The first Hybrid export included saving graphics and took 55.62 seconds. Match was faster overall for a single export.

These are single runs using the same three edits and earlier baseline measurements. Hybrid used prepared copies with separate footage and transparent graphics. Each repeat decoded the footage and encoded a new movie. The repeats matched the first Hybrid exports byte for byte. Against Remotion, all 3,070 frames had matching timestamps, each reel averaged at least 0.995 SSIM and decoded audio matched exactly. Timings exclude the quality checks.

## How fast are recorded camera edits?

Two talking-head edits took **32.52 seconds with FastCut**, down from **91.65 seconds with the original FFmpeg script**. That’s **2.82× as fast**, or 64.5% less export time.

- The 34.6-second edit used 16 takes from one recording. Export time fell from 32.19 to 11.39 seconds.
- The 61.9-second edit used 25 takes from two recordings. Export time fell from 59.46 to 21.12 seconds.

**Most of the gain came from x264 settings.** The original script used medium, CRF 16 and four threads. FastCut used fast, CRF 16 and twelve threads. Changing just those settings in the original script took 11.50 seconds on the shorter edit and produced the same MP4 as FastCut, byte for byte. The 0.11-second difference is too small to draw a conclusion from one run.

We timed one full export per edit and configuration on an M4 Pro at 1080 × 1920 and 60 fps. Both workflows used the same cuts and 10 ms audio fades. The times include audio and muxing. We ran [quality checks](tools/compare.py) separately against the archived exports. Both original renders reproduced those files byte for byte.

All **5,792 frames** passed. Frame-weighted mean SSIM was **0.99525** (99.53% on a scale where 1 means identical). The lowest frame scored 0.99341. Our minimums were 0.995 overall, 0.970 per frame and 35 dB PSNR. Every frame timestamp and decoded audio sample matched. Combined file size grew 2.4%.

These timings cover straight cuts. We checked pans, zooms, picture-in-picture and crossfades separately with [synthetic Metal tests](tests/recorded-metal.sh). For your own footage, see [how to run FastCut](#cut-recorded-footage).

## How fast is it on Instagram reels?

On an Apple M4 Pro, three full reels took **69.43 seconds with Remotion** and **58.14 seconds with FastMotion Match**. Match cut total export time by **16.3%**.

- The 37-second reel took 19.76 seconds in Remotion and 16.56 seconds in Match.
- The 48.2-second reel took 27.08 seconds in Remotion and 22.61 seconds in Match.
- The 37.6-second reel took 22.59 seconds in Remotion and 18.97 seconds in Match.

We checked all **3,070 frames** against fresh Remotion exports on the same Mac. All three Match exports passed the [comparison](tools/compare.py). The least similar frame scored 0.9855 SSIM, above the 0.970 threshold. Every frame timestamp and copied audio sample matched. When we compared both renderers with the archived originals, neither passed the picture checks.

Both modes used Remotion 4.0.532, six workers and Metal at 1080 × 1920 and 25 fps. We used H.264 and BT.601, with CRF 16 for the first reel and 14 for the other two. Match streamed video on all three reels and reused 114 screenshots on the first with `--deduplicate`.

We timed one run per reel in each mode with a warm cache. The timer included startup, bundling, rendering, encoding and copying the original audio. We checked the files afterward.

**Native previews took 14.63 seconds total** with four workers and Metal. We compared each preview with a separate Remotion export at the same target bitrate. All three fell below the required average similarity of 0.995 SSIM, so use Match for final exports.

## Build

The tested machine ran macOS 26.6 on an M4 Pro. Install Xcode with Swift 6, Rust with Cargo, Node 22 with npm, Python 3 and Homebrew FFmpeg with libx264. The build looks for FFmpeg under `/opt/homebrew/opt/ffmpeg`. Set `FFMPEG_PREFIX` to your installation directory if it lives elsewhere.

```sh
./build.sh
.build/release/fastmotion --help
```

## Cut recorded footage

Use FastCut for a list of talking-head takes without graphics. Rust groups nearby takes into at most 16 video decode windows and keeps audio trims on the original clock. FFmpeg performs the cuts, audio fades, encoding and muxing. For a project already using FFmpeg, try `-c:v libx264 -preset fast -crf 16 -threads 12` first. The encoder can account for most of the speedup.

Save an edit like this as `edit.json` next to the recordings. Times are milliseconds. Each clip includes its start and ends just before its end time. A fade applies to each end of each audio clip and defaults to 10 ms.

```json
{
  "fps": 60,
  "fade_ms": 10,
  "clips": [
    {"source": "take.mp4", "start_ms": 1200, "end_ms": 4100},
    {"source": "take.mp4", "start_ms": 8440, "end_ms": 10360}
  ]
}
```

```sh
cargo build --release --locked --bin fastcut
target/release/fastcut edit.json out/cut.mp4 fast
python3 tools/compare.py reference.mp4 out/cut.mp4 --max-pts-ms 0 --output out/cut-check.json
bash tests/fastcut.sh
```

Use the first audio and video tracks of local, unrotated, constant-rate, 8-bit limited-range BT.709 4:2:0 recordings starting at zero. Match dimensions, pixel aspect ratio, audio layout, sample rate and whole-number fps across sources. Use up to 256 clips and 16 files. Choose a new MP4 path for each export. The JSON report on stdout includes elapsed seconds, frames, file size and whether the video packets were copied.

- `balanced` defaults to x264 medium, CRF 16, ten threads. `original` uses four threads.
- `fast` uses the settings above. Check the result against your own reference before delivery.
- `preview` uses veryfast at CRF 7. Expect large files.
- `hardware` requests VideoToolbox decode and 30 Mb/s H.264 encode. This experimental option can miss the picture threshold.
- `smart` can copy video for one frame-aligned H.264 trim starting on a keyframe with no B-frames. Otherwise it uses balanced. It still trims and encodes audio.

For graphics, use the separate Remotion Native path. Metal can reuse unchanged overlays during full-frame pans and zooms. It also supports a moving rectangular inset or a crossfade between two different recordings. The base must fill the canvas and both layers must be adjacent, unclipped and square-edged. Other layouts fall back to the existing painter. Run `bash tests/recorded-metal.sh` after building FastMotion and preparing its Remotion dependencies.

## Which mode should I use?

Use **Match** for final exports. It runs the project’s Chromium renderer with up to six workers. Use **Native** for previews on the Apple GPU. It runs your code in JavaScriptCore with four workers and a Rust queue. Use **Remotion** to make a control without the FastMotion capture changes. It defaults to three workers. Give it six for a comparison with the same number of workers.

Install your project's dependencies first. Match and Remotion resolve the bundler and renderer from your project or its Remotion CLI. Use the same versions as the project. Native needs the bundler available directly. These are development examples. Omit `--development` for production and follow your normal Remotion licensing setup.

```sh
node tools/render.mjs --project /path/to/project --entry src/index.ts --comp MyVideo \
  --mode remotion --workers 6 --bitrate 6M --out out/reference.mp4 --development

node tools/render.mjs --project /path/to/project --entry src/index.ts --comp MyVideo \
  --workers 6 --bitrate 6M --out out/checked.mp4 --report out/checked.json \
  --compare-with out/reference.mp4 --development

node tools/render.mjs --project /path/to/project --entry src/index.ts --comp MyVideo \
  --mode native --bitrate 6M --out out/preview.mp4 --report out/preview.json --development
```

Use a new file name for each export. `--compare-with` checks every decoded picture, timestamps, duration, color tags and audio. The picture thresholds are 0.995 mean SSIM, 0.970 minimum frame SSIM and 35 dB PSNR. Checks are outside the render timer. Exit 0 means the requested steps passed. Exit 1 keeps the movie and reports differences. Exit 2 signals an input or tool error. Always check a new project against a known reference.

With Remotion 4.0.532 on Apple silicon, Match streams eligible local H.264 clips through the project's FFmpeg and limits pending JPEG writes. It verifies frame timing, pixel format and color tags. Fractional positions, unsupported media and failed extractions use the normal decoder. Other renderer versions use stock capture. The JSON report gives the reason and the GPU selected when available. The changes run inside the export process and leave installed packages untouched.

Use `--deduplicate` only with deterministic markup and immutable assets in Match. It can reuse a screenshot within the current export after checking the DOM and styles. It skips video, canvas and many dynamic elements. Markup cannot capture every visual side effect.

Use `--frames 30-89` for a section or `--muted` for picture only. For a full export, `--audio-from FILE` copies the first audio track from an existing movie or soundtrack. Make sure its length matches. Otherwise the renderer uses project audio. To reproduce older exports, the browser modes accept `--crf` instead of `--bitrate` and `--color-space bt601`. The default is BT.709.

For projects that use a fixed quality setting, try `--crf 14 --color-space bt601 --x264-preset fast` in Match or Remotion. The standard encoder preset is `medium`. The fast preset trades compression for speed and may produce a larger file. With a fixed bitrate it can reduce detail. Check it against the standard output before using it.


## Reuse a native bundle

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

Frames start at zero and both endpoints are included. The default encoder is `--codec x264` with the superfast preset, up to twelve encoder threads with direct Metal and eight otherwise, no B-frames and CAVLC entropy coding. These settings cut CPU work but can reduce picture quality at a fixed bitrate, especially on busy footage. It needs even frame dimensions. Use `--codec h264` or `--codec hevc` for Apple hardware encoding. At 1080p the default target is 6 Mb/s. Changing encoder can change file size, quality and CPU load.

## Which frames can skip React?

When the project has TypeScript installed, the bundler reads the source and writes supported animations into `fastmotion.json`. The renderer checks the bundle hash, runs React on the first requested frame and checks the real layout against that plan. Rust evaluates the numeric expressions on subsequent frames. Changes to text values and sequence visibility call React again. The CLI prints counts for React, native animation and direct Metal. Metal counts overlap the other two.

The compiler handles a narrow set of arrow components without props. It understands frame arithmetic, selected easing curves, interpolation, springs, opacity, simple transforms, leaf sizes and positions, static sequences and looping silent local video. It never guesses motion from a few frames. Of the 13 bundled examples, only LongForm compiled in this test. Custom components, audio, complex styles and unsupported JavaScript normally stay on React. A failed runtime check sends the remaining work back to the workers. Older bundles without a plan still work. Rebundle to enable the compiler. Set `FASTMOTION_DEBUG=1` when bundling to see why an example was skipped.

For eligible x264 exports, Metal combines repeated layers, up to two adjacent videos and a final solid rectangle directly into the luma and chroma planes of an NV12 frame. Other frames use Core Image backed by Metal. Native also draws SVG paths, supports selected SVG filters and inline text, and reuses a WebKit surface for supported fallbacks. The direct count measures writes to the encoder. A count of zero can still mean every frame used the GPU. The Metal path also allows twelve frames in flight. Set `FASTMOTION_METAL=off` for the previous drawing and encoding settings while keeping Rust animation. Set `FASTMOTION_NATIVE=off` to run React on every frame. Direct Metal can now work independently of the compiler.

## How caching works

Rust compares consecutive snapshots in output order. It accepts changes to video time, opacity, and pixel or percentage sizes and positions on simple leaf boxes. Yoga updates the affected layout and Swift reuses drawing commands for boxes whose geometry and parent context still match. Text changes, new fonts, structural edits, unsupported changes and large batches of edits trigger a full rebuild. This snapshot comparison runs on the React path.

The GPU cache keeps repeated text, large backgrounds, shadows and borders in half-float textures. It combines stable background layers when their order and appearance stay the same. It skips video and limits retained textures to 96 MiB and 128 entries. A separate cache waits until a small graphic repeats before making a texture. An unchanged scene can reuse the previous picture with a fresh timestamp and audio update. Intermediate textures can introduce small rounding differences.

Set `FASTMOTION_CACHE` to `layout`, `gpu`, `all` (default) or `off` to isolate the cache effects. For the previous six-thread encoder with B-frames, set `FASTMOTION_X264=classic`. To reproduce the previous settings together, use both variables.

```sh
FASTMOTION_CACHE=off FASTMOTION_X264=classic .build/release/fastmotion --bundle .work/bundle --comp LongForm --out out/previous.mp4
```

## Run the same tests

```sh
./tools/prepare.sh
./tests/smoke.sh
./tests/cache.sh
./tests/native.sh
./tests/fit.sh
./tests/inline.sh
./tests/vector.sh
./tests/video-color.sh
./tests/effects.sh
# Use a project with Remotion 4.0.532 and its headless shell installed.
./tests/match.sh /path/to/project
./tools/native-benchmark.sh
./tools/cache-benchmark.sh
python3 tools/benchmark.py baseline out/metalreel.mp4
python3 tools/compare.py out/metalreel.mp4 out/native/final/fast-1.mp4 --output out/native/final/results/metalreel.json
```

The setup builds the reference CLI, generates local synthetic media and bundles the examples. First use may download fonts. Each LongForm timing includes process startup, frame rendering, encoding and file close. Installation, bundling and the separate comparison are outside the timer. The native benchmark bundles the examples again, runs three full exports, times a React control and times the compiler alone. It checks the compiler-only file against the control byte for byte. The cache benchmark disables native animation and direct Metal. It runs three exports with the tuned encoder, one with the previous settings and one with caching and the previous encoder. Five-second pauses between runs are outside the timings. The comparison decodes every frame, skipping duplicate files only if their bytes match. It reports scores around fades, caption changes, loop boundaries and chapter changes.

## How fast is the five-minute synthetic benchmark?

The [five-minute LongForm composition](https://github.com/cahitatlas/metalreel/blob/30c376c2e1256a4059354684c1128a7e7d4596a7/examples/src/compositions/LongForm.tsx) has fades, chapter changes, captions, a progress bar and a looping video. Both engines use the same prebuilt bundle, warm font cache and synthetic moving test pattern in the video slot. Both produce 9,000 frames at 1920 × 1080, 30 fps, H.264 and a 6 Mb/s target. The [published 33.21 second result](https://github.com/cahitatlas/metalreel/blob/30c376c2e1256a4059354684c1128a7e7d4596a7/bench/results/results.json#L453-L465) used different hardware and media.

On the M4 Pro, the [three exports](results/native/timings.json) took 5.96, 5.99 and 6.15 seconds. The **6.04 second average** saved 24.7% against an 8.02 second React control timed in the same session. The compiler alone took 6.29 seconds and reproduced the control MP4 byte for byte. That accounts for most of the gain. Direct Metal and the larger encoder queue were timed together. The three combined exports were byte-identical to one another.

Rust handled 8,940 frames. React ran on the remaining 60. Metal wrote 8,340 frames directly to the encoder buffers. The [comparison with the control](results/native/fast-1.json) found a mean image similarity of 0.999745 SSIM, a lowest score of 0.999176 and no timestamp drift in any frame. The [comparison with native MetalReel](results/native/metalreel.json) scored 0.998002. These tests use a silent synthetic input. They do not measure an export from a browser.

The [animation test](results/native/NativeCheck.json) covers springs, easing, text and sequence boundaries. The [React fallback test](results/native/FallbackCheck.json) checks a single-frame flash from a custom function. Both matched every decoded frame with native animation off. The test script also starts midway through a clip and checks recovery from a bad binding and a stale bundle. The [audio test](results/native/audio-check.json) uses the React path.

## Earlier measurements

With caching and the tuned encoder, the three [cache runs](results/incremental/timings.json) took 8.47, 8.21 and 8.11 seconds. The **8.26 second average** was 38.9% shorter than the 13.52 second control on the previous settings. Caching alone took 12.02 seconds in one run. The control reproduced the previous file byte for byte. We ran the control and cache-only trial before the final encoder change and timed three final exports with eight-second breaks.

The renderer rebuilt layout 60 times and updated it on 8,940 frames. Layout work averaged 2.08 seconds, down from 7.07 seconds. Encoding and layout overlap, so the elapsed time saved is smaller. The three exports were byte-identical to each other. Against [previous FastMotion](results/incremental/fast-1.json), the mean SSIM was 0.999568 with no timestamp drift. Against [native MetalReel](results/incremental/metalreel.json), the mean was 0.998007. SSIM compares decoded images on this particular clip. A score of 1 means a match.

The [cache test](results/incremental/cache.json) covers one-frame flashes, captions, clipping, video loops and layout changes. [Layout updates alone](results/incremental/cache-layout.json) gave an exact pixel match. The [audio test](results/incremental/audio-check.json) matched every decoded sample.

Before the caching changes, FastMotion took 13.31 and 13.43 seconds. MetalReel took 38.20 seconds between those trials. The FastMotion average of **13.37 seconds** saved 65.0% of the elapsed time. Both FastMotion exports had the same SHA-256. Compared with MetalReel, mean frame similarity was 0.9981 SSIM and all timestamps matched. The files were 225.4 MB and 222.7 MB respectively.

LongForm is silent. A separate six-second composition has a moving block, a one-frame flash every second and a synthetic frequency sweep. The test checks that the audio stream exists and compares decoded samples and timestamps. See [the original measured results](results/benchmark.json), [the frame comparison](results/longform.json) and [the audio comparison](results/audio-check.json).

## Limits

The native renderer supports a subset of browser behavior. MetalReel provides layout, text, media, audio mixing and a WebKit fallback for some elements. LongForm uses native MetalReel for comparison. The Match test uses stock Remotion and synthetic clips. Browser rendering can differ. Each worker runs the project in a separate JavaScript environment. Use deterministic frame-based compositions. Try `--workers 1` for projects that depend on state shared between successive frames. Check custom fonts, remote assets, complex CSS and audio edits on your own footage.

The queue holds at most three waiting snapshots per worker. A single consumer owns layout, painting and the output timeline. Failed renders leave an existing output in place. Use distinct output names for concurrent runs.

## Credits

MetalReel and its bundled Yoga sources carry the [MetalReel](licenses/MetalReel.txt) and [Yoga](licenses/Yoga.txt) MIT notices. FastMotion uses the project's Remotion packages and dynamically links your local FFmpeg libraries. This repository contains source and small test reports. It does not distribute those dependencies or rendered media.
