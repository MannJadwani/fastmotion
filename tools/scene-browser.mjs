// Send timestamped camera samples and precomputed React markup to the
// project's own Chromium build, then encode with its pinned FFmpeg.
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { evaluate, pageFor } from './scene.mjs';
import { cameraServer } from './camera.mjs';
import { hardwareEncoder, hardwareFilter } from './hardware-encoder.mjs';

const check = (condition, why) => {
  if (!condition) throw Error('Scene mode: ' + why);
};

// Sent to the local renderer page. Predecode at most one future image.
// Keep text and spaces in the same separate DOM nodes as client-side React.
async function showFrame(html, src, next, wrapper, zoom) {
  function load(src) {
    const image = new Image();
    image.style.cssText = 'width:100%;height:100%;object-fit:cover';
    image.src = src;
    const ready = image.decode();
    ready.catch(() => {});
    return { image, src, ready };
  }
  let state = window.fastmotion;
  if (!state) {
    const root = document.createElement('div');
    root.style.cssText =
      'position:absolute;inset:0;width:100%;height:100%;display:flex;flex-direction:column';
    const base = wrapper ? root.cloneNode() : root;
    root.style.backgroundColor = 'black';
    document.body.appendChild(root);
    if (wrapper) root.appendChild(base);
    state = window.fastmotion = { root, base };
  }
  if (state.photo?.src !== src) {
    const image = state.preload?.src === src ? state.preload : load(src);
    if (!state.photo) state.base.appendChild(image.image);
    else state.photo.image.replaceWith(image.image);
    state.photo = image;
  }
  if (next && state.preload?.src !== next) state.preload = load(next);
  if (wrapper) state.base.style.transform = 'scale(' + zoom + ')';
  if (state.html !== html) {
    while (state.root.lastChild !== state.root.firstChild) state.root.lastChild.remove();
    const template = document.createElement('template');
    template.innerHTML = html;
    state.root.append(...template.content.firstElementChild.childNodes);
    state.html = html;
  }
  await state.photo.ready;
  return true;
}

function launchEncoder(bin, plan, file, o, shared, load) {
  const size = plan.width + 'x' + plan.height;
  const bps = o['hardware-bps'];
  check(!bps || shared, 'Hardware encoding needs shared memory in both Chromium and FFmpeg');
  const input = shared
    ? [
        '-xerror',
        '-nofind_stream_info',
        '-threads:v',
        '1',
        '-f',
        'remotionshm',
        '-video_size',
        size,
        '-framerate',
        plan.fps + '/1',
        '-control_fd',
        '0',
        '-ack_fd',
        '1',
        '-i',
        'remotion',
        '-vf',
        bps ? hardwareFilter : 'copy',
        '-fps_mode',
        'passthrough',
      ]
    : ['-r', String(plan.fps), '-f', 'image2pipe', '-s', size, '-vcodec', 'mjpeg', '-i', '-'];
  const ff = spawn(
    bin.ffmpeg,
    [
      '-nostdin',
      '-v',
      'error',
      '-n',
      ...input,
      '-an',
      '-c:v',
      ...(bps ? hardwareEncoder(bps) : ['libx264', '-crf', String(o.crf), '-preset', 'medium']),
      '-pix_fmt',
      'yuv420p',
      '-video_track_timescale',
      '90000',
      file,
    ],
    { env: bin.env, stdio: ['pipe', shared ? 'pipe' : 'ignore', 'inherit'] },
  );
  const bridge = shared
    ? load('./remotion-shared-memory-ffmpeg.js').createRemotionSharedMemoryFfmpegBridge({
        control: ff.stdin,
        acknowledgements: ff.stdout,
      })
    : null;
  const done = once(ff, 'close').then(([code]) => check(code === 0, 'encoder failed with status ' + code));
  const failure = Promise.withResolvers();
  failure.promise.catch(() => {});
  ff.stdin.on('error', failure.reject);
  done.catch(failure.reject);
  const acknowledgements = new Set();
  return {
    failed: failure.promise,
    async write(frame, pts) {
      if (bridge) {
        const { waitForAck } = await bridge.writeFrame({ frame, pts });
        acknowledgements.add(waitForAck);
        waitForAck.then(() => acknowledgements.delete(waitForAck), failure.reject);
      } else if (!ff.stdin.write(frame)) {
        await Promise.race([once(ff.stdin, 'drain'), failure.promise]);
      }
    },
    async finish() {
      if (bridge) await bridge.finish();
      else ff.stdin.end();
      await Promise.all([done, ...acknowledgements]);
    },
    async cancel(error) {
      bridge?.fail(error);
      ff.stdin.destroy();
      // FFmpeg may be blocked waiting for the first record in a pipe.
      // On cancellation this private partial output will be discarded.
      if (ff.exitCode === null) ff.kill('SIGKILL');
      await done.catch(() => {});
    },
  };
}

export async function renderMovie({ o, plan, runs, css, stats, browser, workers, file, load, media }) {
  const begin = performance.now();
  const { bin, clock } = media;
  const groups = [];
  for (const run of runs)
    for (const frame of run.frames) {
      const sample = clock.samples[frame.i - plan.first];
      if (groups.at(-1)?.sample !== sample) groups.push({ sample, frames: [] });
      groups.at(-1).frames.push({ ...frame, html: run.html });
    }
  const n = Math.min(groups.length, workers);
  const source = await cameraServer(bin, o, plan, clock, n);
  let capture,
    encoder,
    finished = false;
  const stop = Promise.withResolvers();
  stop.promise.catch(() => {});
  let cancelled = false;
  const pending = new Map();
  const ready = new Set();
  let loops = [],
    watchdog;
  const waiters = new Set();
  try {
    const pages = await Promise.all(
      Array.from({ length: n }, (_, k) => pageFor(browser, k, plan, css, source.url)),
    );
    const { width, height } = plan;
    const { screenshotTask } = load('./screenshot-task.js');
    // Older Remotion releases only expose JPEG capture. Stay on the same
    // transport as the installed CLI, including its own pinned FFmpeg.
    let support;
    try {
      support = load.resolve('./remotion-shared-memory.js');
    } catch (e) {
      if (e.code !== 'MODULE_NOT_FOUND') throw e;
    }
    if (
      support &&
      (
        await load('./prespawn-ffmpeg.js').probeRemotionSharedMemoryFfmpegSupport({
          binariesDirectory: null,
          indent: false,
          logLevel: 'error',
        })
      ).sharedMemory
    ) {
      const { RemotionSharedMemoryCapture } = load(support);
      capture = new RemotionSharedMemoryCapture({
        width,
        height,
        logLevel: 'error',
        indent: false,
        backingDirectory: null,
      });
      capture.setPixelFormat('yuv420p');
      await capture.initializePages(pages);
    }
    const shared = capture?.isSupported() ?? false;
    stats.sharedOutput = shared;
    encoder = launchEncoder(bin, plan, file, o, shared, load);
    encoder.failed.catch(stop.reject);
    Object.assign(stats.scene, {
      decoder: o.decoder,
      sourceSamples: groups.length,
      repeatedSamples: plan.count - groups.length,
      transport: shared ? 'shared-memory' : 'jpeg',
      pageCount: n,
      pagesMs: performance.now() - begin,
    });
    let sent = 0;
    const nextFrame = (i) => {
      if (!pending.has(i)) {
        const job = Promise.withResolvers();
        pending.set(i, job);
      }
      return pending.get(i);
    };
    async function loop(page, index) {
      for (let j = index; j < groups.length && !cancelled; j += n) {
        const group = groups[j];
        const next = groups[j + n]?.sample;
        for (const frame of group.frames) {
          const ordinal = frame.i - plan.first;
          while (!cancelled && ordinal >= sent + 2 * n) await new Promise((resolve) => waiters.add(resolve));
          if (cancelled) return;
          const t = performance.now();
          await evaluate(
            page._client(),
            showFrame,
            frame.html,
            source.url + (group.sample - source.first),
            next === undefined ? null : source.url + (next - source.first),
            plan.wrapped,
            frame.zoom,
          );
          stats.scene.prepareWorkerMs += performance.now() - t;
          if (cancelled) return;
          const paint = performance.now();
          const picture = await screenshotTask({
            page,
            format: 'jpeg',
            height,
            width,
            omitBackground: false,
            path: null,
            jpegQuality: 80,
            scale: 1,
            remotionSharedMemory: shared ? capture : null,
          });
          stats.scene.paintWorkerMs += performance.now() - paint;
          stats.captured++;
          stats.fullPixels += width * height;
          stats.capturedPixels += width * height;
          if (cancelled) {
            await picture.release?.();
            return;
          }
          ready.add(picture);
          nextFrame(ordinal).resolve(picture);
        }
      }
    }
    stats.scene.prepareWorkerMs = stats.scene.paintWorkerMs = 0;
    watchdog = setTimeout(
      () => stop.reject(new Error('Scene mode: no frames completed for 30 seconds')),
      30000,
    );
    loops = pages.map(loop);
    const jobs = Promise.all(loops);
    jobs.catch(stop.reject);
    const drain = async () => {
      for (let i = 0; i < plan.count; i++) {
        const image = await nextFrame(i).promise;
        if (cancelled) return;
        pending.delete(i);
        ready.delete(image);
        await encoder.write(image, i);
        sent++;
        watchdog.refresh();
        for (const resume of waiters) resume();
        waiters.clear();
      }
      await jobs;
      stats.scene.submitMs = performance.now() - begin;
      await encoder.finish();
      finished = true;
      return sent;
    };
    return await Promise.race([drain(), stop.promise]);
  } finally {
    clearTimeout(watchdog);
    cancelled = true;
    for (const resume of waiters) resume();
    if (finished) {
      await Promise.all([source.stop(), capture?.dispose()]);
    } else {
      await encoder?.cancel(new Error('Render stopped'));
      // Pending entries may be empty promises for work that was never
      // started. Only published frames own pool slots that must be returned.
      const cleanup = Promise.allSettled([
        source.stop(),
        ...Array.from(ready, (f) => f.release?.()),
        capture?.dispose(),
        ...loops,
      ]);
      let timer;
      try {
        await Promise.race([
          cleanup,
          new Promise((resolve) => {
            timer = setTimeout(resolve, 5000);
          }),
        ]);
      } finally {
        clearTimeout(timer);
      }
    }
  }
}
