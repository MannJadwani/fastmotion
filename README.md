# FastMotion

Render Remotion videos on Apple silicon without rewriting your React composition. Chromium draws the captions and effects while the Mac decodes the footage. Metal combines the layers.

**[Quick start](#build)** · [Benchmarks](docs/benchmarks.md) · [Run the public examples](Hybrid/SCENE.md#repeat-the-comparison) · [CLI guide](docs/guide.md)

<p align="center">
  <a href="docs/benchmarks.md"><img src="docs/images/FastMotion-use-cases.png" width="640" alt="Every video scored at least 0.995 mean SSIM. Speed against Remotion on an M4 Pro. NASA footage with captions 5.11×, camera only 4.80×, three reels 2.77×, vertical graphics 2.12×, talking head 2.01×. Replaying saved graphics reached 2.70× in a separate test. The animation and Milestone results use MetalReel and Python baselines."/></a>
</p>

**Every video in the chart passed the visual checks.** Each averaged at least 0.995 on a similarity scale where 1 means identical frames. We compared each video with the renderer named in its section. [How we checked the pictures](docs/benchmarks.md#did-the-pictures-match)

## How fast were the three reels?

**63.36 seconds in Remotion → 22.87 seconds in FastMotion.** That’s 63.9% less time. Each run drew fresh graphics and copied the finished audio. We added the median time for each reel across three runs.

All **9,210 frame comparisons** passed. The pictures had small differences, with a mean structural similarity score of 0.99664. Frame timestamps and decoded audio matched exactly. [Inspect the measurements](results/fast-exports.json).

## Re-rendering with saved graphics

If you change the recording but keep the same timing and overlays, [record the graphics once and replay them](Hybrid/README.md#build-and-export). For a caption change, redraw only the affected frames.

In a separate three-reel test, the first Hybrid export took **55.62 seconds** including the recording. Replaying the same edit took **25.68 seconds** and produced byte-identical movies. Compared with Remotion, the three movies averaged 0.99540 SSIM. That’s **2.17× as fast as the first export** and **2.70× as fast as the earlier 69.30-second Remotion run**. [See the results](docs/benchmarks.md#how-fast-are-repeat-exports).

## Build

Start with a full-screen presenter, captions and at most one cutaway at a time. For other layouts or audio mixing, use [Match](docs/guide.md#which-mode-should-i-use).

On an Apple silicon Mac, install Xcode, Node 22, Python 3, FFmpeg, libpng and jpeg-turbo. Install your project’s Remotion dependencies and matching headless shell. The example uses Remotion 4.0.539 and its Chromium 157 shell.

```sh
bash Hybrid/build.sh
project=/path/to/your/project
chrome=/path/to/chrome-headless-shell
mkdir -p out

node tools/hybrid.mjs --project "$project" --entry src/index.ts --comp reel \
  --camera "$project/public/camera.mp4" --chrome "$chrome" --frames 0-99 \
  --auto-layers --shared-graphics --shared-output --hardware-bps 6000000 \
  --out out/preview.mp4
```

This renders the first 100 frames without sound. Set the entry, composition ID and camera path to match your project. [Check the output against Remotion](Hybrid/FAST-EXPORTS.md#how-do-i-know-it-matches) before using the [full benchmark settings](Hybrid/FAST-EXPORTS.md#how-do-i-try-it).

## Other benchmarks

- [Five-minute motion graphics test](docs/benchmarks.md#how-fast-is-the-five-minute-synthetic-benchmark) — 6.04 seconds in FastMotion, 6.33× as fast as an earlier MetalReel run. All 9,000 frames passed, averaging 0.99800 SSIM.
- [Milestone lessons](docs/benchmarks.md#milestone-lessons) — 6 minutes 51 seconds of video in 10.38 seconds. The Rust renderer used a faster encoder preset and more workers to reach 3.25× the speed of the original Python workflow. All 12,339 frames passed, averaging 0.99976 SSIM.

## How did other renderers handle the same edits?

FastMotion was the only one of the six alternatives we tested that beat Remotion and passed the visual checks on all three original React projects. Worker counts, encoders and cache settings varied across tools. [See the comparisons and limitations](docs/benchmarks.md#how-did-other-renderers-handle-the-same-edits).

[Build the full CLI](docs/guide.md#build) · [Run the tests](docs/guide.md#run-the-same-tests) · [Supported layouts](Hybrid/FAST-EXPORTS.md#which-edits-fit) · [Credits and licenses](docs/guide.md#credits)
