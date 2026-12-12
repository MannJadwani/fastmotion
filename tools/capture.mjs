import {spawn, execFile} from 'node:child_process';
import {readFileSync} from 'node:fs';
import {stat} from 'node:fs/promises';
import {createRequire} from 'node:module';
import {dirname, isAbsolute, resolve} from 'node:path';
import {promisify} from 'node:util';

const exec = promisify(execFile);
const version = '4.0.532';
const MiB = 1024 * 1024;

// A CFR claim in a container isn't sufficient. Check every presentation
// timestamp before mapping a request to a frame number. A miss uses the
// unmodified renderer, as do HDR, rotation, transparency and remote URLs.
async function inspect(file, bin) {
  if (!isAbsolute(file) || !(await stat(file)).isFile()) return null;
  const fields = 'stream=codec_name,width,height,start_time,time_base,avg_frame_rate,r_frame_rate,' +
    'color_space,color_transfer,color_range,pix_fmt,nb_frames:stream_side_data=rotation:packet=pts';
  const {stdout} = await exec(bin.ffprobe, [
    '-v', 'error', '-protocol_whitelist', 'file', '-select_streams', 'v',
    '-show_entries', fields, '-of', 'json', file,
  ], {env: bin.env, timeout: 5000, maxBuffer: 4 * MiB});
  const {streams, packets} = JSON.parse(stdout);
  if (streams.length !== 1) return null;
  const s = streams[0];
  if (s?.codec_name !== 'h264' || s.pix_fmt !== 'yuv420p' || s.color_range !== 'tv' ||
      Number(s.start_time) !== 0 || !['bt709', 'bt470bg'].includes(s.color_space) ||
      ![undefined, 'bt709'].includes(s.color_transfer) || s.side_data_list?.some(x => x.rotation) ||
      s.width % 4 || s.height % 2 || s.width * s.height > 4096 * 2160 ||
      s.avg_frame_rate !== s.r_frame_rate) return null;
  const [a, b] = s.avg_frame_rate.split('/').map(Number);
  const [c, d] = s.time_base.split('/').map(Number);
  const fps = a / b;
  if (!packets?.length || packets.length !== Number(s.nb_frames) ||
      !Number.isInteger(fps) || !(fps >= 1 && fps <= 120)) return null;
  const pts = packets.map(p => p.pts).sort((x, y) => x - y);
  if (!pts.every((p, i) => Number.isSafeInteger(p) && p * c * fps === i * d)) return null;
  return {file, bin, fps, length: pts.length, width: s.width, height: s.height};
}

// BI_RGB, 24 bits, packed BGR, bottom row first. Eligible widths have no
// row padding. Chromium gets an ordinary BMP through Remotion's own server.
function bmpHeader(width, height) {
  const size = width * height * 3;
  const b = Buffer.alloc(54);
  b.write('BM');
  b.writeUInt32LE(54 + size, 2);
  b.writeUInt32LE(54, 10);
  b.writeUInt32LE(40, 14);
  b.writeInt32LE(width, 18);
  b.writeInt32LE(height, 22);
  b.writeUInt16LE(1, 26);
  b.writeUInt16LE(24, 28);
  b.writeUInt32LE(size, 34);
  b.writeUInt32LE(2835, 38);
  b.writeUInt32LE(2835, 42);
  return b;
}

// Decoder and buffers live for only one export. Read a few frames ahead,
// bounded by both count and bytes. Requests can arrive out of order.
class Sequence {
  #saved = new Map();
  #wait = new Map();
  #child;
  #closed = false;
  #done;
  #cap;
  #target;
  #next;

  constructor({file, bin, width, height, fps}, requested) {
    this.#next = Math.max(0, requested - 5);
    // Avoid rounding a seek to the wrong side of a frame boundary.
    while ((this.#next * 1_000_000) % fps) this.#next--;
    this.#target = requested;
    const size = 54 + width * height * 3;
    this.#cap = Math.min(18, Math.floor(96 * MiB / size));
    const header = bmpHeader(width, height);
    const child = this.#child = spawn(bin.ffmpeg, [
      '-v', 'error', '-nostdin', '-protocol_whitelist', 'file',
      '-threads', '3', '-filter_threads', '1', '-ss', String(this.#next / fps),
      '-noautorotate', '-i', file, '-map', '0:v:0', '-fps_mode', 'passthrough',
      '-vf', 'vflip', '-pix_fmt', 'bgr24', '-threads', '1', '-c:v', 'rawvideo',
      '-f', 'image2pipe', 'pipe:1',
    ], {env: bin.env, stdio: ['ignore', 'pipe', 'ignore']});
    let frame = null;
    let position = 0;
    child.stdout.on('data', chunk => {
      let start = 0;
      while (start < chunk.length && !this.#closed) {
        if (!frame) {
          frame = Buffer.allocUnsafe(size);
          position = header.copy(frame);
        }
        const copied = chunk.copy(frame, position, start);
        start += copied;
        position += copied;
        if (position === size) {
          const index = this.#next++;
          this.#saved.set(index, frame);
          if (this.#saved.size > this.#cap) this.#saved.delete(this.#saved.keys().next().value);
          const request = this.#wait.get(index);
          if (request) {
            this.#wait.delete(index);
            request.resolve(frame);
          }
          frame = null;
          if (this.#next > this.#target + 3) child.stdout.pause();
        }
      }
    });
    const finish = () => {
      this.#closed = true;
      for (const request of this.#wait.values()) request.resolve(null);
      this.#wait.clear();
    };
    this.#done = new Promise(resolve => child.once('close', () => {finish(); resolve();}));
    child.once('error', finish);
    child.stdout.once('error', finish);
    child.stdout.once('end', finish);
  }

  canRead(index) {
    return this.#saved.has(index) ||
      (!this.#closed && index >= this.#next && index <= this.#next + 48);
  }

  get(index) {
    if (this.#saved.has(index)) return this.#saved.get(index);
    if (!this.canRead(index)) return null;
    if (this.#wait.has(index)) return this.#wait.get(index).promise;
    let resolve;
    const promise = new Promise(done => {resolve = done;});
    this.#wait.set(index, {resolve, promise});
    this.#target = Math.max(index, this.#target);
    this.#child.stdout.resume();
    return promise;
  }

  stop() {
    this.#saved.clear();
    if (this.#child.exitCode === null && !this.#child.killed) {
      this.#child.kill('SIGKILL');
      this.#child.stdout.resume();
    }
    return this.#done;
  }
}

function attachDecoder(server, bin, stats, cleanups) {
  const original = server.compositor.executeCommand;
  const close = server.close;
  const metadata = new Map();
  const streams = new Map();
  const ending = new Set();
  let stopped = false;

  const retire = (key) => {
    const seq = streams.get(key);
    streams.delete(key);
    const done = seq.stop().finally(() => ending.delete(done));
    ending.add(done);
  };
  const stop = async () => {
    stopped = true;
    for (const file of streams.keys()) retire(file);
    await Promise.all(ending);
    cleanups.delete(stop);
  };
  cleanups.add(stop);
  server.close = async () => {
    await Promise.all([stop(), close()]);
  };
  server.compositor.executeCommand = async (name, payload) => {
    if (name !== 'ExtractFrame') return original(name, payload);
    if (!payload.transparent && !stopped) {
      const {src, time} = payload;
      if (!metadata.has(src)) metadata.set(src, inspect(src, bin).catch(() => null));
      const data = await metadata.get(src);
      if (data && !stopped) {
        const t = time * data.fps;
        const index = Math.round(t);
        if (index >= 0 && index < data.length && Math.abs(t - index) < 1e-6) {
          let seq = streams.get(src);
          if (seq && !seq.canRead(index)) {
            retire(src);
            seq = null;
          }
          if (!seq) {
            if (streams.size >= 3) retire(streams.keys().next().value);
            seq = new Sequence(data, index);
          }
          streams.delete(src);
          streams.set(src, seq);
          const buffer = await seq.get(index);
          if (buffer) {
            stats.streamedFrames++;
            return buffer;
          }
        }
      }
    }
    stats.stockFrames++;
    return original(name, payload);
  };
}

// Only for projects whose pictures are deterministic functions of the DOM.
// Do not merge video, canvas, animated or external CSS content. Including
// the inline styles and all filter definitions preserves changing grain seeds.
async function staticMarkupKey() {
  // Match the normal JPEG capture even when the image is reused.
  document.body.style.background = 'black';
  if (!window.isSecureContext || !window.remotion_renderReady || document.fonts.status !== 'loaded' ||
      document.querySelector('video,audio,canvas,iframe,object,embed,img,svg image,input,textarea,' +
        'animate,animateMotion,animateTransform,set,link[rel="stylesheet"]') ||
      document.getAnimations().length || document.adoptedStyleSheets.length) return null;
  if (document.querySelector('svg foreignObject')) return null;
  for (const img of document.querySelectorAll('feImage')) {
    const ref = img.href?.baseVal;
    if (!ref) return null;
    const url = new URL(ref, document.baseURI);
    if (url.origin !== location.origin || !url.pathname.toLowerCase().endsWith('.png')) return null;
  }
  const styles = [];
  for (const sheet of document.styleSheets) {
    if (sheet.href) return null;
    for (const rule of sheet.cssRules) {
      if (rule.type === CSSRule.IMPORT_RULE || /url\((?!#|["']#)/i.test(rule.cssText)) return null;
      styles.push(rule.cssText);
    }
  }
  for (const el of document.querySelectorAll('[style*="url(" i]')) {
    if (/url\((?!#|["']#)/i.test(el.style.cssText)) return null;
  }
  const bytes = new TextEncoder().encode(JSON.stringify([styles, document.body.outerHTML]));
  const digest = await crypto.subtle.digest('SHA-256', bytes);
  return Array.from(new Uint8Array(digest), x => x.toString(16).padStart(2, '0')).join('');
}

// Remotion serializes output through an ordered queue. A worker need not
// sit idle just because an earlier frame is still being captured. Pass every
// JPEG to the original writer and observe every rejection before returning.
async function pipeline(render, options, limit, stats) {
  const write = options.onFrameBuffer;
  if (!write || !options.parallelEncodingEnabled) return render(options);
  const pending = new Set();
  let bytes = 0;
  let failed;
  const abort = new Promise((_, reject) => {failed = reject;});
  const enqueue = async (buffer, frame) => {
    const task = Promise.resolve(write(buffer, frame)).finally(() => {
      pending.delete(task);
      bytes -= buffer.byteLength;
    });
    task.catch(failed);
    pending.add(task);
    bytes += buffer.byteLength;
    stats.peakBacklog = Math.max(stats.peakBacklog, pending.size);
    // Other workers may have to supply the missing frame, so always
    // dispatch this frame to the writer before applying backpressure.
    if (pending.size >= limit || bytes >= 32 * MiB) await task;
  };
  const job = async () => {
    const result = await render({...options, onFrameBuffer: enqueue});
    await Promise.all(pending);
    return result;
  };
  return Promise.race([abort, job()]);
}

// Use in one private CLI process per export. Never writes to node_modules.
export function installCapture({rendererEntry, deduplicate = false, concurrency = 6}) {
  const stats = {active:false, reason:null, streamedFrames:0, stockFrames:0, duplicateFrames:0, peakBacklog:0};
  const cleanups = new Set();
  const undo = [];
  const restore = async () => {
    while (undo.length) undo.pop()();
    await Promise.all(Array.from(cleanups, fn => fn()));
  };
  const fallback = reason => {stats.reason = reason; return {stats, restore};};
  try {
    if (process.platform !== 'darwin' || process.arch !== 'arm64') return fallback('Requires Apple silicon');
    const pkg = JSON.parse(readFileSync(resolve(dirname(rendererEntry), '../package.json'), 'utf8'));
    if (pkg.name !== '@remotion/renderer' || pkg.version !== version) return fallback('Renderer version not tested');
    const load = createRequire(rendererEntry);
    const frames = load('./render-frames.js');
    const capture = load('./take-frame.js');
    const off = load('./offthread-video-server.js');
    const {getExecutablePath} = load('./compositor/get-executable-path.js');
    const binary = type => getExecutablePath({type, logLevel:'error', indent:false, binariesDirectory:null});
    const ffmpeg = binary('ffmpeg');
    const bin = {ffmpeg, ffprobe:binary('ffprobe'), env:{...process.env, DYLD_LIBRARY_PATH:dirname(ffmpeg)}};
    const patch = (target, name, wrap) => {
      const original = target[name];
      if (typeof original !== 'function') throw Error('Incompatible renderer');
      target[name] = wrap(original);
      undo.push(() => {target[name] = original;});
    };

    patch(off, 'startOffthreadVideoServer', start => config => {
      const server = start(config);
      if (!config.binariesDirectory) attachDecoder(server, bin, stats, cleanups);
      return server;
    });
    const pictures = new Map();
    patch(frames, 'internalRenderFrames', render => async options => {
      pictures.clear();
      try {
        return await pipeline(render, options, Math.max(3, Math.min(18, Number(concurrency) * 2 || 12)), stats);
      } finally {
        pictures.clear();
      }
    });
    if (deduplicate) {
      const {puppeteerEvaluateWithCatchAndTimeout: evaluate} = load('./puppeteer-evaluate.js');
      patch(capture, 'takeFrame', take => async options => {
        if (options.imageFormat !== 'jpeg' || !options.wantsBuffer) return take(options);
        const {value: key} = await evaluate({
          page: options.freePage, frame:null, args:[], timeoutInMilliseconds:options.timeoutInMilliseconds,
          pageFunction:staticMarkupKey,
        });
        if (!key) return take(options);
        if (pictures.has(key)) {
          stats.duplicateFrames++;
          return pictures.get(key);
        }
        const pending = take(options);
        pictures.set(key, pending);
        if (pictures.size > 18) pictures.delete(pictures.keys().next().value);
        try {return await pending;}
        catch (error) {pictures.delete(key); throw error;}
      });
    }
    stats.active = true;
    return {stats, restore};
  } catch (error) {
    while (undo.length) undo.pop()();
    return fallback(error.message);
  }
}
