import { execFile, spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { fileURLToPath } from 'node:url';
import { dirname } from 'node:path';
import { promisify } from 'node:util';

const check = (condition, why) => {
  if (!condition) throw Error('Camera: ' + why);
};
const exec = promisify(execFile);

// Map every output time to the last source sample at or before that tick.
// Group adjacent outputs that use the same picture. They can share a single
// decoded image in one tab, even though their graphics and zoom may differ.
export function sourceClock(probe, plan) {
  const { streams, packets } = probe;
  const v = streams?.[0];
  check(
    streams?.length === 1 &&
      v.codec_name === 'h264' &&
      v.pix_fmt === 'yuv420p' &&
      (plan.mediaCover || (v.width === plan.width && v.height === plan.height)) &&
      v.width % 4 === 0 &&
      v.height % 2 === 0 &&
      !v.side_data_list?.some((item) => item.rotation) &&
      (!v.sample_aspect_ratio || ['1:1', '0:1'].includes(v.sample_aspect_ratio)),
    'use one unrotated H.264 camera with square pixels at the output dimensions and width divisible by four',
  );
  check(
    (v.color_space === 'bt709' || (!v.color_space && plan.assume709)) &&
      (!v.color_range || v.color_range === 'tv') &&
      (!v.color_transfer || v.color_transfer === 'bt709') &&
      (!v.color_primaries || v.color_primaries === 'bt709'),
    'requires limited BT.709 video, use --assume-bt709 only for untagged BT.709',
  );
  const [a, b] = v.time_base.split('/').map(Number);
  check(
    Array.isArray(packets) && !packets.some((p) => /[CD]/.test(p.flags ?? '')),
    'corrupt or discarded source packets',
  );
  const pts = packets.map((p) => p.pts).sort((x, y) => x - y);
  check(
    [a, b, v.duration_ts].every((n) => Number.isSafeInteger(n) && n > 0) &&
      pts?.length &&
      pts[0] === 0 &&
      pts.every((n, i) => Number.isSafeInteger(n) && (!i || n > pts[i - 1])) &&
      (!v.nb_frames || pts.length === Number(v.nb_frames)) &&
      pts.at(-1) < v.duration_ts,
    'expected increasing camera timestamps from zero',
  );
  const samples = [];
  let cursor = 0;
  for (let i = plan.first; i < plan.first + plan.count; i++) {
    check(Number.isSafeInteger(i * b), 'time base exceeds safe integer precision');
    const tick = Math.round((i * b) / (plan.fps * a));
    if (tick >= v.duration_ts && plan.followRemotion) break;
    check(tick < v.duration_ts, 'source video ends before the requested frame ' + i);
    while (cursor + 1 < pts.length && pts[cursor + 1] <= tick) cursor++;
    samples.push(cursor);
  }
  check(samples.length > 0, 'no samples overlap the requested range');
  return { samples, length: pts.length, seek: (n) => (n ? ((pts[n] + pts[n - 1]) * a) / (2 * b) : 0) };
}

export async function inspectMedia(load, o, plan, stats) {
  const binary = (type) =>
    load('./compositor/get-executable-path.js').getExecutablePath({
      type,
      logLevel: 'error',
      indent: false,
      binariesDirectory: null,
    });
  const ffmpeg = binary('ffmpeg');
  const bin = {
    ffmpeg,
    ffprobe: binary('ffprobe'),
    env: { ...process.env, DYLD_LIBRARY_PATH: dirname(ffmpeg) },
  };
  const probe = async (file, fields, extra = []) => {
    const { stdout } = await exec(
      bin.ffprobe,
      ['-v', 'error', '-protocol_whitelist', 'file', ...extra, '-show_entries', fields, '-of', 'json', file],
      { env: bin.env, timeout: 30000, maxBuffer: 32 * 1024 * 1024 },
    );
    return JSON.parse(stdout);
  };
  const fields =
    'stream=index,codec_type,codec_name,pix_fmt,width,height,sample_aspect_ratio,color_range,color_space,color_transfer,' +
    'color_primaries,nb_frames,time_base,duration_ts:stream_side_data=rotation:packet=stream_index,pts,flags';
  const probeData = await probe(o.camera, fields);
  const streams = probeData.streams.filter((s) => s.codec_type === 'video');
  const packets = probeData.packets?.filter((p) => p.stream_index === streams[0]?.index);
  const clock = sourceClock({ streams, packets }, plan);
  if (plan.followRemotion) return { bin, clock }; // Match uses Remotion's own audio pipeline.
  const audible = probeData.streams.some((s) => s.codec_type === 'audio') && !plan.muted;
  check(
    !audible || o['audio-from'],
    'unmuted camera audio needs an explicit full-length mix via --audio-from or a muted camera',
  );
  if (o['audio-from']) {
    const mix = await probe(o['audio-from'], 'stream=start_time,duration', ['-select_streams', 'a:0']);
    const audio = mix.streams?.[0];
    check(
      audio &&
        Math.abs(Number(audio.start_time)) <= 1 / plan.fps &&
        Math.abs(Number(audio.duration) - plan.count / plan.fps) <= 1 / plan.fps,
      'the first audio track must start at zero and match the full composition duration within one frame',
    );
  }
  stats.audio = o['audio-from'] ? 'copied' : 'silent';
  return { bin, clock };
}

export async function cameraServer(bin, o, plan, clock, workers) {
  const { width, height } = plan;
  const capacity = Math.min(42, Math.floor((256 * 1024 * 1024) / (54 + width * height * 3)));
  const jump = clock.samples.reduce((m, s, i) => (i ? Math.max(m, s - clock.samples[i - 1]) : m), 1);
  check(capacity >= 3 * workers * jump + 4, 'camera read window is too large, use fewer workers');
  const first = Math.max(0, clock.samples[0] - 5);
  const count = clock.samples.at(-1) - first + 1;
  const exe = fileURLToPath(new URL('../target/release/fm-camera', import.meta.url));
  const token = randomBytes(18).toString('hex');
  const proc = spawn(
    exe,
    [bin.ffmpeg, o.camera, width, height, count, clock.seek(first).toFixed(9), o.decoder].map(String),
    { stdio: ['pipe', 'pipe', 'inherit'] },
  );
  const done = once(proc, 'close');
  proc.stdin.on('error', () => {});
  const stop = async () => {
    proc.stdin.end();
    const [code] = await done;
    check(code === 0, 'camera decoder exited with status ' + code);
  };
  try {
    proc.stdin.write(token);
    const port = await Promise.race([
      once(proc.stdout, 'data', { signal: AbortSignal.timeout(10000) }).then(([line]) =>
        Number(line.toString().trim()),
      ),
      done.then(() => {
        throw Error('Failed to start fm-camera');
      }),
    ]);
    check(Number.isInteger(port) && port > 0 && port < 65536, 'invalid camera port');
    const advance = (frame) => {
      const sample = clock.samples[frame - plan.first];
      if (sample === undefined) return;
      const hint = Buffer.alloc(4);
      hint.writeUInt32LE(sample - first);
      proc.stdin.write(hint);
    };
    return { url: 'http://127.0.0.1:' + port + '/' + token + '/', first, advance, stop };
  } catch (e) {
    await stop().catch(() => {});
    throw e;
  }
}
