# FastMotion guide

[Overview](../README.md) · [Benchmarks](benchmarks.md) · [Automatic layers](../Hybrid/FAST-EXPORTS.md) · [Camera streaming](../Hybrid/SCENE.md)

## Build

We tested on an M4 Pro running macOS 26.6 with Xcode, Swift 6, Rust, Cargo, Node 22, npm and Python 3. Use libraries built for your macOS version. For [automatic layers](../Hybrid/FAST-EXPORTS.md), install FFmpeg with ffprobe, libpng and jpeg-turbo. The Homebrew defaults work on Apple silicon.

```sh
bash Hybrid/build.sh
```

Follow the [export guide](../Hybrid/FAST-EXPORTS.md#how-do-i-try-it) to render an edit and [compare it with Remotion](../Hybrid/FAST-EXPORTS.md#how-do-i-know-it-matches). Start with a short range that includes a cut and moving text. For different library locations, set `PNG_PREFIX` and `JPEG_PREFIX`.

For the native renderer, FastCut and the Rust camera reader, run the full build. It uses Homebrew FFmpeg with libx264 under `/opt/homebrew/opt/ffmpeg`. Set `FFMPEG_PREFIX` if your installation lives elsewhere.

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

Use [automatic layers](../Hybrid/FAST-EXPORTS.md) for a supported camera edit. Use **Match** for other final exports, especially if Remotion needs to mix the audio. It runs the project’s Chromium renderer with up to six workers by default. Use **Native** for previews on the Apple GPU. It runs your code in JavaScriptCore with four workers and a Rust queue. Use **Remotion** to make a control without the FastMotion capture changes. It defaults to three workers. Give it six for a comparison with the same number of workers.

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

### Can I speed up a final export?

With a fixed quality setting, add `--x264-preset fast --single-ref` to a Match export. This asks x264 to search one reference frame and keeps the standard preset's lookahead and weighted prediction. The flag is optional. Check every video against a Remotion export with the same CRF, color space and audio.

In one follow-up run on [the same three reels](benchmarks.md#how-fast-were-the-three-reels), Match took **53.04 seconds** total. The earlier Match run took 58.14 seconds, and the same projects took 69.43 seconds in Remotion. All three passed against those Remotion exports. The lowest average similarity was 0.99539, close to the 0.995 cutoff. The files used 5.2% more space than Remotion's. These are individual runs on an M4 Pro. Timing varies with system load.

```sh
node tools/render.mjs --project /path/to/project --entry src/index.ts --comp MyVideo \
  --mode match --workers 6 --crf 14 --color-space bt601 --x264-preset fast --single-ref \
  --out out/single-ref.mp4 --compare-with out/reference-crf14-bt601.mp4 \
  --report out/single-ref.json --development
```

### How can I test Native against Chromium?

For a video layer, try `--mode native --jpeg-capture` with a project and entry point. Install `jpeg-turbo` with Homebrew before building, or set `JPEG_PREFIX` to its installation directory. This experiment uses the project's Remotion 4.0.532 FFmpeg binary, x264 and the same quality-80 JPEG step as Chromium. It adds CPU work and bypasses direct Metal writes. It supports the browser modes' CRF, preset and color settings. A prebuilt bundle alone cannot supply the project's FFmpeg binary.

The decoded pictures matched exactly for a 60-frame video at its original size. Samples with zooms, captions and effects still missed the picture threshold. Use Match for those exports.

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
# With jpeg-turbo and the project bundler installed
./tests/jpeg.sh /path/to/project
./tools/native-benchmark.sh
./tools/cache-benchmark.sh
python3 tools/benchmark.py baseline out/metalreel.mp4
python3 tools/compare.py out/metalreel.mp4 out/native/final/fast-1.mp4 --output out/native/final/results/metalreel.json
```

The setup builds the reference CLI, generates local synthetic media and bundles the examples. First use may download fonts. Each LongForm timing includes process startup, frame rendering, encoding and file close. Installation, bundling and the separate comparison are outside the timer. The native benchmark bundles the examples again, runs three full exports, times a React control and times the compiler alone. It checks the compiler-only file against the control byte for byte. The cache benchmark disables native animation and direct Metal. It runs three exports with the tuned encoder, one with the previous settings and one with caching and the previous encoder. Five-second pauses between runs are outside the timings. The comparison decodes every frame, skipping duplicate files only if their bytes match. It reports scores around fades, caption changes, loop boundaries and chapter changes.

## Limits

The native renderer supports a subset of browser behavior. MetalReel provides layout, text, media, audio mixing and a WebKit fallback for some elements. LongForm uses native MetalReel for comparison. The Match test uses stock Remotion and synthetic clips. Browser rendering can differ. Each worker runs the project in a separate JavaScript environment. Use deterministic frame-based compositions. Try `--workers 1` for projects that depend on state shared between successive frames. Check custom fonts, remote assets, complex CSS and audio edits on your own footage.

The queue holds at most three waiting snapshots per worker. A single consumer owns layout, painting and the output timeline. Failed renders leave an existing output in place. Use distinct output names for concurrent runs.

## Credits

FastMotion builds against [MetalReel](https://github.com/cahitatlas/metalreel/tree/30c376c2e1256a4059354684c1128a7e7d4596a7). The build verifies the archive, uses the native rendering components and patches layout, painting and encoding in the build directory. The upstream CLI stays intact for comparison.

MetalReel and its bundled Yoga sources carry the [MetalReel](../licenses/MetalReel.txt) and [Yoga](../licenses/Yoga.txt) MIT notices. FastMotion uses the project's Remotion packages and dynamically links your local FFmpeg libraries. This repository contains source, a benchmark chart and small test reports. It does not distribute those dependencies or rendered media.
