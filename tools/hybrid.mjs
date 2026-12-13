#!/usr/bin/env node
// Opt-in Remotion graphics pass over a time-aligned camera recording.
// Cache files are explicit inputs, like pre-rendered image sequences.
import { crc32 } from 'node:zlib';
import { createRequire } from 'node:module';
import { spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { mkdir, mkdtemp, rm, rename, link, readFile, writeFile, readdir, realpath } from 'node:fs/promises';
import { basename, dirname, join, resolve, relative, isAbsolute, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { pipeline } from 'node:stream/promises';
import { installCapture } from './capture.mjs';
import { hardwareEncoder, hardwareFilter } from './hardware-encoder.mjs';
import { graphicsPool, graphicsShell, holdOverlay } from './graphics-pool.mjs';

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
  'painter',
  'decoder',
  'slots',
  'decode-ahead',
  'font-dir',
  'chrome',
];
const { values: o } = parseArgs({
  options: {
    ...Object.fromEntries(argNames.map((k) => [k, { type: 'string' }])),
    'sync-frame': { type: 'boolean' },
    'auto-layers': { type: 'boolean' },
    rspack: { type: 'boolean' },
    scene: { type: 'boolean' },
    'shared-output': { type: 'boolean' },
    'shared-graphics': { type: 'boolean' },
    'assume-bt709': { type: 'boolean' },
    'browser-gradient': { type: 'boolean' },
    'no-reuse': { type: 'boolean' },
    'single-ref': { type: 'boolean' },
    layers: { type: 'boolean' },
    regions: { type: 'boolean' },
    deduplicate: { type: 'boolean' },
    'graphics-only': { type: 'boolean' },
  },
});
const timings = {};
function sample(name, start) {
  const t = (timings[name] ??= { count: 0, ms: 0 });
  t.count++;
  t.ms += performance.now() - start;
}
const stats = {
  timings,
  syncFrame: !!o['sync-frame'],
  layerCaptures: 0,
  layerFrames: 0,
  layerBytes: 0,
  cropped: 0,
  capturedPixels: 0,
  fullPixels: 0,
  captured: 0,
  cacheHits: 0,
  overlayBytes: 0,
  repeated: 0,
};

// Evaluated inside Chromium after media and fonts are ready.
async function inspectOverlay(dedup, regions, seek) {
  if (seek) {
    if (!window.__fmSync) throw Error('Synchronous frame adapter missing');
    const ready = async () => {
      while (window.remotion_renderReady !== true) {
        if (window.remotion_cancelledError !== undefined) throw Error(String(window.remotion_cancelledError));
        await new Promise((resolve) => setTimeout(resolve, 1));
      }
      if (window.remotion_cancelledError !== undefined) throw Error(String(window.remotion_cancelledError));
    };
    await ready();
    window.remotion_setFrame(...seek);
    await ready();
    await document.fonts.ready;
    await ready();
  }
  document.body.style.background = 'transparent';
  window.__fmExtractStack?.();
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
  const layers = document.querySelectorAll('[data-fm-layer]');
  let layer = null;
  if (layers.length) {
    const node = layers[0];
    if (layers.length !== 1 || node.parentElement !== stage || node !== stage.lastElementChild)
      throw Error('Use a single topmost layer directly inside the stage');
    const css = getComputedStyle(node),
      rootStyle = getComputedStyle(stage);
    if (
      css.position !== 'absolute' ||
      css.transform !== 'none' ||
      css.opacity !== '1' ||
      css.mixBlendMode !== 'normal' ||
      rootStyle.backgroundImage !== 'none' ||
      rootStyle.backgroundColor !== 'rgba(0, 0, 0, 0)' ||
      [...stage.childNodes].some((n) => n.nodeType === 3 && n.textContent.trim()) ||
      rootStyle.opacity !== '1' ||
      rootStyle.filter !== 'none' ||
      rootStyle.transform !== 'none' ||
      node.querySelector('video,canvas,iframe,animate,animateMotion,animateTransform') ||
      node.getAnimations({ subtree: true }).length
    )
      throw Error('Layer needs static, absolutely positioned artwork on a transparent stage');
    const pose = JSON.parse(node.dataset.fmLayer);
    if (
      !Array.isArray(pose) ||
      pose.length !== 5 ||
      !pose.every(Number.isFinite) ||
      pose[4] < 0 ||
      pose[4] > 1
    )
      throw Error('Invalid motion track');
    let style = document.getElementById('fm-isolation');
    if (!style) {
      style = document.createElement('style');
      style.id = 'fm-isolation';
      style.textContent = '[data-fm-layer],[data-fm-layer] *{visibility:hidden!important}';
      document.head.appendChild(style);
    }
    const r = node.getBoundingClientRect();
    if (!r.width || !r.height || r.left < 0 || r.top < 0 || r.right > innerWidth || r.bottom > innerHeight)
      throw Error('Untransformed artwork needs to fit the stage');
    const art = node.cloneNode(true);
    art.removeAttribute('data-fm-layer');
    if (window.__fmExtractStack) {
      // These are applied once at blend time, independently of the artwork.
      art.style.removeProperty('transform');
      art.style.removeProperty('opacity');
    }
    const x = Math.max(0, Math.floor(r.left) - 96),
      y = Math.max(0, Math.floor(r.top) - 96);
    layer = {
      key:
        art.outerHTML +
        document.head.innerHTML +
        JSON.stringify(r.toJSON()) +
        (window.__fmExtractStack ? stage.getAttribute('style') + stage.className : ''),
      pose: [...pose.slice(0, 4), r.left + r.width / 2, r.top + r.height / 2, pose[4]],
      clip: {
        x,
        y,
        width: Math.min(innerWidth, Math.ceil(r.right) + 96) - x,
        height: Math.min(innerHeight, Math.ceil(r.bottom) + 96) - y,
      },
    };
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
    // Native camera motion changes geometry, not the empty placeholder's pixels.
    if (seek && camera && !camera.hasChildNodes()) {
      const marker = clone.querySelector('[data-fm-camera]');
      marker.style.removeProperty('transform');
      marker.style.removeProperty('filter');
    }
    clone.querySelector('[data-fm-layer]')?.remove();
    key = clone.outerHTML + document.head.innerHTML;
  }
  // Capture all painted elements together. Each image is independent so a
  // disappearing caption, a seek or an out-of-order worker cannot leave trails.
  function bounds() {
    const w = innerWidth,
      h = innerHeight;
    let left = w,
      top = h,
      right = 0,
      bottom = 0;
    for (const node of [stage, ...stage.querySelectorAll('*')]) {
      if (node === camera || node.hasAttribute('data-fm-inset') || node.ownerSVGElement) continue;
      const css = getComputedStyle(node);
      if (css.display === 'none' || css.visibility === 'hidden') continue;
      if (
        css.backdropFilter !== 'none' ||
        css.filter !== 'none' ||
        css.boxShadow !== 'none' ||
        css.outlineStyle !== 'none' ||
        css.mixBlendMode !== 'normal' ||
        css.display === 'list-item' ||
        ['::before', '::after'].some((k) => !['none', 'normal'].includes(getComputedStyle(node, k).content))
      )
        return null;
      if (
        ['DIV', 'SPAN', 'SECTION', 'P'].includes(node.tagName) &&
        css.backgroundColor === 'rgba(0, 0, 0, 0)' &&
        css.backgroundImage === 'none' &&
        ![css.borderLeftWidth, css.borderRightWidth, css.borderTopWidth, css.borderBottomWidth].some(
          parseFloat,
        ) &&
        ![...node.childNodes].some((n) => n.nodeType === 3 && n.textContent.trim())
      )
        continue;
      const r = node.getBoundingClientRect();
      if (!r.width || !r.height) continue;
      if (node.tagName === 'svg' && css.overflow === 'visible') return null;
      const pad = 64;
      left = Math.min(left, Math.floor(r.left) - pad);
      top = Math.min(top, Math.floor(r.top) - pad);
      right = Math.max(right, Math.ceil(r.right) + pad);
      bottom = Math.max(bottom, Math.ceil(r.bottom) + pad);
      if (left <= 0 && top <= 0 && right >= w && bottom >= h) return null;
    }
    const x = Math.max(0, left),
      y = Math.max(0, top);
    const width = Math.min(w, right) - x,
      height = Math.min(h, bottom) - y;
    if (width <= 0 || height <= 0) {
      // Empty overlays share a single transparent texel. In particular,
      // unused filter definitions and a moving camera can change the DOM.
      if (key !== null) key = 'empty';
      return { x: 0, y: 0, width: 1, height: 1 };
    }
    return width * height < w * h * 0.85 ? { x, y, width, height } : null;
  }
  return { geometry, key, layer, region: regions ? bounds() : null };
}

// PNG oFFs stores the crop origin in pixels. It is covered by the cache hash.
function positionPNG(png, { x, y, width, height }) {
  required(png.readUInt32BE(16) === width && png.readUInt32BE(20) === height, 'Unexpected capture size');
  const chunk = Buffer.alloc(21);
  chunk.writeUInt32BE(9);
  chunk.write('oFFs', 4);
  chunk.writeUInt32BE(x, 8);
  chunk.writeUInt32BE(y, 12);
  chunk.writeUInt32BE(crc32(chunk.subarray(4, 17)), 17);
  return Buffer.concat([png.subarray(0, 33), chunk, png.subarray(33)]);
}

function installOverlay(load, graphics) {
  const initialized = new WeakSet();
  async function capture({ freePage: page, width, height }, region, usePool = false) {
    const clip = region ?? { x: 0, y: 0, width, height };
    stats.fullPixels += width * height;
    stats.capturedPixels += clip.width * clip.height;
    if (region) stats.cropped++;
    return page.screenshotTaskQueue.postTask(async () => {
      const client = page._client();
      if (!initialized.has(client)) {
        await client.send('Emulation.setDefaultBackgroundColorOverride', {
          color: { r: 0, g: 0, b: 0, a: 0 },
        });
        initialized.add(client);
      }
      if (usePool) return graphics().capture(client, clip);
      const { value } = await client.send('Page.captureScreenshot', {
        format: 'png',
        clip: { ...clip, scale: 1 },
        captureBeyondViewport: true,
        optimizeForSpeed: true,
        fromSurface: true,
      });
      const png = Buffer.from(value.data, 'base64');
      return region ? positionPNG(png, region) : png;
    });
  }
  const mod = load('./take-frame.js'),
    original = mod.takeFrame;
  const evaluate = load('./puppeteer-evaluate.js').puppeteerEvaluateWithCatchAndTimeout;
  const seekModule = load('./seek-to-frame.js');
  const originalSeek = seekModule.seekToFrame;
  const prepared = new WeakMap();
  seekModule.seekToFrame = async (options) => {
    const start = performance.now();
    if (!o['sync-frame']) {
      await originalSeek(options);
      sample('seek', start);
      return;
    }
    const { page, frame, composition, attempt, timeoutInMilliseconds } = options;
    const { value } = await evaluate({
      page,
      frame,
      timeoutInMilliseconds,
      pageFunction: inspectOverlay,
      args: [!!o.deduplicate, !!o.regions, [frame, composition, attempt]],
    });
    prepared.set(page, value);
    sample('seekAndInspect', start);
  };
  const cache = new Map(),
    artCache = new Map();
  async function isolate(options, enabled) {
    await evaluate({
      page: options.freePage,
      frame: null,
      timeoutInMilliseconds: options.timeoutInMilliseconds,
      args: [enabled],
      pageFunction: (on) => {
        document.getElementById('fm-isolation').textContent = on
          ? '[data-fm-overlay] > :not([data-fm-layer]),[data-fm-overlay] > :not([data-fm-layer]) *{visibility:hidden!important}'
          : '[data-fm-layer],[data-fm-layer] *{visibility:hidden!important}';
      },
    });
  }
  async function layerImage(options, layer) {
    stats.layerCaptures++;
    await isolate(options, true);
    try {
      const start = performance.now();
      const png = await capture(options, layer.clip, !!graphics());
      sample('layerScreenshot', start);
      if (!graphics()) stats.layerBytes += png.length;
      return png;
    } finally {
      await isolate(options, false);
    }
  }
  mod.takeFrame = async (options) => {
    if (options.imageFormat === 'none') return original(options);
    const start = performance.now();
    const { geometry, key, region, layer } =
      prepared.get(options.freePage) ??
      (
        await evaluate({
          page: options.freePage,
          frame: null,
          timeoutInMilliseconds: options.timeoutInMilliseconds,
          pageFunction: inspectOverlay,
          args: [!!o.deduplicate, !!o.regions, null],
        })
      ).value;
    prepared.delete(options.freePage);
    if (!o['sync-frame']) sample('inspect', start);
    if (stats.autoLayers) {
      if (geometry[2] > 0) stats.cameraFrames++;
      if (geometry[7]) stats.insertFrames++;
    }
    const id = key === null ? null : hash(key);
    const pool = graphics();
    const held = holdOverlay(
      cache,
      id,
      async () => {
        stats.captured++;
        const started = performance.now();
        const result = await capture(options, region, !!pool);
        sample('screenshot', started);
        return result;
      },
      pool?.evict,
      pool ? pool.limit : 12,
    );
    if (held.hit) stats.cacheHits++;
    const buffer = (await held.picture).subarray();
    buffer.releaseOverlay = held.release;
    buffer.geometry = geometry;
    if (layer) {
      required(o.layers, 'Use --layers for data-fm-layer');
      stats.layerFrames++;
      const key = hash(layer.key);
      const art = holdOverlay(
        artCache,
        key,
        () => layerImage(options, layer),
        pool?.evict,
        pool ? Math.min(8, pool.limit) : 24,
      );
      const data = await art.picture;
      buffer.layer = { png: data, id: hash(data), pose: layer.pose };
      buffer.releaseOverlay = () => {
        held.release();
        art.release();
      };
    }
    return buffer;
  };
  return () => {
    seekModule.seekToFrame = originalSeek;
    mod.takeFrame = original;
    cache.clear();
    artCache.clear();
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
  const shared = !!o['shared-output'];
  const raw = !!o['shared-graphics'];
  const direct = !!o['hardware-bps'] && !shared;
  const hardware = !!o['hardware-bps'] && shared;
  if (raw) env.FM_GRAPHICS_POOL = dirname(file);
  else delete env.FM_GRAPHICS_POOL;
  if (shared) env.FM_POOL = dirname(file);
  else delete env.FM_POOL;
  env.FM_SHADE = plan.timed && plan.shade ? JSON.stringify(plan.shade) : '';
  env.FM_TIMED_CAMERA = plan.timed ? '1' : '0';
  env.FM_MEDIA_COVER = plan.mediaCover ? '1' : '0';
  env.FM_AUTO_LAYERS = o['auto-layers'] ? '1' : '0';
  env.FM_ASSUME_709 = plan.assume709 ? '1' : '0';
  env.FM_SLOTS = String(o.slots ?? 8);
  env.FM_STATS = join(dirname(file), 'decoder.json');
  env.FM_DECODE_AHEAD = o['decode-ahead'] ?? '0';
  env.FM_LAYERS = plan.version === 2 ? '1' : '0';
  delete env.FM_HW_MOVIE;
  delete env.FM_HW_BPS;
  if (direct) {
    env.FM_HW_MOVIE = file;
    env.FM_HW_BPS = o['hardware-bps'];
  }
  const hw = launch(
    join(root, '.build/hybrid'),
    [o.camera, width, height, fps, first, count, ...o.inserts].map(String),
    ['pipe', direct ? 'ignore' : 'pipe', 'inherit', shared ? 'pipe' : 'ignore', raw ? 'pipe' : 'ignore'],
    env,
  );
  const ff = direct
    ? null
    : launch(
        bin,
        [
          '-nostdin',
          '-v',
          'error',
          '-n',
          ...(shared
            ? [
                '-xerror',
                '-nofind_stream_info',
                '-threads:v',
                '1',
                '-f',
                'remotionshm',
                '-video_size',
                width + 'x' + height,
                '-framerate',
                fps + '/1',
                '-control_fd',
                '0',
                '-ack_fd',
                '1',
                '-pool_dir',
                dirname(file),
                '-i',
                'remotion',
                '-vf',
                hardware ? hardwareFilter : 'copy',
                '-fps_mode',
                'passthrough',
              ]
            : [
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
              ]),
          '-an',
          '-c:v',
          ...(hardware
            ? hardwareEncoder(o['hardware-bps'])
            : [
                'libx264',
                ...(o.preset !== 'fast'
                  ? o['single-ref']
                    ? ['-x264-params', 'ref=1']
                    : []
                  : ['-x264-params', 'ref=1:rc-lookahead=40:weightp=2']),
                '-crf',
                String(o.crf ?? 16),
                '-preset',
                o.preset ?? 'medium',
              ]),
          '-pix_fmt',
          'yuv420p',
          '-video_track_timescale',
          '90000',
          file,
        ],
        ['pipe', shared ? 'pipe' : 'ignore', 'inherit'],
        { ...process.env, DYLD_LIBRARY_PATH: dirname(bin) },
      );
  const pipe = ff ? pipeline(hw.proc.stdout, ff.proc.stdin) : Promise.resolve();
  // The helper closes descriptor 3 after its last expected ACK, before
  // FFmpeg finishes the trailer. Also signal EOF if FFmpeg stops early.
  const feedback = shared
    ? pipeline(ff.proc.stdout, hw.proc.stdio[3], { end: false }).finally(() => hw.proc.stdio[3].end())
    : Promise.resolve();
  const done = Promise.all([hw.done, ff?.done, pipe, feedback]);
  let fault;
  done.catch((e) => {
    fault = e;
    hw.proc.kill();
    ff?.proc.kill();
  });
  const input = hw.proc.stdin;
  input.on('error', (e) => {
    fault = e;
  });
  return {
    graphics: raw ? graphicsPool(hw.proc, dirname(file), plan, o.inserts.length, stats) : null,
    async send(geometry, png, layer) {
      if (fault) throw fault;
      const header = Buffer.alloc(o.inserts.length ? 64 : 32);
      header.writeUInt32LE(png?.length ?? 0);
      geometry.forEach((x, i) => (i === 7 ? header.writeUInt32LE(x, 32) : header.writeFloatLE(x, 4 + 4 * i)));
      const packets = png ? [header, png] : [header];
      if (plan.version === 2) {
        const meta = Buffer.alloc(32);
        meta.writeUInt32LE(layer?.png?.length ?? 0);
        layer?.pose.forEach((v, i) => meta.writeFloatLE(v, 4 + i * 4));
        packets.push(meta);
        if (layer?.png) packets.push(layer.png);
      }
      // While awaiting drain, a tab may publish another shared surface.
      // Keep each frame atomic relative to the upload and release messages.
      for (const b of raw ? [Buffer.concat(packets)] : packets) {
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
      if (existsSync(env.FM_STATS)) stats.native = JSON.parse(await readFile(env.FM_STATS, 'utf8'));
    },
    async cancel() {
      hw.proc.kill();
      ff?.proc.kill();
      await Promise.allSettled([hw.done, ff?.done, pipe, feedback]);
    },
  };
}

async function automaticSources() {
  const pub = await realpath(join(o.project, 'public'));
  const camera = await realpath(o.camera);
  if (!o.inserts.length) {
    const files = await readdir(pub, { recursive: true, withFileTypes: true });
    o.inserts = files
      .filter((f) => f.isFile() && /\.mp4$/i.test(f.name))
      .map((f) => join(f.parentPath, f.name))
      .filter((f) => f !== camera)
      .sort();
  }
  required(o.inserts.length <= 16, 'Choose up to 16 local cutaways with --inserts');
  const files = [];
  for (const f of [camera, ...o.inserts]) {
    const path = relative(pub, await realpath(f));
    required(
      path && path !== '..' && !path.startsWith('..' + sep) && !isAbsolute(path),
      'Automatic video sources must be local files in public',
    );
    const name = path.split(sep).map(encodeURIComponent).join('/');
    required(!files.includes(name), 'Duplicate camera or insert');
    files.push(name);
  }
  return files;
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
    'font-dir',
    'chrome',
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
    o['hardware-bps'] === undefined ||
      (!o.crf &&
        !o.preset &&
        !o['single-ref'] &&
        /^[1-9]\d{5,8}$/.test(o['hardware-bps']) &&
        Number(o['hardware-bps']) <= 300_000_000),
    'Hardware mode needs 100000 to 300000000 bits per second and no x264 flags',
  );
  let files;
  if (o['auto-layers']) {
    required(
      !o.scene && o.entry && o.camera && !o.replay && !o.bundle,
      '--auto-layers needs the original entry and a camera',
    );
    o['sync-frame'] = true;
    files = await automaticSources();
    stats.autoLayers = true;
    stats.syncFrame = true;
    stats.cameraFrames = 0;
    stats.insertFrames = 0;
  }
  required(!o['sync-frame'] || (o.entry && !o.bundle && !o.replay), '--sync-frame requires --entry');
  required(!o.patch || o.replay, 'Use --patch only with --replay');
  required(
    !o['shared-graphics'] || (!o.replay && !o.scene && !o.record && !o['graphics-only']),
    'Use --shared-graphics with a fresh Metal export without recording',
  );
  if (o.rspack) {
    required(o.entry && !o.bundle && !o.replay && !o.scene, '--rspack needs a fresh browser bundle from --entry');
    stats.bundler = 'rspack';
  }
  if (o['shared-graphics']) stats.sharedGraphicsBytes = 0;
  required(
    !o.scene ||
      (o.entry &&
        o.camera &&
        !o.bundle &&
        !o.replay &&
        !o.inserts.length &&
        !o['sync-frame'] &&
        !o.deduplicate &&
        !o.regions),
    'Scene mode needs an entry and camera without capture hooks',
  );
  required(
    o.scene || (!o['assume-bt709'] && !o['no-reuse'] && !o['font-dir'] && !o['browser-gradient']),
    'Scene option requires --scene',
  );
  required(!o.slots || /^([1-9]|1[0-6])$/.test(o.slots), 'Use 1–16 slots');
  required(
    !o.painter || (o.scene && ['browser', 'metal'].includes(o.painter)),
    'Choose --scene --painter browser or metal',
  );
  o.painter ??= o.scene ? 'browser' : undefined;
  const browserScene = o.painter === 'browser';
  required(
    !o.decoder || (browserScene && ['software', 'videotoolbox'].includes(o.decoder)),
    'Use --scene --decoder software or videotoolbox with browser paint',
  );
  if (browserScene) o.decoder ??= 'software';
  required(
    o['decode-ahead'] === undefined ||
      (!browserScene && !o['graphics-only'] && /^[0-8]$/.test(o['decode-ahead'])),
    'Use --decode-ahead 0–8 with the Metal compositor',
  );
  required(
    !browserScene ||
      (!o['shared-output'] &&
        !o.layers &&
        !o['browser-gradient'] &&
        !o['no-reuse'] &&
        !o.preset &&
        !o.slots &&
        !o['single-ref'] &&
        !o.record &&
        !o['graphics-only']),
    'Use --painter metal for layer, recording, queue, or x264 preset options',
  );
  required(!o['shared-output'] || !o['graphics-only'], 'Shared output requires a movie');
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
        : {
            preset: o.preset ?? 'medium',
            crf: Number(o.crf ?? 16),
            singleRef: !!o['single-ref'] || o.preset === 'fast',
          },
  });
  const file = join(work, 'picture.mp4');
  const cwd = process.cwd();
  try {
    process.chdir(o.project);
    let plan, job, scene;
    if (o.replay) {
      plan = JSON.parse(await readFile(join(o.replay, 'manifest.json'), 'utf8'));
      required(
        [1, 2].includes(plan.version) &&
          plan.insertCount === o.inserts.length &&
          plan.comp === o.comp &&
          plan.count === plan.frames.length,
        'Wrong overlay manifest',
      );
    } else if (o.scene) {
      const { compileScene } = await import('./scene.mjs');
      const open = () =>
        openBrowser('chrome', {
          browserExecutable: o.chrome,
          chromiumOptions: {},
          logLevel: 'error',
          timeoutInMilliseconds: 120000,
        });
      const opening = browserScene ? open() : null;
      opening?.catch(() => {});
      try {
        scene = await compileScene(o, projectRequire, stats);
        plan = scene.plan;
      } finally {
        browser = await opening;
      }
      if (!browser && scene.needsBrowser) browser = await open();
    } else {
      hooks = installCapture({ rendererEntry, concurrency: workers });
      // Later projects already have an ordered renderer and their own video
      // server. Only the overlay hook is needed on the tested .539 release.
      if (!hooks.stats.active) {
        const pkg = JSON.parse(await readFile(join(dirname(rendererEntry), '../package.json'), 'utf8'));
        required(
          pkg.version === '4.0.539' &&
            o['auto-layers'] &&
            process.platform === 'darwin' &&
            process.arch === 'arm64',
          hooks.stats.reason,
        );
        hooks.stats.reason = 'Remaining media are handled by the project renderer';
      }
      restore = installOverlay(load, () => stream?.graphics);
      const opts = {
        browserExecutable: o['shared-graphics'] ? await graphicsShell(o.chrome, work) : o.chrome,
        chromiumOptions: { gl: 'angle' },
        logLevel: 'error',
        timeoutInMilliseconds: 120000,
      };
      const opening = openBrowser('chrome', opts);
      opening.catch(() => {});
      let serveUrl;
      try {
        serveUrl =
          o.bundle ??
          (await cli('@remotion/bundler').bundle({
            rspack: !!o.rspack,
            ...(o['sync-frame']
              ? {
                  [o.rspack ? 'rspackOverride' : 'webpackOverride']: (cfg) => {
                    cfg.module.rules.unshift({
                      test: /[\\/]remotion[\\/]dist[\\/]esm[\\/]index\.mjs$/,
                      enforce: 'pre',
                      use: [
                        files
                          ? {
                              loader: join(root, 'tools/auto-layers.cjs'),
                              options: { files, liftText: !!o.layers },
                            }
                          : join(root, 'tools/sync-frame.cjs'),
                      ],
                    });
                    return cfg;
                  },
                }
              : {}),
            rootDir: o.project,
            entryPoint: o.entry,
            publicDir: join(o.project, 'public'),
            symlinkPublicDir: true,
            outDir: join(work, 'bundle'),
            enableCaching: true,
          }));
      } finally {
        browser = await opening;
      }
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
        version: o.layers ? 2 : 1,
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
    if (plan.timed && stats.encoder && !o['hardware-bps']) {
      o.crf ??= '18';
      stats.encoder.crf = Number(o.crf);
    }
    stats.layers = plan.version === 2;
    stats.painter = o.painter;
    stats.sharedOutput = !!o['shared-output'];
    if (o['decode-ahead'] !== undefined) stats.decodeAhead = Number(o['decode-ahead']);
    if (o['shared-graphics']) stats.sharedGraphics = true;
    stats.slots = browserScene
      ? null
      : Math.min(Number(o.slots ?? 8), Math.max(2, Math.floor(24000000 / (width * height))));
    stats.timedCamera = !!plan.timed;
    stats.metalGradient = !!plan.shade;
    stats.assume709 = !!plan.assume709;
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
    let media;
    if (plan.timed && !o['graphics-only']) {
      const { inspectMedia } = await import('./camera.mjs');
      media = await inspectMedia(load, o, plan, stats);
    }
    if (o.report) await mkdir(dirname(o.report), { recursive: true });
    if (o.record) {
      await mkdir(dirname(o.record), { recursive: true });
      record = await mkdtemp(join(dirname(o.record), '.hybrid-record-'));
    }
    stats.setupSeconds = elapsed(t0);
    const t = performance.now();
    if (!o['graphics-only'] && !browserScene) stream = encoder(load, plan, file);
    let previous,
      next = first;
    let previousLayer;
    const saved = new Set();
    async function send(frame, geometry, id, png, layer) {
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
      else if (!o['shared-graphics']) stats.overlayBytes += png.length;
      if (o.record) {
        if (!saved.has(id)) {
          await writeFile(join(record, id + '.png'), png, { flag: 'wx' });
          saved.add(id);
        }
        if (layer && !saved.has(layer.id)) {
          await writeFile(join(record, layer.id + '.png'), layer.png, { flag: 'wx' });
          saved.add(layer.id);
        }
        plan.frames.push({ geometry, id, layer: layer ? { id: layer.id, pose: layer.pose } : undefined });
      }
      if (layer) {
        required(
          plan.version === 2 &&
            Array.isArray(layer.pose) &&
            layer.pose.length === 7 &&
            layer.pose.every(Number.isFinite),
          'Invalid layer metadata',
        );
        if (layer.id === previousLayer) layer = { pose: layer.pose };
        else previousLayer = layer.id;
      }
      if (stream) await stream.send(geometry, repeat ? null : png, layer);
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
            !!plan.timed === !!change.timed &&
            !!plan.mediaCover === !!change.mediaCover &&
            !!plan.assume709 === !!change.assume709 &&
            !!plan.muted === !!change.muted &&
            JSON.stringify(plan.shade) === JSON.stringify(change.shade) &&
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
        const { geometry, id, layer } = changed ? change.frames[next - change.first] : original;
        required(/^[0-9a-f]{64}$/.test(id), 'Invalid overlay key');
        const png = id === previous ? null : await readFile(join(changed ? o.patch : o.replay, id + '.png'));
        if (png) required(hash(png) === id, 'Damaged overlay');
        if (layer) {
          required(/^[0-9a-f]{64}$/.test(layer.id), 'Invalid layer key');
          if (previousLayer !== layer.id) {
            layer.png = await readFile(join(changed ? o.patch : o.replay, layer.id + '.png'));
            required(hash(layer.png) === layer.id, 'Damaged layer');
          }
        }
        await send(next, geometry, id, png, layer);
        if (layer) delete layer.png;
      }
    } else if (browserScene) {
      next += await scene.renderMovie({ browser, workers, file, load, media });
    } else if (scene) {
      await scene.render(browser, workers, send);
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
            await send(next, b.geometry, hash(b), b, b.layer);
            b.releaseOverlay();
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
        // Keep rendering while earlier frames drain, with bounded backpressure.
        if (!o['sync-frame']) return tail;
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
      stats.comparison.candidate.file = basename(o.out);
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
    try {
      await Promise.allSettled([stream?.cancel(), browser?.close({ silent: true })]);
      restore?.();
      await hooks?.restore();
    } finally {
      process.chdir(cwd);
      await Promise.all([
        record && rm(record, { recursive: true, force: true }),
        rm(work, { recursive: true, force: true }),
      ]);
    }
  }
}
process.env.REMOTION_TELEMETRY_DISABLED = '1';
process.env.npm_config_offline = 'true';
run().catch((e) => {
  console.error(e);
  process.exit(2);
});
