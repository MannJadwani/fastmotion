import test from 'node:test';
import assert from 'node:assert/strict';
import { cameraQueue, installCameraQueue } from '../tools/camera-queue.mjs';
import { sourceClock } from '../tools/camera.mjs';

const plan = { width: 1080, height: 1920, fps: 30, first: 0, count: 480 };
function camera() {
  const packets = Array.from({ length: 404 }, (_, i) => ({ pts: i * 1001 }));
  // Stored order need not be presentation order for a stream with B frames.
  [packets[1], packets[3]] = [packets[3], packets[1]];
  return {
    streams: [
      {
        width: 1080,
        height: 1920,
        codec_name: 'h264',
        pix_fmt: 'yuv420p',
        color_space: 'bt709',
        time_base: '1/24000',
        duration_ts: 404 * 1001,
        nb_frames: '404',
      },
    ],
    packets,
  };
}
test('hold each actual sample until its successor is due', () => {
  const { samples } = sourceClock(camera(), plan);
  assert.equal(samples[274], 218);
  assert.equal(new Set(samples).size, 383);
  assert.deepEqual(
    samples,
    Array.from({ length: 480 }, (_, i) => Math.floor((i * 800) / 1001)),
  );
});
test('a range uses absolute composition time, including the first held picture', () => {
  const { samples, seek } = sourceClock(camera(), { ...plan, first: 254, count: 41 });
  assert.deepEqual(samples, sourceClock(camera(), plan).samples.slice(254, 295));
  assert.equal(seek(0), 0);
  assert.ok(seek(218) > (217 * 1001) / 24000 && seek(218) < (218 * 1001) / 24000);
});
test('a landscape camera requires an explicit cover crop and square pixels', () => {
  const source = camera();
  Object.assign(source.streams[0], { width: 1920, height: 1080 });
  assert.throws(() => sourceClock(source, plan), /output dimensions/);
  assert.equal(sourceClock(source, { ...plan, mediaCover: true }).samples.length, plan.count);
  source.streams[0].sample_aspect_ratio = '4:3';
  assert.throws(() => sourceClock(source, { ...plan, mediaCover: true }), /square pixels/);
});
test('irregular sample durations follow PTS', () => {
  const probe = camera();
  probe.packets = [{ pts: 0 }, { pts: 750 }, { pts: 2600 }, { pts: 2700 }, { pts: 4000 }];
  Object.assign(probe.streams[0], { duration_ts: 4800, nb_frames: 5 });
  assert.deepEqual(sourceClock(probe, { ...plan, count: 6 }).samples, [0, 1, 1, 1, 3, 4]);
  assert.throws(() => sourceClock(probe, { ...plan, count: 7 }), /ends before/);
  assert.deepEqual(
    sourceClock(probe, { ...plan, count: 7, followRemotion: true }).samples,
    [0, 1, 1, 1, 3, 4],
  );
  assert.throws(
    () => sourceClock(probe, { ...plan, first: 6, count: 1, followRemotion: true }),
    /no samples/,
  );
});
test('an explicit assumption only resolves an absent matrix', () => {
  const probe = camera();
  delete probe.streams[0].color_space;
  assert.throws(() => sourceClock(probe, plan), /BT.709/);
  assert.equal(sourceClock(probe, { ...plan, assume709: true }).samples.length, 480);
  probe.streams[0].color_space = 'bt470bg';
  assert.throws(() => sourceClock(probe, { ...plan, assume709: true }), /BT.709/);
});
test('reject incompatible sources before opening a decoder', () => {
  for (const change of [
    { pix_fmt: 'yuv420p10le' },
    { width: 1920 },
    { color_transfer: 'arib-std-b67' },
    { side_data_list: [{ rotation: 90 }] },
    { color_range: 'pc' },
    { sample_aspect_ratio: '4:3' },
    { nb_frames: '403' },
  ]) {
    const probe = camera();
    Object.assign(probe.streams[0], change);
    assert.throws(() => sourceClock(probe, plan));
  }
  const probe = camera();
  for (const flags of ['_D_', '__C']) {
    probe.packets[1].flags = flags;
    assert.throws(() => sourceClock(probe, plan), /corrupt or discarded/);
  }
  delete probe.packets[1].flags;
  probe.packets[1].pts = 0;
  assert.throws(() => sourceClock(probe, plan), /timestamps/);
});

test('lookahead delivers every frame once with uneven workers and a retry', () => {
  const frames = Array.from({ length: 125 }, (_, i) => i + 36);
  for (const workers of [1, 3, 6, 12]) {
    const queue = cameraQueue(frames, workers);
    const delivered = [];
    for (let i = 0; i < frames.length; i++) {
      const slot = (i % 13 === 0 ? 1 : 0) % workers;
      const value = queue.getNextFrame(slot);
      if (i === 21) {
        queue.returnFrame(value);
        assert.equal(queue.getNextFrame(0), value);
      }
      delivered.push(value);
      assert.ok(value <= i + 36 + 2 * workers);
      assert.ok(delivered.includes(i + 36 - 2 * workers) || i < 2 * workers);
    }
    assert.deepEqual(
      delivered.sort((a, b) => a - b),
      frames,
    );
    assert.throws(() => queue.getNextFrame(0), /No more/);
    assert.equal(queue.next(0), null);
  }
});
test('another tab can finish the tail, including underfilled batches', () => {
  const q = cameraQueue([6, 7, 8, 9], 3);
  assert.equal(q.getNextFrame(0), 6);
  assert.equal(q.next(0), 9);
  assert.equal(q.getNextFrame(1), 7);
  assert.equal(q.getNextFrame(1), 8);
  assert.equal(q.getNextFrame(2), 9);
  assert.equal(cameraQueue([112], 6).getNextFrame(0), 112);
});
test('both Remotion adapters assign tabs and restore their hooks', async () => {
  for (const version of ['4.0.532', '4.0.539']) {
    const old = () => {};
    class Pool {
      index = 0;
      acquire() {
        return Promise.resolve({ pageIndex: this.index++ % 2 });
      }
    }
    const pool = { Pool };
    const timeline = { nextFrameToRenderState: old };
    const hooks = installCameraQueue((name) => (name === './pool.js' ? pool : timeline), version, 2);
    const job = timeline.nextFrameToRenderState({ allFramesAndExtraFrames: [10, 11, 12, 13] });
    const instance = new pool.Pool();
    const served = await Promise.all(
      Array.from({ length: 4 }, async () => {
        const page = await instance.acquire();
        const f = job.getNextFrame(version === '4.0.532' ? page.pageIndex : undefined);
        return [f, hooks.next(page.pageIndex)];
      }),
    );
    assert.deepEqual(served, [
      [10, 12],
      [11, 13],
      [12, null],
      [13, null],
    ]);
    hooks.restore();
    assert.equal(pool.Pool, Pool);
    assert.equal(timeline.nextFrameToRenderState, old);
  }
});
