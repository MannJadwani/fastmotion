#!/usr/bin/env node
// Opt-in Remotion graphics pass over a time-aligned camera recording.
// Cache files are explicit inputs, like pre-rendered image sequences.
import { createRequire } from 'node:module';
import { spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { mkdir, mkdtemp, rm, rename, link, readFile, writeFile } from 'node:fs/promises';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { pipeline } from 'node:stream/promises';
import { installCapture } from './capture.mjs';

const root = fileURLToPath(new URL('..', import.meta.url));
const t0 = performance.now();
const elapsed = (t) => (performance.now() - t) / 1000;
const hash = (b) => createHash('sha256').update(b).digest('hex');
const required = (ok, why) => {
  if (!ok) throw Error(why);
};
const argNames = [
  'project',
  'bundle',
  'entry',
  'comp',
  'camera',
  'out',
  'report',
  'frames',
  'workers',
  'crf',
  'audio-from',
  'record',
  'replay',
  'compare-with',
  'props',
  'inserts',
  'preset',
  'hardware-bps',
  'patch',
];
const { values: o } = parseArgs({
  options: {
    ...Object.fromEntries(argNames.map((k) => [k, { type: 'string' }])),
    deduplicate: { type: 'boolean' },
    'graphics-only': { type: 'boolean' },
  },
});
const stats = { captured: 0, cacheHits: 0, overlayBytes: 0, repeated: 0 };

// Evaluated inside Chromium after media and fonts are ready.
function inspectOverlay(dedup) {
  document.body.style.background = 'transparent';
  const stage = document.querySelector('[data-fm-overlay]');
  if (!stage) throw Error('Expected data-fm-overlay on the transparent composition root');
  const cameras = document.querySelectorAll('[data-fm-camera]');
  if (cameras.length > 1) throw Error('Only one camera layer is supported');
  const camera = cameras[0];
  let geometry = [0, 0, 0, 0, 0, 1, 1];
  if (camera) {
    if (!stage.contains(camera)) throw Error('Camera must be inside the overlay root');
    const { x, y, width, height } = camera.getBoundingClientRect();
    const filter = getComputedStyle(camera).filter;
    const match = filter.match(/^grayscale\(([\d.]+)\) brightness\(([\d.]+)\) contrast\(([\d.]+)\)$/);
    if (!match && filter !== 'none') throw Error('Unsupported camera filter');
    for (let p = camera; p; p = p.parentElement) {
      const css = getComputedStyle(p);
      if (css.transform !== 'none') {
        const m = new DOMMatrixReadOnly(css.transform);
        if (!m.is2D || m.a <= 0 || m.d <= 0 || m.b || m.c)
          throw Error('Only positive axis-aligned scaling and translation are supported');
      }
      if (
        css.opacity !== '1' ||
        css.clipPath !== 'none' ||
        css.mixBlendMode !== 'normal' ||
        (p !== camera && css.filter !== 'none')
      )
        throw Error('Unsupported effect on camera or parent');
      if (p === stage) break;
    }
    geometry = [x, y, width, height, ...(match ? match.slice(1).map(Number) : [0, 1, 1])];
  }
  const inserts = document.querySelectorAll('[data-fm-inset]');
  if (inserts.length > 1) throw Error('Only one active inset is supported');
  if (inserts.length) {
    const node = inserts[0];
    const { x, y, width, height } = node.getBoundingClientRect();
    const [index, seconds, position, opacity] = JSON.parse(node.dataset.fmInset);
    if (
      !stage.contains(node) ||
      !Number.isInteger(index) ||
      index < 1 ||
      seconds < 0 ||
      position < 0 ||
      position > 1 ||
      opacity < 0 ||
      opacity > 1 ||
      width <= 0 ||
      height <= 0
    )
      throw Error('Invalid inset');
    geometry.push(index, seconds, x, y, width, height, position, opacity);
  }
  // Only immutable local artwork and deterministic inline styles are eligible.
  // Never infer equality from similar pixels or from matching frame numbers.
  let key = null;
  if (
    dedup &&
    document.fonts.status === 'loaded' &&
    !document.getAnimations().length &&
    !document.querySelector(
      'video,canvas,iframe,object,embed,animate,animateTransform,animateMotion,set,input,textarea',
    ) &&
    [...document.images].every((im) => im.complete && /\.(png|jpe?g)$/i.test(im.currentSrc))
  ) {
    const clone = stage.cloneNode(true);
    for (const el of clone.querySelectorAll('[data-fm-inset]')) el.removeAttribute('data-fm-inset');
    key = clone.outerHTML + document.head.innerHTML;
  }
  return { geometry, key };
}

function installOverlay(load) {
  const mod = load('./take-frame.js'),
    original = mod.takeFrame;
  const evaluate = load('./puppeteer-evaluate.js').puppeteerEvaluateWithCatchAndTimeout;
  const cache = new Map();
  mod.takeFrame = async (options) => {
    if (options.imageFormat === 'none') return original(options);
    const {
      value: { geometry, key },
    } = await evaluate({
      page: options.freePage,
      frame: null,
      timeoutInMilliseconds: options.timeoutInMilliseconds,
      pageFunction: inspectOverlay,
      args: [!!o.deduplicate],
    });
    const id = key === null ? null : hash(key);
    let promise = cache.get(id);
    if (!promise) {
      stats.captured++;
      promise = original(options);
      if (id) {
        cache.set(id, promise);
        if (cache.size > 12) cache.delete(cache.keys().next().value);
        promise.catch(() => cache.delete(id));
      }
    } else stats.cacheHits++;
    const png = await promise;
    // Give each frame a separate descriptor even if the PNG is shared.
    const buffer = png.subarray();
    buffer.geometry = geometry;
    return buffer;
  };
  return () => {
    mod.takeFrame = original;
    cache.clear();
  };
}

function launch(file, args, stdio, env = process.env) {
  const proc = spawn(file, args, { stdio, env });
  const done = new Promise((ok, fail) => {
    proc.once('error', fail);
    proc.once('close', (code, signal) =>
      code === 0 ? ok() : fail(Error(file + ' exited ' + (signal || code))),
    );
  });
  done.catch(() => {});
  return { proc, done };
}

function encoder(load, plan, file) {
  const bin = load('./compositor/get-executable-path.js').getExecutablePath({
    type: 'ffmpeg',
    logLevel: 'error',
    indent: false,
    binariesDirectory: null,
  });
  const { width, height, fps, first, count } = plan;
  const env = { ...process.env };
  delete env.FM_HW_MOVIE;
  delete env.FM_HW_BPS;
  if (o['hardware-bps']) {
    env.FM_HW_MOVIE = file;
    env.FM_HW_BPS = o['hardware-bps'];
  }
  const hw = launch(
    join(root, '.build/hybrid'),
    [o.camera, width, height, fps, first, count, ...o.inserts].map(String),
    ['pipe', o['hardware-bps'] ? 'ignore' : 'pipe', 'inherit'],
    env,
  );
  const ff = o['hardware-bps']
    ? null
    : launch(
        bin,
        [
          '-nostdin',
          '-v',
          'error',
          '-n',
          '-r',
          String(fps),
          '-f',
          'image2pipe',
          '-s',
          width + 'x' + height,
          '-vcodec',
          'mjpeg',
          '-i',
          '-',
          '-an',
          '-c:v',
          'libx264',
          ...(o.preset !== 'fast' ? [] : ['-x264-params', 'ref=1:rc-lookahead=40:weightp=2']),
          '-pix_fmt',
          'yuv420p',
          '-crf',
          String(o.crf ?? 16),
          '-preset',
          o.preset ?? 'medium',
          '-video_track_timescale',
          '90000',
          file,
        ],
        ['pipe', 'ignore', 'inherit'],
        { ...process.env, DYLD_LIBRARY_PATH: dirname(bin) },
      );
  const pipe = ff ? pipeline(hw.proc.stdout, ff.proc.stdin) : Promise.resolve();
  const done = Promise.all([hw.done, ff?.done, pipe]);
  let fault;
  done.catch((e) => {
    fault = e;
    hw.proc.kill();
  });
  const input = hw.proc.stdin;
  input.on('error', (e) => {
    fault = e;
  });
  return {
    async send(geometry, png) {
      if (fault) throw fault;
      const header = Buffer.alloc(o.inserts.length ? 64 : 32);
      header.writeUInt32LE(png?.length ?? 0);
      geometry.forEach((x, i) => (i === 7 ? header.writeUInt32LE(x, 32) : header.writeFloatLE(x, 4 + 4 * i)));
      for (const b of png ? [header, png] : [header]) {
        if (input.destroyed) throw fault ?? Error('Closed compositor input');
        if (!input.write(b))
          await new Promise((ok, fail) => {
            const cleanup = () => {
              input.off('drain', flush);
              input.off('close', closed);
            };
            const flush = () => {
              cleanup();
              ok();
            };
            const closed = () => {
              cleanup();
              fail(fault ?? Error('Compositor closed'));
            };
            input.once('drain', flush);
            input.once('close', closed);
          });
      }
    },
    async finish() {
      input.end();
      await done;
    },
    async cancel() {
      hw.proc.kill();
      ff?.proc.kill();
      await Promise.allSettled([hw.done, ff?.done, pipe]);
    },
  };
}

async function run() {
  required(
    o.project && o.comp && (o.bundle || o.entry || o.replay),
    'Provide --project, --comp and --entry, --bundle or --replay',
  );
  required(
    !o.replay || (!o.record && !o.entry && !o.bundle && !o.frames && !o.props),
    'Replay uses the recorded range, props and artwork',
  );
  required(
    o['graphics-only']
      ? o.record && !o.out && !o['audio-from'] && !o['compare-with'] && !o['hardware-bps']
      : o.camera && o.out?.endsWith('.mp4'),
    'Supply --camera and --out, or --graphics-only and --record',
  );
  required(!o.frames || /^\d+-\d+$/.test(o.frames), 'Use --frames FIRST-LAST');
  required(!o['audio-from'] || !o.frames, 'Audio copy requires a full export');
  for (const k of [
    'project',
    'out',
    'entry',
    'bundle',
    'record',
    'replay',
    'patch',
    'report',
    'camera',
    'audio-from',
    'compare-with',
  ]) {
    if (o[k]) o[k] = resolve(k === 'entry' ? o.project : '.', o[k]);
  }
  for (const f of [o.out, o.report, o.record].filter(Boolean))
    required(!existsSync(f), 'Output already exists: ' + f);
  o.inserts = o.inserts ? JSON.parse(o.inserts) : [];
  required(
    Array.isArray(o.inserts) &&
      o.inserts.length <= 16 &&
      o.inserts.every((s) => typeof s === 'string' && existsSync(s)),
    'Expected --inserts as a JSON array of local paths',
  );
  o.inserts = o.inserts.map((s) => resolve(s));
  required(!o.preset || ['fast', 'medium'].includes(o.preset), 'Invalid x264 preset');
  required(!o.crf || (/^\d+$/.test(o.crf) && Number(o.crf) <= 51), 'Invalid CRF');
  required(
    !o['hardware-bps'] || (!o.crf && !o.preset && /^\d{6,9}$/.test(o['hardware-bps'])),
    'Hardware mode requires bits per second and no x264 flags',
  );
  required(!o.patch || o.replay, 'Use --patch only with --replay');
  const workers = Number(o.workers ?? 6);
  required(Number.isInteger(workers) && workers >= 1 && workers <= 12, 'Invalid workers');
  const projectRequire = createRequire(join(o.project, 'package.json'));
  const cli = createRequire(projectRequire.resolve('@remotion/cli'));
  const rendererEntry = cli.resolve('@remotion/renderer');
  const { openBrowser, selectComposition, renderFrames } = cli('@remotion/renderer');
  const load = createRequire(rendererEntry);
  const dest = dirname(o.out ?? o.record);
  await mkdir(dest, { recursive: true });
  const work = await mkdtemp(join(dest, '.hybrid-'));
  let hooks, browser, restore, stream, record;
  Object.assign(stats, {
    replay: !!o.replay,
    workers: o.replay ? 0 : workers,
    graphicsOnly: !!o['graphics-only'],
    encoder: o['graphics-only']
      ? null
      : o['hardware-bps']
        ? { bps: Number(o['hardware-bps']) }
        : { preset: o.preset ?? 'medium', crf: Number(o.crf ?? 16) },
  });
  const file = join(work, 'picture.mp4');
  const cwd = process.cwd();
  try {
    process.chdir(o.project);
    let plan, job;
    if (o.replay) {
      plan = JSON.parse(await readFile(join(o.replay, 'manifest.json'), 'utf8'));
      required(
        plan.version === 1 &&
          plan.insertCount === o.inserts.length &&
          plan.comp === o.comp &&
          plan.count === plan.frames.length,
        'Wrong overlay manifest',
      );
    } else {
      hooks = installCapture({ rendererEntry, concurrency: workers });
      required(hooks.stats.active, hooks.stats.reason);
      restore = installOverlay(load);
      const opts = { chromiumOptions: { gl: 'angle' }, logLevel: 'error', timeoutInMilliseconds: 120000 };
      const serveUrl =
        o.bundle ??
        (await cli('@remotion/bundler').bundle({
          rootDir: o.project,
          entryPoint: o.entry,
          publicDir: join(o.project, 'public'),
          symlinkPublicDir: true,
          outDir: join(work, 'bundle'),
          enableCaching: true,
        }));
      browser = await openBrowser('chrome', opts);
      const common = {
        ...opts,
        serveUrl,
        puppeteerInstance: browser,
        inputProps: JSON.parse(o.props ?? '{}'),
      };
      const c = await selectComposition({ ...common, id: o.comp });
      const [first, last] = o.frames ? o.frames.split('-').map(Number) : [0, c.durationInFrames - 1];
      required(first <= last && last < c.durationInFrames, 'Invalid frame range');
      plan = {
        version: 1,
        insertCount: o.inserts.length,
        comp: o.comp,
        width: c.width,
        height: c.height,
        fps: c.fps,
        first,
        count: last - first + 1,
        duration: c.durationInFrames,
        frames: [],
      };
      job = {
        ...common,
        composition: c,
        frameRange: [first, last],
        concurrency: workers,
        muted: true,
        offthreadVideoThreads: 2,
        imageFormat: 'png',
        outputDir: null,
      };
    }
    const { first, count, fps, width, height } = plan;
    required(
      [first, count, width, height, fps].every(Number.isSafeInteger) &&
        first >= 0 &&
        count > 0 &&
        width > 0 &&
        height > 0 &&
        fps > 0,
      'Invalid overlay dimensions or fps',
    );
    required(
      !o['audio-from'] || (first === 0 && count === plan.duration),
      'Audio copy requires a full export',
    );
    if (o.report) await mkdir(dirname(o.report), { recursive: true });
    if (o.record) {
      await mkdir(dirname(o.record), { recursive: true });
      record = await mkdtemp(join(dirname(o.record), '.hybrid-record-'));
    }
    stats.setupSeconds = elapsed(t0);
    const t = performance.now();
    if (!o['graphics-only']) stream = encoder(load, plan, file);
    let previous,
      next = first;
    const saved = new Set();
    async function send(frame, geometry, id, png) {
      required(
        frame === next &&
          Array.isArray(geometry) &&
          geometry.every(Number.isFinite) &&
          (geometry.length === 7 ||
            (geometry.length === 15 &&
              Number.isInteger(geometry[7]) &&
              geometry[7] > 0 &&
              geometry[7] <= o.inserts.length)),
        'Invalid camera geometry or frame order',
      );
      const repeat = previous === id;
      if (repeat) stats.repeated++;
      else stats.overlayBytes += png.length;
      if (o.record) {
        if (!saved.has(id)) {
          await writeFile(join(record, id + '.png'), png, { flag: 'wx' });
          saved.add(id);
        }
        plan.frames.push({ geometry, id });
      }
      if (stream) await stream.send(geometry, repeat ? null : png);
      previous = id;
      next++;
    }
    if (o.replay) {
      let change = null;
      if (o.patch) {
        change = JSON.parse(await readFile(join(o.patch, 'manifest.json'), 'utf8'));
        required(
          ['version', 'width', 'height', 'fps', 'duration', 'comp', 'insertCount'].every(
            (k) => plan[k] === change[k],
          ) &&
            change.first >= first &&
            change.count > 0 &&
            change.frames.length === change.count &&
            change.first + change.count <= first + count,
          'Incompatible overlay patch',
        );
        stats.patched = change.count;
      }
      for (const original of plan.frames) {
        const changed = change && next >= change.first && next < change.first + change.count;
        const { geometry, id } = changed ? change.frames[next - change.first] : original;
        required(/^[0-9a-f]{64}$/.test(id), 'Invalid overlay key');
        const png = id === previous ? null : await readFile(join(changed ? o.patch : o.replay, id + '.png'));
        if (png) required(hash(png) === id, 'Damaged overlay');
        await send(next, geometry, id, png);
      }
    } else {
      // Allow workers to finish out of order but bound buffered graphics.
      const pending = new Map(),
        waiting = new Set();
      const { cancelSignal, cancel } = cli('@remotion/renderer').makeCancelSignal();
      let tail = Promise.resolve();
      const onFrameBuffer = (buffer, frame) => {
        required(frame >= next && !pending.has(frame), 'Duplicate overlay frame');
        pending.set(frame, buffer);
        tail = tail.then(async () => {
          while (pending.has(next)) {
            const b = pending.get(next);
            await send(next, b.geometry, hash(b), b);
            pending.delete(next - 1);
            if (pending.size <= workers) {
              for (const resume of waiting) resume();
              waiting.clear();
            }
          }
        });
        tail.catch(() => {
          cancel();
          for (const resume of waiting) resume();
        });
        if (pending.size > 2 * workers) {
          const drained = new Promise((resolve) => waiting.add(resolve));
          return tail.then(() => drained);
        }
        return tail;
      };
      try {
        await renderFrames({ ...job, onFrameBuffer, cancelSignal });
      } catch (e) {
        cancel();
        throw e;
      }
      await tail;
      stats.media = hooks.stats;
    }
    required(next === first + count, 'Missing graphics frames');
    stats.submitSeconds = elapsed(t);
    if (stream) await stream.finish();
    stats.pictureSeconds = elapsed(t);
    if (o.record) await writeFile(join(record, 'manifest.json'), JSON.stringify(plan), { flag: 'wx' });
    if (browser) {
      await browser.close({ silent: true });
      browser = null;
    }
    let movie = file;
    if (o['audio-from']) {
      movie = join(work, 'complete.mp4');
      await launch(
        'ffmpeg',
        [
          '-nostdin',
          '-n',
          '-v',
          'error',
          '-i',
          file,
          '-i',
          o['audio-from'],
          '-map',
          '0:v:0',
          '-map',
          '1:a:0',
          '-c',
          'copy',
          '-movflags',
          '+faststart',
          movie,
        ],
        'inherit',
      ).done;
    }
    Object.assign(stats, { first, count, fps, width, height, totalSeconds: elapsed(t0) });
    if (o['compare-with']) {
      const diff = join(work, 'comparison.json');
      const check = spawn(
        'python3',
        [join(root, 'tools/compare.py'), o['compare-with'], movie, '--max-pts-ms', '0', '--output', diff],
        { stdio: ['ignore', 'ignore', 'inherit'] },
      );
      const code = await new Promise((ok, fail) => {
        check.once('error', fail);
        check.once('close', ok);
      });
      required(code === 0 || code === 1, 'Quality check failed to run');
      stats.comparison = JSON.parse(await readFile(diff, 'utf8'));
      if (!stats.comparison.passed) process.exitCode = 1;
    }
    if (record) {
      await rename(record, o.record);
      record = null;
    }
    if (o.out) await link(movie, o.out);
    const report = JSON.stringify(stats, null, 2);
    if (o.report) await writeFile(o.report, report, { flag: 'wx' });
    console.log(report);
  } finally {
    if (stream) await stream.cancel();
    if (browser) await browser.close({ silent: true });
    restore?.();
    await hooks?.restore();
    process.chdir(cwd);
    if (record) await rm(record, { recursive: true, force: true });
    await rm(work, { recursive: true, force: true });
  }
}
process.env.REMOTION_TELEMETRY_DISABLED = '1';
process.env.npm_config_offline = 'true';
run().catch((e) => {
  console.error(e);
  process.exit(2);
});
