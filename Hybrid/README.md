# Render footage and graphics separately on a Mac

Use this when the presenter recording starts at frame zero and the graphics can sit on top. Chromium draws the transparent Remotion scene. AVFoundation decodes footage in order. Metal applies the camera transform, crops the optional insert and blends the graphics. The default path compresses frames with libjpeg-turbo and sends them to Remotion’s FFmpeg for H.264 encoding.

## Prepare a composition

Use a separate composition or project copy. Replace the bottom video with an empty element inside its existing animated wrapper. Keep the page and root transparent. An absent camera element reveals black.

```tsx
<AbsoluteFill data-fm-overlay="" style={{background: 'transparent'}}>
  <AbsoluteFill style={{transform: `scale(${zoom})`}}>
    <AbsoluteFill data-fm-camera="" />
  </AbsoluteFill>
  {showClip && (
    <div
      data-fm-inset={JSON.stringify([1, localFrame / fps, 0.5, 1])}
      style={{position: 'absolute', left: 0, top: 320, width: 1080, height: 608}}
    />
  )}
  <Captions />
</AbsoluteFill>
```

The insert values give the one-based source number, time in seconds, horizontal crop position from 0 to 1 and opacity from 0 to 1. Supply the ordered paths with `--inserts '["/path/clip.mp4"]'` on every command, including replay. Omit the marker and flag if you have no inserts. Only one rectangular insert can appear at a time. It covers its rectangle and sits between the camera and all browser graphics.

Use an unrotated, limited-range 8-bit H.264 camera with BT.709 metadata and even dimensions. The matched color conversion currently requires a width that is not divisible by 16. Use the same constant integer frame rate as the composition. The camera supports translation, positive axis-aligned scales and the exact filter sequence `grayscale(0) brightness(1) contrast(1)` with numeric values. Keep masks, clips, rotation, rounded corners, animated media effects and other unsupported layers in Chromium. Verify the final output against the original. The renderer cannot detect every unsupported CSS effect.

## Build and export

Use Apple silicon, Xcode command line tools, Node, Python 3, FFmpeg, libpng and jpeg-turbo. Set PNG_PREFIX and JPEG_PREFIX if those libraries are outside the default Homebrew paths. The project needs the Remotion CLI and renderer at 4.0.532 and a working Remotion browser.

```sh
bash Hybrid/build.sh
node tools/hybrid.mjs --project ./project --entry src/index.ts --comp reel \
  --camera ./camera.mp4 --record ./art --out ./first.mp4 \
  --audio-from ./mix.mp4 --crf 14 --compare-with ./original.mp4 --report ./first.json
node tools/hybrid.mjs --project ./project --comp reel --camera ./take2.mp4 \
  --replay ./art --audio-from ./mix2.mp4 --crf 14 --out ./second.mp4
```

The entry path is relative to the project. Other paths are relative to the shell. Use fresh output names. Omit `--audio-from` for silent exports. For full exports this option copies the first audio track from an already timed mix. It does no audio editing. Comparison runs after export timing and returns status 1 for a quality miss, keeping the movie for inspection. Execution errors return status 2.

Recording saves the geometry and unique graphics as PNGs. Replay skips Chromium and re-encodes every frame. Use the same timing, composition and source order. Nothing checks for changes in your code or assets during replay. Recapture everything that changed, including transitions and effects that spill into adjacent frames.

```sh
node tools/hybrid.mjs --project ./project --entry src/index.ts --comp reel \
  --graphics-only --frames 40-60 --record ./changes
node tools/hybrid.mjs --project ./project --comp reel --camera ./camera.mp4 \
  --replay ./art --patch ./changes --out ./updated.mp4 --audio-from ./mix.mp4 --crf 14
```

Frame ranges include both ends. A patch leaves the original cache unchanged. Enable `--deduplicate` only when identical markup means identical graphics, with immutable assets and deterministic inline styles. The default is six workers, x264 medium and CRF 16. Try `--preset fast` only after checking quality. Experimental `--hardware-bps 24000000` sends Metal output to VideoToolbox directly. It changes color and compression behavior and missed our visual threshold. Omit preset and CRF flags in this mode.

## Check locally

```sh
python3 Hybrid/test.py
bash tests/hybrid.sh ./project
```
