# FastMotion benchmarks

[Overview](../README.md) · [Run the public examples](#can-i-run-a-public-video-benchmark) · [Re-rendering](#how-fast-are-repeat-exports) · [Milestone lessons](#milestone-lessons)

## How fast were the three reels?

On an Apple M4 Pro, FastMotion took **22.87 seconds** and Remotion took **63.36 seconds** to export 122.8 seconds of video. That’s **2.77× as fast**. These are the median times from three fresh exports of each reel with each renderer.

- **37.0 seconds of video** took 16.25 seconds in Remotion and 9.15 seconds in FastMotion (1.78× as fast).
- **48.2 seconds of video** took 26.04 seconds in Remotion and 7.61 seconds in FastMotion (3.42×).
- **37.6 seconds of video** took 21.08 seconds in Remotion and 6.12 seconds in FastMotion (3.44×).

Adding the three medians gives **63.9% less export time**. The three MP4s averaged 96.28 MB combined in Remotion and 96.27 MB in FastMotion.

### Did the pictures match?

The chart includes only videos that averaged at least 0.995 structural similarity (SSIM) against their reference. A score of 1 means identical pictures. For groups of videos, we checked each video separately and weighted the group score by frame count. “Exact frames” means the decoded pictures matched.

We checked all 3,070 frames in each round, for **9,210 frame comparisons**. Frame timestamps and decoded audio samples matched exactly. The pictures differed slightly. Mean structural similarity (SSIM) was **0.99664** across all frames, where 1 means identical. The lowest frame scored 0.98254.

The [comparison tool](../tools/compare.py) requires at least 0.995 mean SSIM per video, 0.970 on every frame and 35 dB peak signal-to-noise ratio per video. We allowed zero timestamp drift. The reference for each export was a fresh Remotion render of the same project in that round.

### What made it faster?

In this test FastMotion decoded the video in order and kept up to four frames ready ahead of time. Chromium still paints the text, SVGs and effects. The three exports took **36.81 seconds** when Chromium sent that artwork to Metal as PNGs. Switching just that step to shared memory brought the total to **22.87 seconds**, saving 13.93 seconds.

<details>
<summary>How we timed the exports and checked the settings</summary>

We ran 27 full exports on an Apple M4 Pro with 14 CPU cores and 48 GiB of memory. Remotion, FastMotion and the PNG control all used Remotion 4.0.539, Chromium headless shell 157, nine workers and 1080 × 1920 video at 25 fps. All three encoded H.264 with VideoToolbox at a 6 Mbps target in BT.709.

We warmed separate project build caches on nine frames, rotated the order of the three commands and ran one export at a time. Each new process rendered its own graphics. The timer included startup, rendering, encoding and copying the same finished AAC mix into the MP4. The audio was already mixed. We checked the results after stopping the timer. We calculated totals and ratios before rounding.

With **empty build caches**, FastMotion took 30.49 seconds with Webpack and 22.97 seconds with Rspack. Remotion with Rspack took 62.88 seconds. This separate test used one export per project and command. See [how to enable Rspack](../Hybrid/FAST-EXPORTS.md#can-i-speed-up-the-first-build).

With **software encoding**, the three reels took 78.22 seconds in Remotion, 50.71 seconds in FastMotion Match with camera prefetch and 35.41 seconds with automatic layers. This separate comparison used Remotion 4.0.532 and six workers. The x264 quality targets stayed the same. Presets and reference-frame settings varied. The [run data](../results/fast-exports.json) includes the settings, individual times and picture scores.

</details>

## How did other renderers handle the same edits?

**FastMotion was the only one of the six alternatives we tested that beat Remotion and passed the visual checks on all three original React projects.** This finding covers these three edits and the configurations we ran.

We used the first full run per reel for this [compatibility comparison](../results/reel-comparison.json). Worker counts, encoders and cache settings varied. The RSMotion result applies only to the experimental Mac port. The report identifies the private edits by duration. The public examples below include links to the source projects.

## Can I run a public video benchmark?

Yes. The command below uses the [benchmark script](../tools/bench-scene.py) to run the original [MetalReel examples](https://github.com/cahitatlas/metalreel/tree/30c376c2e1256a4059354684c1128a7e7d4596a7/examples) with seven workers and the same 6 Mbps hardware encoder in both renderers. These clips use FastMotion’s browser scene mode. Follow the [setup instructions](../Hybrid/SCENE.md#repeat-the-comparison) for the media, fonts and browser. Set `project` to the prepared examples directory and `chrome` to the matching headless shell executable. From the FastMotion directory, run the following commands.

```sh
cargo build --release --locked --bin fm-camera
python3 tools/bench-scene.py "$project" "$chrome" out/scene-hardware --workers 7 --hardware-bps 6000000
```

Across three runs, the 16-second **TalkingHead** clip took a median of 12.25 seconds in Remotion and 6.09 seconds in FastMotion. The 10-second **VerticalClip** took 8.36 seconds and 3.94 seconds respectively. All 780 decoded frames and timestamps matched exactly in every round.

We also ran [Ultrafast’s 10-second NASA clip](https://github.com/ultrafastmov/benchmarks/tree/3bb2ceaa9234fbdc0d0a769cdf739ffe22f273fa). FastMotion ran the original React entry in 1.61 seconds against 8.23 seconds in Remotion, averaging 0.99714 SSIM. Both used x264 at CRF 18. [See the three runs](../results/fast-exports.json).

## What do the other bars measure?

The [individual trials](../results/fast-exports.json) compare each example with Remotion on the same Mac. Each speedup divides the baseline time by the new time, using unrounded results. We used a different rendering path for each kind of edit.

- **NASA footage with timed captions, 5.11×.** The Metal painter rendered the 10-second shot in 1.61 seconds. Remotion took 8.23 seconds. [Run the same composition](../Hybrid/FAST-EXPORTS.md#how-do-i-render-one-shot-with-captions).
- **Camera footage only, 4.80×.** Without overlays, the Metal painter skipped Chromium. A ten-second clip took 1.69 seconds instead of 8.13 seconds. The decoded frames matched across all six files.
- **Vertical clip with graphics, 2.12×.** The browser painter kept the graphics in Chromium and used shared memory for the final frames. FastMotion took 3.94 seconds and Remotion took 8.36.
- **Talking head with captions, 2.01×.** The same browser path took 6.09 seconds against 12.25. Both public browser examples matched every decoded frame.

## Milestone lessons

The two instructional videos ran for **6 minutes 51 seconds**. A separate Rust experiment rendered them in **10.38 seconds**. That is 39.6 seconds of video for each second of rendering. The speedup against the original Python and PNG workflow was **3.25×**.

The original workflow took 33.74 seconds. With the same worker count and encoder settings, moving frames through memory took 23.31 seconds, a **1.45×** speedup. The fastest run also changed the x264 preset from medium to ultrafast, went from four drawing workers to six and used ten encoder threads instead of six. That produced larger files.

The lessons reused 9,869 of 12,339 frames. Both Rust runs passed every timing, picture and audio check. On the fastest run, all 12,339 frames averaged 0.99976 SSIM. The lowest frame scored 0.99816. [See the two lesson measurements](../results/reuse.json). This experiment used Python timelines, separate from the React renderer.

## How fast are repeat exports?

Across three 1080 × 1920 reels on an Apple M4 Pro, [Hybrid](../Hybrid/README.md) took **25.68 seconds to export again with saved graphics**. The original Remotion exports took 69.30 seconds and Match took 52.93 seconds. The first Hybrid export included saving graphics and took 55.62 seconds. Match was faster for a single export with those earlier settings.

These are single runs using the same three edits and earlier baseline measurements. Hybrid used prepared copies with separate footage and transparent graphics. Each repeat decoded the footage and encoded a new movie. The repeats matched the first Hybrid exports byte for byte. Against Remotion, all 3,070 frames had matching timestamps, the three reels averaged 0.99540 SSIM with each above 0.995 and decoded audio matched exactly. Timings exclude the quality checks.

Replay ran **2.70× as fast as the earlier Remotion run** and **2.17× as fast as the first Hybrid export**. Only use a recording when its graphics and timing are still valid. If a caption changes, [redraw the affected frame range](../Hybrid/README.md#build-and-export). [See the replay results](../results/reuse.json).

## How fast is the five-minute synthetic benchmark?

The 6.04-second average was **6.33× as fast** as the [earlier 38.20-second MetalReel run](../results/benchmark.json). This comparison used separate sessions and different worker counts. It measures two native renderers.

The [five-minute LongForm composition](https://github.com/cahitatlas/metalreel/blob/30c376c2e1256a4059354684c1128a7e7d4596a7/examples/src/compositions/LongForm.tsx) has fades, chapter changes, captions, a progress bar and a looping video. Both engines use the same prebuilt bundle, warm font cache and synthetic moving test pattern in the video slot. Both produce 9,000 frames at 1920 × 1080, 30 fps, H.264 and a 6 Mb/s target. The [published 33.21 second result](https://github.com/cahitatlas/metalreel/blob/30c376c2e1256a4059354684c1128a7e7d4596a7/bench/results/results.json#L453-L465) used different hardware and media.

On the M4 Pro, the [three exports](../results/native/timings.json) took 5.96, 5.99 and 6.15 seconds. The **6.04 second average** saved 24.7% against an 8.02 second React control timed in the same session. The compiler alone took 6.29 seconds and reproduced the control MP4 byte for byte. That accounts for most of the gain. Direct Metal and the larger encoder queue were timed together. The three combined exports were byte-identical to one another.

Rust handled 8,940 frames. React ran on the remaining 60. Metal wrote 8,340 frames directly to the encoder buffers. The [comparison with the control](../results/native/fast-1.json) found a mean image similarity of 0.999745 SSIM, a lowest score of 0.999176 and no timestamp drift in any frame. The [comparison with native MetalReel](../results/native/metalreel.json) scored 0.998002. These tests use a silent synthetic input. They do not measure an export from a browser.

The [animation test](../results/native/NativeCheck.json) covers springs, easing, text and sequence boundaries. The [React fallback test](../results/native/FallbackCheck.json) checks a single-frame flash from a custom function. Both matched every decoded frame with native animation off. The test script also starts midway through a clip and checks recovery from a bad binding and a stale bundle. The [audio test](../results/native/audio-check.json) uses the React path.

## Earlier measurements

With caching and the tuned encoder, the three [cache runs](../results/incremental/timings.json) took 8.47, 8.21 and 8.11 seconds. The **8.26 second average** was 38.9% shorter than the 13.52 second control on the previous settings. Caching alone took 12.02 seconds in one run. The control reproduced the previous file byte for byte. We ran the control and cache-only trial before the final encoder change and timed three final exports with eight-second breaks.

The renderer rebuilt layout 60 times and updated it on 8,940 frames. Layout work averaged 2.08 seconds, down from 7.07 seconds. Encoding and layout overlap, so the elapsed time saved is smaller. The three exports were byte-identical to each other. Against [previous FastMotion](../results/incremental/fast-1.json), the mean SSIM was 0.999568 with no timestamp drift. Against [native MetalReel](../results/incremental/metalreel.json), the mean was 0.998007. SSIM compares decoded images on this particular clip. A score of 1 means a match.

The [cache test](../results/incremental/cache.json) covers one-frame flashes, captions, clipping, video loops and layout changes. [Layout updates alone](../results/incremental/cache-layout.json) gave an exact pixel match. The [audio test](../results/incremental/audio-check.json) matched every decoded sample.

Before the caching changes, FastMotion took 13.31 and 13.43 seconds. MetalReel took 38.20 seconds between those trials. The FastMotion average of **13.37 seconds** saved 65.0% of the elapsed time. Both FastMotion exports had the same SHA-256. Compared with MetalReel, mean frame similarity was 0.9981 SSIM and all timestamps matched. The files were 225.4 MB and 222.7 MB respectively.

LongForm is silent. A separate six-second composition has a moving block, a one-frame flash every second and a synthetic frequency sweep. The test checks that the audio stream exists and compares decoded samples and timestamps. See [the original measured results](../results/benchmark.json), [the frame comparison](../results/longform.json) and [the audio comparison](../results/audio-check.json).

## Other export benchmarks

## How fast is camera streaming in Match?

[Camera streaming](../Hybrid/SCENE.md) lets Match send one continuous camera straight to Chromium while Remotion handles the rest of the edit. Add `--stream-camera camera.mp4 --prefetch-camera` for a track at `public/camera.mp4`. Run the [camera benchmark](../Hybrid/SCENE.md#find-the-best-settings-for-a-reel) to compare settings on your footage.

Three full reels took **50.67 seconds** with camera streaming and preloading, down from **70.49 seconds** in Remotion and **60.07 seconds** in Match with the same compression settings. Camera streaming saved 28.1% of Remotion’s time. Total file size grew 0.13%.

The optional `--x264-preset fast --single-ref` reduced the total to **45.26 seconds**. That saved 35.8% of Remotion’s time and grew the files by 5.28%. The lowest average SSIM dropped from 0.99781 to 0.99539. Check each edit against a fresh reference, especially with fast compression.

These are [single runs of seven configurations](../results/camera-reels.json) using the original React compositions on an M4 Pro with six workers, Metal and Remotion 4.0.532. Each run started a new process with warm dependencies, drew all pictures and copied the same finished soundtrack. All 3,070 frame timestamps and all decoded audio samples matched the fresh references. The video had small pixel differences.

In a second pass, Remotion took 68.69 seconds. FastMotion took 49.14 seconds with six workers and 48.69 with eight at the original compression. With fast compression, six and eight workers took 43.33 and 43.36 seconds. Start with six workers.

For simple camera compositions with x264 encoding, the separate [scene mode](../Hybrid/SCENE.md#precompute-a-simple-scene) took **7.56 seconds** for a 16-second talking-head video and **4.37 seconds** for a 10-second vertical clip. Remotion took 14.18 and 8.96 seconds. These are medians of three fresh exports of each silent MetalReel example on an M4 Pro. The H.264 video streams matched exactly across all 18 exports. See [timings, input hashes and quality checks](../results/scene.json).

## How fast are recorded camera edits?

Two talking-head edits took **32.52 seconds with FastCut**, down from **91.65 seconds with the original FFmpeg script**. That’s **2.82× as fast**, or 64.5% less export time.

- The 34.6-second edit used 16 takes from one recording. Export time fell from 32.19 to 11.39 seconds.
- The 61.9-second edit used 25 takes from two recordings. Export time fell from 59.46 to 21.12 seconds.

**Most of the gain came from x264 settings.** The original script used medium, CRF 16 and four threads. FastCut used fast, CRF 16 and twelve threads. Changing just those settings in the original script took 11.50 seconds on the shorter edit and produced the same MP4 as FastCut, byte for byte. The 0.11-second difference is too small to draw a conclusion from one run.

We timed one full export per edit and configuration on an M4 Pro at 1080 × 1920 and 60 fps. Both workflows used the same cuts and 10 ms audio fades. The times include audio and muxing. We ran [quality checks](../tools/compare.py) separately against the archived exports. Both original renders reproduced those files byte for byte.

All **5,792 frames** passed. Frame-weighted mean SSIM was **0.99525** (99.53% on a scale where 1 means identical). The lowest frame scored 0.99341. Our minimums were 0.995 overall, 0.970 per frame and 35 dB PSNR. Every frame timestamp and decoded audio sample matched. Combined file size grew 2.4%.

These timings cover straight cuts. We checked pans, zooms, picture-in-picture and crossfades separately with [synthetic Metal tests](../tests/recorded-metal.sh). For your own footage, see [how to run FastCut](guide.md#cut-recorded-footage).

## How fast is it on Instagram reels?

In the original Match test on an Apple M4 Pro, three full reels took **69.43 seconds with Remotion** and **58.14 seconds with FastMotion Match**. Match cut total export time by **16.3%**.

- The 37-second reel took 19.76 seconds in Remotion and 16.56 seconds in Match.
- The 48.2-second reel took 27.08 seconds in Remotion and 22.61 seconds in Match.
- The 37.6-second reel took 22.59 seconds in Remotion and 18.97 seconds in Match.

We checked all **3,070 frames** against fresh Remotion exports on the same Mac. All three Match exports passed the [comparison](../tools/compare.py). The least similar frame scored 0.9855 SSIM, above the 0.970 threshold. Every frame timestamp and copied audio sample matched. When we compared both renderers with the archived originals, neither passed the picture checks.

Both modes used Remotion 4.0.532, six workers and Metal at 1080 × 1920 and 25 fps. We used H.264 and BT.601, with CRF 16 for the first reel and 14 for the other two. Match streamed video on all three reels and reused 114 screenshots on the first with `--deduplicate`.

We timed one run per reel in each mode with a warm cache. The timer included startup, bundling, rendering, encoding and copying the original audio. We checked the files afterward.
