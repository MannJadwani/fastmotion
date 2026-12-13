# Render footage and graphics separately on a Mac

For an existing composition, try [automatic layers and hardware encoding](FAST-EXPORTS.md) or [camera streaming and scene mode](SCENE.md). The instructions below cover projects that separate their footage and artwork for Metal compositing or later replay.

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

## Capture a smaller area on first export

Rebuild with `bash Hybrid/build.sh` and use Node 22.15 or newer. Add `--regions` to the first export or a graphics-only pass. The renderer keeps the background transparent between captures and asks Chromium for one padded rectangle around the visible graphics. Large or unsupported effects use the whole frame. The PNG stores its position, so replay and patches need no extra flags.

This option works best when most of the frame is camera footage with small captions or graphics. A full-screen illustration still needs a full screenshot. It captures all visible graphics in the rectangle, including any unchanged parts. The report counts cropped screenshots and compares the number of captured pixels with the full area of those same screenshots.

Use empty, transparent camera and insert markers. Keep all artwork inside the overlay root. CSS that paints far outside its layout box can exceed the padding. Check your first run with `--compare-with` and omit `--regions` if the crop misses an effect. Keep the old cache until you have checked the new export.

## Prepare the next frame while the encoder works

For a local project with Remotion 4.0.532, try the following first export after preparing the composition as described above.

```sh
node tools/hybrid.mjs --project ./project --entry src/index.ts --comp reel \
  --camera ./camera.mp4 --audio-from ./mix.mp4 --out ./test.mp4 \
  --regions --deduplicate --sync-frame --preset medium --crf 14 --single-ref \
  --compare-with ./original.mp4 --report ./test.json
```

`--sync-frame` changes the timeline setter in the temporary bundle. React commits the frame immediately, and the browser waits for Remotion’s render handles and fonts before measuring the graphics. The next frame can start while the previous one goes to Metal. With deduplication on, changes to the empty camera marker’s transform and filter affect Metal placement only. This requires an entry file. You can replay the resulting graphics without this flag.

Use this mode with frame-driven graphics. If your composition relies on a browser animation tick to finish painting, use Remotion’s delayRender and continueRender to signal readiness or leave this flag off. The source adapter depends on the pinned Remotion implementation. It leaves the original project and installed packages untouched.

`--single-ref` lets x264 use one reference frame at the medium preset. Fast already uses one. This can affect file size and picture quality. Check against your reference and omit this flag if similarity is too low.

The report includes a count and cumulative milliseconds for each timed operation. Divide milliseconds by count for the average per call. Workers run concurrently, so these times overlap. Use totalSeconds for export time including startup and audio. The quality check runs separately.

## Animate one foreground layer on Metal

Use `--layers --sync-frame --regions --deduplicate` for a caption or piece of artwork that moves above the rest of the scene. Copy [layer.ts](../tools/layer.ts) into the composition source folder. Define the motion once at module scope. Each worker samples the track when loading the project.

```tsx
import { motionTrack } from './layer';

const pose = motionTrack(60, frame => ({
  x: frame * 2,
  y: -frame,
  scale: 0.95 + 0.05 * Math.min(1, frame / 8),
  rotation: frame * 0.1,
  opacity: Math.min(1, frame / 5),
}));

// Inside the transparent stage, after all other children
{frame >= 0 && frame < 60 && (
  <div data-fm-layer={pose(frame)}
    style={{position: 'absolute', left: 120, top: 1300, fontSize: 72}}>
    Watch this
  </div>
)}
```

Coordinates are pixel offsets. Rotation is clockwise in degrees around the center of the box. Keep scale positive and opacity between zero and one. Use local frame numbers in the range you precomputed. Use a separate export composition because only Hybrid applies these transforms.

The marker must be the last direct child of the transparent stage. Use a single absolutely positioned element with no CSS transform or opacity on the wrapper. Keep its untransformed box inside the frame. Allow up to 96 pixels of extra space for effects. Use deterministic inline styles and immutable artwork. Keep video, changing CSS, background blends, large shadows and graphics that must pass behind other objects in Chromium.

Chromium draws the layer separately whenever its artwork changes. Metal applies the sampled transform and opacity to that texture. The browser still runs React for each frame. Resampling text can change its edges. Use `--compare-with` on every new composition and check the result before using `--single-ref`. Omit the latter if similarity falls too low.

The report counts browser captures of the remaining scene in `captured` and separate artwork captures in `layerCaptures`. Add them for total screenshots. Use `--layers` on both the recording and any graphics-only patches. Replay detects the recorded format automatically. Keep the recorded images and manifest together.

## Try the experimental PNG decoder

Set `FM_PNG_UP=1` when running the renderer on Apple silicon. For 8-bit RGBA images using the PNG Up filter, the decoder combines row reconstruction and color conversion using ARM vector instructions. Other PNGs use libpng. This reduced decoding time in isolation but did not shorten the three full exports overall. The default stays on libpng.

## Check locally

```sh
python3 Hybrid/test.py
bash tests/hybrid.sh ./project
bash tests/layers.sh ./project
```
