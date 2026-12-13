# Export an existing camera edit on Apple silicon

Use automatic layers when the edit has one presenter, an optional insert and graphics above both. Keep the original React entry. The adapter runs in the render bundle and leaves the project source alone. Chromium still calculates layout and paints text, CSS and SVG filters. The Mac decodes the footage with AVFoundation and blends it with the graphics in Metal.

## How do I try it?

Use Node 22, Python 3, FFmpeg, ffprobe and the [Mac build dependencies](../README.md#build). Run `bash Hybrid/build.sh` from the FastMotion root. Install the project's own Remotion dependencies. The hardware example below was tested with Remotion 4.0.539 and its patched Chromium 157 headless shell. Supply absolute paths for the project and the shell. Use trusted local projects only.

```sh
project=/path/to/project
chrome=/path/to/chrome-headless-shell
mkdir -p out

node tools/hybrid.mjs --project "$project" --entry src/index.ts --comp reel \
  --camera "$project/public/camera.mp4" --auto-layers --chrome "$chrome" \
  --shared-graphics --regions --deduplicate --decode-ahead 4 --workers 9 \
  --shared-output --hardware-bps 6000000 --out out/fast.mp4 --report out/fast.json
```

This exports a silent 6 Mbps H.264 picture in limited-range BT.709. For a full-length movie, add `--audio-from /path/to/finished-mix.m4a`. The first audio stream is copied. Supply a finished mix that starts at zero and matches the movie length. The graphics pass is muted. Use [Match](SCENE.md) if Remotion needs to mix the audio.

For a short test add `--frames 0-99` and omit audio. Choose a fresh output and report path for every run.

### Can I speed up the first build?

Add `--rspack` to compile the render bundle with the Rust bundler included in the tested Remotion releases. This runs before the first frame and can help when the project has no build cache. Webpack remains the default. Both bundlers use the same camera adapter. The flag needs `--entry` and works with a fresh graphics pass. It does not apply to scene mode, a prebuilt bundle or a replay.

[RSMotion](https://github.com/ultrapg/rsmotion/blob/f234d459b1e9f5a20b05019694ac5f7c1b06f5c9/README.md#L20-L27) uses Rolldown for this step. FastMotion uses [Remotion’s Rspack option](https://github.com/remotion-dev/remotion/blob/v4.0.539/packages/bundler/src/bundle.ts#L138-L149) to keep the project’s own loaders and dependencies. Look for `"bundler": "rspack"` in the report and compare `setupSeconds` with the same project on an empty Webpack cache. Use separate project directories with independent caches for timing tests.

For the [first builds on an M4 Pro](../results/fast-exports.json), we set `RAYON_NUM_THREADS=4` and ran one export per reel per command with installed dependencies and empty compiler caches. Across three projects, switching FastMotion to Rspack cut the total from **30.49 to 22.97 seconds**. All three passed against Remotion with both bundlers.

## How do I know it matches?

Render a reference with the same project, input props, shell, frame range, color settings and encoder. This example matches the silent command above.

```sh
reference="$PWD/out/reference.mp4"
(
  cd "$project"
  node_modules/.bin/remotion render src/index.ts reel "$reference" \
    --browser-executable="$chrome" --concurrency=9 --gl=angle --muted --is-production=false \
    --hardware-acceleration=required --color-space=bt709 --video-bitrate=6000K
)
python3 tools/compare.py "$reference" out/fast.mp4 --max-pts-ms 0 --output out/check.json
```

If you selected `--rspack`, add it to the Remotion command too. You can also pass `--compare-with "$reference"` to FastMotion. A failed comparison returns a nonzero exit code and keeps the output for inspection. Check the worst frame and review motion through cuts. A high average score can hide a missing word.

The [comparison](../tools/compare.py) checks every frame, timing, color tags, duration and any audio. It requires a mean structural similarity score of 0.995, at least 0.970 on every frame and an overall peak signal-to-noise ratio of at least 35 dB. The command above allows zero timestamp drift. The score is an image metric. Only identical decoded frames warrant a claim of exact picture equality.

## Which edits fit?

- Start with one full-size black or transparent root and a muted, full-frame `OffthreadVideo` at the back. Use the same local file in `staticFile()` and `--camera`. The camera must follow the composition clock from zero. Use constant-frame-rate, unrotated, square-pixel, limited-range BT.709 H.264 at the composition dimensions and frame rate. The tested main camera is 1080 × 1920 at 25 fps. The camera width must be even and not a multiple of 16 on this path.
- A camera may move or zoom without rotating. The supported camera filter order is grayscale, brightness, contrast. Put graphics above the videos. CSS masks, nonrectangular video clips, overlapping video stacks and effects that sample the backdrop need the full renderer.
- A single opaque cutaway can fill a rectangular box directly above the camera. Use `objectFit: 'cover'` and centered vertical positioning. Remotion computes sequence time, trim and playback rate. The adapter looks for local MP4s under `public`. To limit the list, use `--inserts '["/absolute/path/to/public/clip.mp4"]'` with up to 16 files. Other supported Remotion content stays in the browser.
- Use `--deduplicate` only when identical markup gives identical pixels. Use `--regions` for bounded graphics. Disable these flags for dynamic content or effects extending beyond the painted boxes. Optional `--layers` can reuse a simple top caption during scaling and fading. It can change antialiasing and is off by default.
- The automatic adapter checks the timeline and video component shapes of Remotion 4.0.532 and 4.0.539. Check the JSON report for `cameraFrames`, `insertFrames`, `captured` and `cacheHits`. Unsupported layouts can throw or produce different pixels. Use a matching reference before adopting a new edit.

## Which part makes it faster?

[MetalReel](https://github.com/cahitatlas/metalreel/blob/30c376c2e1256a4059354684c1128a7e7d4596a7/js/hybrid/extract.mjs#L319-L344) separates browser-drawn artwork from native drawing. FastMotion keeps browser rendering for the graphics and extracts only the video geometry. Each worker uses a [Remotion frame pool](https://github.com/remotion-dev/remotion/blob/v4.0.539/packages/renderer/src/remotion-shared-memory.ts) to send transparent pixels directly to a native reader. The reader copies them into a Metal surface and confirms the copy before the browser can reuse that slot. This skips the PNG encode, Base64 transfer and PNG decode. Chromium still captures the artwork.

With `--shared-output`, Metal writes the finished frame into a shared buffer that Remotion's FFmpeg reads. Adding `--hardware-bps` uses the same BT.709 conversion as Remotion before VideoToolbox encodes H.264. Without `--shared-output`, the hardware flag uses the separate AVAssetWriter path, which can produce different colors.

The [Ultrafast decoder](https://github.com/ultrafastmov/ultrafast/blob/502bdfe06b36ca9b7bf1938c50fb23d2993b7aa3/crates/ultrafast-media/src/source.rs#L161-L275) and [MotionSwift frame queue](https://github.com/rxtech-lab/MotionSwift/blob/8b2d9e125a000b8634c8e04e1b617cd5be6942a6/Sources/MotionRender/FramePipeline.swift#L156-L219) informed the bounded decoder queue. Try `--decode-ahead 0` through `8`. Zero is the default. [Kinetograph's cache](https://github.com/0xS4N4TG/kinetograph/blob/db4711cf91a6d8e434013c4231d68957910f110b/crates/core/src/cache.rs#L1-L26) separates a layer's pixels from its opacity. The caption option keeps a bitmap and updates its transform and opacity when blending.

For the older JPEG and x264 path on 4.0.532, keep `--shared-graphics` and the compatible 157 shell. Replace `--shared-output --hardware-bps 6000000` with the original CRF, such as `--crf 16`. Use a matching x264 reference. Without a patched shell, omit `--shared-graphics` for PNG capture. Use PNG when recording graphics for [later replay](README.md).

## How do I render one shot with captions?

[Scene mode](SCENE.md#precompute-a-simple-scene) evaluates a smaller subset of deterministic React in Node. For a moving camera with text shadows, try [browser drawing with hardware encoding](SCENE.md#can-i-keep-chromiums-pixels-and-use-the-macs-encoder) first. For a bare camera it can skip Chromium. For captions it redraws the overlay when its markup changes. The Metal painter also accepts a muted, untrimmed `Video` from `@remotion/media` with `objectFit="cover"`, a full-size style and centered cropping. A landscape source can fill a portrait output. This uses the browser media color conversion, which differs from the `OffthreadVideo` converter.

This command uses the [public footage composition](https://github.com/ultrafastmov/benchmarks/blob/3bb2ceaa9234fbdc0d0a769cdf739ffe22f273fa/remotion/src/Footage.tsx). Set `project` to its prepared Remotion folder with fonts and footage in `public`. The tested version was Remotion 4.0.545 with Chrome for Testing 158. The input has no color tags. We explicitly assumed limited-range BT.709 for that input. Leave out `--assume-bt709` for tagged footage.

```sh
node tools/hybrid.mjs --project "$project" --entry src/index.ts --comp footage \
  --scene --painter metal --camera "$project/public/footage/orion_moon_fd20.mp4" \
  --chrome "$chrome" --assume-bt709 --workers 8 --crf 18 --decode-ahead 4 \
  --out out/footage.mp4 --report out/footage.json
```

Run `node --test tests/scene-clock.mjs tests/graphics-pool.mjs` for the timing and shared-buffer checks. On a Mac, `bash tests/auto-layers.sh "$project532" "$shell149" "$shell157"` tests paired PNG and raw graphics. Run `bash tests/scene-media.sh "$project545" "$shell158"` to check the cover crop and nested caption timing.
