# Faster exports with a camera track

For a full-frame presenter with captions or a cutaway, try [automatic layers](FAST-EXPORTS.md). Use Match when you need the full Remotion layout. Use scene mode for a single shot with graphics when the composition fits the smaller set of features below. Both read the original entry file. Neither needs a previous render.

Build the camera reader on Apple silicon with `cargo build --release --locked --bin fm-camera`. Use Node 22, Python 3, FFmpeg and ffprobe. Install the Remotion project's dependencies and its matching headless shell first. Run these commands from FastMotion. Choose a new output name each time.

## Keep the full Remotion composition

If the main camera is `public/camera.mp4`, give Match its path relative to `public`. For example, the following commands use the same six workers, color space, CRF and sound.

```sh
project=/path/to/project
node tools/render.mjs --project "$project" --entry src/index.ts --comp reel \
  --mode remotion --workers 6 --color-space bt601 --crf 14 --out out/reference.mp4

node tools/render.mjs --project "$project" --entry src/index.ts --comp reel \
  --mode match --workers 6 --color-space bt601 --crf 14 --stream-camera camera.mp4 --prefetch-camera \
  --out out/stream.mp4 --report out/stream.json --compare-with out/reference.mp4
```

Match runs the project's React code and waits for its fonts and pending work. A Webpack loader changes how the render bundle gets pictures from the main camera. The source files and installed packages stay untouched. Rust keeps one FFmpeg decoder running and sends lossless pictures straight to the render tabs over a private loopback connection. The reader follows the timeline even when an animation hides the camera. The report counts how many output frames displayed it.

With `--prefetch-camera`, each render tab reserves its next frame. While Chromium draws the current one, the tab can load the next camera image. A busy tab can give its reservation to another worker. Remotion checks the actual frame and waits for it to load, even if the prediction missed. In the JSON report, `camera.prefetchMatches` counts requested images that matched the prediction. It doesn’t measure how many finished loading early. Omit the flag to compare streaming alone.

Use a local, unrotated H.264 camera with square pixels, 8-bit limited BT.709 color and the same dimensions as the composition. Its first sample must be at zero. Use a width divisible by four and an even height. The camera can run at a different frame rate. The reader picks the most recent sample at each output time, rounded to the source clock. Use a whole-number composition rate. Match uses VideoToolbox to decode by default. Use `--decoder software` to test the other path.

Other videos, transparent video, retimed requests, callbacks and frames beyond the camera track use the project's usual handling. The shortcut is for a camera that follows the timeline. If no camera frame is displayed, the command fails. Check a new edit against the reference, especially at cuts. This adapter depends on the internals of Remotion 4.0.532 and 4.0.539.

To copy a finished mix, use `--audio-from /path/to/mix.m4a` on both full-length commands. Otherwise Match uses project audio. For another speed test add `--x264-preset fast --single-ref` to Match. This changes compression. Check the result again before using it.

## Find the best settings for a reel

Use the same CRF and color space that you normally export with. This command times seven fresh exports, then checks all six Match outputs against Remotion. The default waits ten seconds between exports. Use a new output folder each time.

```sh
python3 tools/bench-camera.py --project "$project" --entry src/index.ts --comp reel \
  --stream-camera camera.mp4 --workers 6 --crf 14 --color-space bt601 \
  --out out/reel-comparison
```

The command uses project audio unless you supply `--audio-from` for an existing mix or `--muted`. Use `--frames 200-415 --muted` for a short test with the camera visible. The full export is the best check for cuts and captions.

- `match` runs the previous Match path. `stream` adds the Rust camera reader. `preload` also lets each tab request its next picture early.
- Each method has a `-fast` version that changes H.264 compression. Keep the original preset for the closest match.
- To compare six and eight workers with preloading, add `--workers 6 8 --methods preload preload-fast` in place of `--workers 6`. The first count sets the reference worker count. This takes five exports per round.
- `--rounds 3` repeats all configurations and reverses the order on the second pass. Every round gets a new reference. The ranking in `results.json` uses the median time for each method that passed every round, alongside the reference. An excluded candidate causes a nonzero exit. The directory keeps all completed exports, timings, logs and frame checks.
- Timings include process launch, any bundling and the finished MP4. The first use of a bundle or browser may take longer. Comparisons and cooling breaks run outside the timer.

On the [three original reel tests](../results/camera-reels.json), Match with preloading took 50.67 seconds with the original compression and 45.26 seconds with fast compression. Remotion took 70.49 seconds. Each reel used a finished mix. These are single runs at six workers on one Apple M4 Pro. Always compare your own pictures and audio.

## Precompute a simple scene

Scene mode executes trusted project JavaScript with your local Node permissions. It bundles the entry using esbuild from the project's Remotion bundler. It evaluates each frame, combines consecutive runs of identical graphics and schedules repeated camera samples on the same browser tab. Chromium still draws and captures every final frame. With the matching Remotion 4.0.539 headless shell, Chromium and FFmpeg can exchange frames in shared memory. With 4.0.532 the capture uses JPEG. The report names the actual transport.

```sh
project=/path/to/metalreel/examples
chrome=/path/to/chrome-headless-shell
node tools/hybrid.mjs --scene --project "$project" --entry src/index.ts \
  --comp TalkingHead --camera "$project/public/media/talking-head.mp4" \
  --assume-bt709 --chrome "$chrome" --decoder videotoolbox --workers 6 \
  --out out/talking.mp4 --report out/talking.json
```

The default decoder in scene mode uses software. Add `--compare-with out/reference.mp4` to compare against a matching Remotion export. Use `--frames 30-44` for an inclusive range. Use `--assume-bt709` only for known BT.709 footage without a color matrix tag. This is how we handled the untagged HD example media.

- Register a fixed-size synchronous composition directly in the root or its fragment. Use an `AbsoluteFill` with a black or transparent background. Its first child must be one full-frame `OffthreadVideo` with `objectFit: 'cover'` in its style, or a [supported media Video](FAST-EXPORTS.md#how-do-i-render-one-shot-with-captions) in Metal mode. Use `100%` or the composition dimensions for width and height. An optional `AbsoluteFill` around that camera may apply a centered `scale()` of at least one.
- Use deterministic, inline overlays derived from frame number, props and video settings. Text, inline SVG, spring animation and interpolation work in the two examples. Overlay sequences can use `layout="none"` with whole, nonnegative frame offsets. Use Match for other sequences, delayed work, browser APIs, stylesheets, React state or effects, additional media and interactive layout. Some unsupported patterns raise an error. A successful export alone cannot verify a new composition.
- Use `@remotion/fonts` to load local TrueType or WOFF2 files from `public` with an explicit format. For Google fonts use explicit weights and one subset. The reader expects local WOFF2 files named with the SHA-1 of each font URL plus `.woff2`. Use `--font-dir DIR` or the upstream cache at `node_modules/.cache/metalreel/fontlar` after rendering a MetalReel still. A missing font error gives the requested URL and local file.
- Scene mode exports silent pictures by default. An unmuted source with audio requires `--audio-from` and a full-length export. Supply the finished mix, starting at zero and matching the video duration within one frame. This mode copies the first sound track and does no audio mixing.

## Can I keep Chromium’s pixels and use the Mac’s encoder?

Use the browser painter with `--hardware-bps` when text shadows, gradients or a slow camera zoom need to look like Remotion. FastMotion calculates the scene in advance and passes each finished browser frame through shared memory to FFmpeg. FFmpeg converts the colors to limited-range BT.709 and uses VideoToolbox to encode H.264. The separate `--decoder videotoolbox` option controls how the input video is read.

```sh
node tools/hybrid.mjs --scene --painter browser --project "$project" --entry src/index.ts \
  --comp TalkingHead --camera "$project/public/media/talking-head.mp4" \
  --assume-bt709 --chrome "$chrome" --decoder videotoolbox --workers 7 \
  --hardware-bps 6000000 --out out/talking-hw.mp4 --report out/talking-hw.json
```

This needs a Remotion headless shell and FFmpeg with shared memory support. We used Remotion 4.0.539 and shell 157.0.8080.0 on Apple silicon. The command stops if either part lacks support. For older projects omit `--hardware-bps` to use x264. Compare with the same settings in Remotion, including `--hardware-acceleration=required --color-space=bt709 --video-bitrate=6000K --concurrency=7`.

## Repeat the comparison

Use the original [upstream compositions](https://github.com/cahitatlas/metalreel/tree/30c376c2e1256a4059354684c1128a7e7d4596a7/examples), [media](https://github.com/cahitatlas/metalreel/blob/30c376c2e1256a4059354684c1128a7e7d4596a7/scripts/download-media.sh) and fonts. Verify both input hashes against [the measurements](../results/scene.json). Warm the tools once if comparing to the reported medians. This script rotates the order, waits between exports and writes each movie, timer, comparison and H.264 digest to a new directory.

```sh
python3 tools/bench-scene.py "$project" "$chrome" out/scene-trials
```

The two public examples are silent. With x264 on one M4 Pro, the median of three fresh runs per method fell from 14.18 to 7.56 seconds for the 16-second TalkingHead and from 8.96 to 4.37 seconds for the 10-second VerticalClip. All 780 frames and timestamps matched. Each clip had the same H.264 stream in all nine exports. MP4 metadata differed. The timer included startup, bundling or evaluation, rendering, encoding and exit. Quality checks ran separately. Remotion used its default seven workers and FastMotion used six.

To compare both renderers with Apple’s hardware encoder and the same seven workers, run this from the FastMotion directory.

```sh
python3 tools/bench-scene.py "$project" "$chrome" out/scene-hardware --workers 7 --hardware-bps 6000000
```

In the [hardware runs](../results/fast-exports.json), TalkingHead took **6.09 seconds** in FastMotion and **12.25 seconds** in Remotion. VerticalClip took **3.94 seconds** and **8.36 seconds** respectively. The medians cover three fresh exports per clip and renderer on the same M4 Pro. All 780 decoded frames and their timestamps matched the first Remotion export in every round. Hardware encoding can produce different compressed files for the same decoded pixels.

## Experimental Metal tests

Build with `bash Hybrid/build.sh`. Add `--painter metal` to render transparent graphics in Chromium and composite them over the camera in Metal. The `OffthreadVideo` conversion needs a camera width that is not divisible by 16. The media `Video` path supports aligned widths too. Use `--shared-output` with a compatible FFmpeg, `--slots 3` to limit frames in flight, `--browser-gradient` to keep black gradients in the overlay, or `--no-reuse` to disable grouping identical graphics. For a translated, otherwise static first overlay, try `--layers`. Only the Metal path supports recording and replaying scene artwork.

An earlier Metal experiment rendered TalkingHead in 3.45 seconds at 0.98884 mean SSIM. The hardware encoder also missed our 0.995 threshold when Metal drew the final picture. The browser painter with the same hardware encoder matched all 480 decoded frames.

## Check the implementation

```sh
cargo test --locked
node --test tests/scene-clock.mjs
bash Hybrid/build.sh
bash tests/scene.sh "$project" "$chrome"
```

The integration test creates a synthetic camera, compares both decoders to Remotion, exercises a frame range, checks audio and verifies Metal replay. The small Match zoom test uses Chromium software drawing for both exports and requires exact pixels. On this fixture, repeated Remotion exports with GPU drawing varied even with identical settings. It uses a temporary directory and removes it when finished.
