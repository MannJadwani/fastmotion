// Keep the project's original Remotion React tree. Bypass the offthread
// proxy only for one continuous camera playing on the composition clock.
import { readFile, realpath } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { dirname, resolve, relative, sep, isAbsolute } from 'node:path';
import { fileURLToPath } from 'node:url';
import { inspectMedia, cameraServer } from './camera.mjs';
import { installCameraQueue } from './camera-queue.mjs';

export function cameraWebpack(cfg) {
  cfg.module.rules.unshift({
    test: /[\\/]remotion[\\/]dist[\\/]esm[\\/]index\.mjs$/,
    use: [fileURLToPath(new URL('./camera-frame.cjs', import.meta.url))],
  });
  return cfg;
}

// Run in each render page before loading the production bundle. The route
// lives only for this export. Never put it into Webpack's persistent cache.
function install({ asset, first, samples, url }) {
  if (window !== top) return;
  window.__fmCamera = (src, frame, time, fps) => {
    const n = samples[frame - first];
    if (
      src !== (window.remotion_staticBase ?? '') + '/' + asset ||
      n === undefined ||
      !Number.isFinite(time) ||
      Math.abs(frame - time * fps) > 1e-6
    )
      return null;
    return url + n;
  };
  let ahead;
  window.__fmPrefetch = (frame) => {
    const sample = samples[frame - first];
    if (sample === undefined) return;
    const image = new Image();
    ahead = image;
    image.src = url + sample;
    // Speculation cannot satisfy a render handle. Remotion's own Img still
    // awaits the requested sample and handles errors and retries as usual.
    image.decode().catch(() => {});
  };
  window.__fmExpected = (frame) => ahead?.src === url + samples[frame - first];
  window.__fmDisplayed = (f) => {
    const n = samples[f - first];
    return (
      n !== undefined &&
      Array.from(document.images).some((img) => img.src === url + n && img.complete && img.naturalWidth > 0)
    );
  };
}

// One renderer call still waits for every registered delayRender and font
// load. sync-frame.cjs makes the React layout commit part of setFrame().
async function seek(frame, composition, attempt, next) {
  if (!window.__fmSync || !window.__fmDisplayed) throw Error('Camera adapter is missing from this bundle');
  const ready = async () => {
    for (;;) {
      if (window.remotion_cancelledError !== undefined) throw Error(String(window.remotion_cancelledError));
      if (window.remotion_renderReady === true) return;
      await new Promise((resolve) => setTimeout(resolve, 1));
    }
  };
  await ready();
  window.remotion_setFrame(frame, composition, attempt);
  await ready();
  await document.fonts.ready;
  await ready();
  const displayed = window.__fmDisplayed(frame);
  const expected = displayed && window.__fmExpected(frame);
  if (displayed && next !== null) window.__fmPrefetch(next);
  return { displayed, expected };
}

export async function startCamera(o, browser, composition, rendererEntry, stats) {
  const version = JSON.parse(
    await readFile(resolve(dirname(rendererEntry), '../package.json'), 'utf8'),
  ).version;
  if (!['4.0.532', '4.0.539'].includes(version))
    throw Error('Camera streaming supports Remotion 4.0.532 and 4.0.539');
  const load = createRequire(rendererEntry);
  const timeline = load('./seek-to-frame.js');
  const { puppeteerEvaluateWithCatchAndTimeout: evaluate } = load('./puppeteer-evaluate.js');
  const pub = await realpath(resolve(o.project, 'public'));
  const camera = await realpath(resolve(pub, o.streamCamera));
  const name = relative(pub, camera);
  if (!name || name === '..' || name.startsWith('..' + sep) || isAbsolute(name)) {
    throw Error('--stream-camera must be inside the project public folder');
  }
  const asset = name.split(sep).map(encodeURIComponent).join('/');
  const { width, height, fps, durationInFrames } = composition;
  const [first, last] = o.range ?? [0, durationInFrames - 1];
  if (last >= durationInFrames || !Number.isSafeInteger(fps) || fps <= 0)
    throw Error('Invalid camera range or frame rate');
  const plan = { width, height, fps, first, count: last - first + 1, followRemotion: true };
  const opts = { camera, decoder: o.decoder };
  const { bin, clock } = await inspectMedia(load, opts, plan, stats);
  const queue = o.prefetchCamera ? installCameraQueue(load, version, o.workers) : null;
  const source = await cameraServer(bin, opts, plan, clock, o.workers).catch((e) => {
    queue?.restore();
    throw e;
  });
  const init = { asset, url: source.url, first, samples: clock.samples.map((i) => i - source.first) };
  const script = '(' + install.toString() + ')(' + JSON.stringify(init) + ')';
  const launch = browser.newPage;
  const original = timeline.seekToFrame;
  const displayed = new Set();
  stats.camera = { decoder: opts.decoder, frames: 0, version };
  const expected = new Set();
  browser.newPage = async function (options) {
    const page = await launch.call(this, options);
    await page._client().send('Page.addScriptToEvaluateOnNewDocument', { source: script });
    return page;
  };
  timeline.seekToFrame = async ({ page, composition, frame, attempt, timeoutInMilliseconds }) => {
    source.advance(frame);
    const { value } = await evaluate({
      page,
      timeoutInMilliseconds,
      frame,
      args: [frame, composition, attempt, queue?.next(page.pageIndex) ?? null],
      pageFunction: seek,
    });
    if (value.displayed) displayed.add(frame);
    if (value.expected) expected.add(frame);
  };
  return async (completed) => {
    queue?.restore();
    timeline.seekToFrame = original;
    browser.newPage = launch;
    await source.stop();
    stats.camera.frames = displayed.size;
    if (queue) stats.camera.prefetchMatches = expected.size;
    if (completed && !displayed.size)
      throw Error('The selected camera never appeared at its original time in this frame range');
  };
}
