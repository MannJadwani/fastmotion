import assert from 'node:assert/strict';
import { PassThrough } from 'node:stream';
import { setImmediate } from 'node:timers/promises';
import { test } from 'node:test';
import { graphicsPool, holdOverlay } from '../tools/graphics-pool.mjs';

test('cache eviction waits for the last out-of-order consumer', async () => {
  const cache = new Map();
  const retired = [];
  const add = (key, index) =>
    holdOverlay(
      cache,
      key,
      async () => index,
      (n) => retired.push(n),
      1,
    );
  const late = add('caption', 1);
  const early = add('caption', 2);
  assert.equal(early.hit, true);
  assert.equal(await early.picture, 1);
  const next = add('title', 3);
  early.release();
  await setImmediate();
  assert.deepEqual(retired, []);
  late.release();
  next.release();
  const local = add(null, 4);
  local.release();
  await setImmediate();
  assert.deepEqual(retired, [1, 4]);
  assert.deepEqual([...cache.keys()], ['title']);
});

const clip = { x: 6, y: 1, width: 4, height: 3 };
function fixture({ filename = '/job/rmshm-a1', format = {}, inserts = false } = {}) {
  const stdin = new PassThrough();
  const acks = new PassThrough();
  const stats = { sharedGraphicsBytes: 0 };
  const pool = graphicsPool(
    { stdin, stdio: [null, null, null, null, acks] },
    '/job',
    { width: 16, height: 8 },
    inserts,
    stats,
  );
  const events = [];
  const client = {
    async send(method, args) {
      events.push([method, args]);
      if (method === 'Page.remotionCreateFramePool') {
        return {
          value: {
            backend: 'file',
            slotCapacity: args.slotCapacity,
            slotCount: 1,
            sharedMemoryName: filename,
          },
        };
      }
      if (method === 'Page.captureScreenshot') {
        return {
          value: {
            data: '',
            remotionFrame: {
              slot: 0,
              frameId: args.remotionFrameId,
              width: 4,
              height: 3,
              stride: 16,
              byteLength: 48,
              pixelFormat: 'bgra',
              alphaType: 'straight',
              colorSpace: 'srgb',
              ...format,
            },
          },
        };
      }
      assert.equal(method, 'Page.remotionReleaseFrame');
    },
  };
  return { stdin, acks, stats, pool, events, client };
}

test('the browser slot is held until the complete native reply arrives', async () => {
  const { stdin, acks, pool, events, client, stats } = fixture({ inserts: true });
  const capture = pool.capture(client, clip);
  await setImmediate();
  const packet = stdin.read();
  assert.deepEqual(
    Array.from({ length: 8 }, (_, i) => packet.readUInt32LE(i * 4)),
    [0xffffffff, 1, 6, 1, 4, 3, 16, 8],
  );
  assert.equal(packet.subarray(64).toString(), 'rmshm-a1');
  acks.write(packet.subarray(4, 6));
  await setImmediate();
  assert.equal(events.length, 2);
  acks.write(packet.subarray(6, 8));
  const token = await capture;
  assert.equal(token.readUInt32LE(), 1);
  assert.deepEqual(events[2], ['Page.remotionReleaseFrame', { slot: 0, frameId: '1' }]);
  assert.equal(stats.sharedGraphicsBytes, 48);
  pool.evict(token);
  const release = stdin.read();
  assert.equal(release.length, 64);
  assert.equal(release.readUInt32LE(), 0xfffffffe);
  assert.equal(release.readUInt32LE(4), 1);
});

test('invalid browser metadata never reaches the compositor', async () => {
  for (const format of [
    { stride: 1 },
    { slot: 1 },
    { byteLength: 12 },
    { alphaType: 'premultiplied' },
    { frameId: '42' },
  ]) {
    const { stdin, pool, events, client } = fixture({ format });
    await assert.rejects(pool.capture(client, clip), /Invalid shared overlay/);
    assert.equal(stdin.readableLength, 0);
    assert.equal(events.at(-1)[0], 'Page.remotionReleaseFrame');
  }
  const { pool, client } = fixture({ filename: '/other/rmshm-a1' });
  await assert.rejects(pool.capture(client, clip), /Unexpected Chromium/);
});

test('a missing or invalid native reply fails all waiting pages and releases their slots', async () => {
  for (const closed of [true, false]) {
    const { acks, pool, events, client } = fixture();
    const a = pool.capture(client, clip);
    const b = pool.capture({ ...client }, clip);
    await setImmediate();
    if (closed) acks.destroy();
    else acks.write(Buffer.alloc(4));
    const error = closed ? /reader closed/ : /Unknown graphics/;
    await Promise.all([assert.rejects(a, error), assert.rejects(b, error)]);
    assert.equal(events.filter(([k]) => k === 'Page.remotionReleaseFrame').length, 2);
  }
});
