// File-backed frame pools are provided by Remotion's patched headless shell.
// The page owns the slot until the native reader acknowledges its copy. No
// composited frames pass through JavaScript, only overlay IDs and dimensions.
import { basename, dirname, join } from 'node:path';
import { writeFile } from 'node:fs/promises';

// The 4.0.532 launcher predates frame pools. Request the same capability
// as the newer shell's launcher without patching the installed renderer.
export async function graphicsShell(executable, work) {
  if (!executable) throw Error('Use --chrome with a Remotion shell supporting file-backed frame pools');
  const wrapper = join(work, 'graphics-shell');
  const quoted = "'" + executable.replaceAll("'", "'\\''") + "'";
  await writeFile(wrapper, '#!/bin/sh\nexec ' + quoted + ' --remotion-shared-memory-capture "$@"\n', {
    flag: 'wx',
    mode: 0o700,
  });
  return wrapper;
}

export function graphicsPool(proc, dir, plan, inserts, stats) {
  const pools = new WeakMap(),
    pending = new Map();
  const header = inserts ? 64 : 32;
  let serial = 0,
    partial = Buffer.alloc(0),
    fault;
  const stop = (e) => {
    fault ??= e;
    for (const { reject } of pending.values()) reject(e);
    pending.clear();
  };
  const acks = proc.stdio[4];
  acks.on('error', stop);
  acks.on('close', () => stop(Error('Graphics reader closed')));
  acks.on('data', (chunk) => {
    partial = Buffer.concat([partial, chunk]);
    while (partial.length >= 4) {
      const id = partial.readUInt32LE();
      partial = partial.subarray(4);
      const wait = pending.get(id);
      if (!wait) return stop(Error('Unknown graphics acknowledgement'));
      pending.delete(id);
      wait.resolve();
    }
  });
  function evict(token) {
    const b = Buffer.alloc(header);
    b.writeUInt32LE(0xfffffffe);
    token.copy(b, 4);
    if (!proc.stdin.destroyed && !proc.stdin.writableEnded) proc.stdin.write(b);
  }
  function upload(pool, m, clip) {
    if (fault) throw fault;
    if (proc.stdin.destroyed || proc.stdin.writableEnded) throw Error('Graphics reader closed');
    const id = ++serial;
    const name = Buffer.from(basename(pool.sharedMemoryName));
    const packet = Buffer.alloc(header + name.length);
    [0xffffffff, id, clip.x, clip.y, m.width, m.height, m.stride, name.length].forEach((v, i) =>
      packet.writeUInt32LE(v, 4 * i),
    );
    name.copy(packet, header);
    const ready = Promise.withResolvers();
    pending.set(id, ready);
    proc.stdin.write(packet, (error) => {
      if (error) stop(error);
    });
    return ready.promise.then(() => packet.subarray(4, 8));
  }
  async function capture(client, clip) {
    if (fault) throw fault;
    let pool = pools.get(client);
    if (!pool) {
      const slotCapacity = plan.width * plan.height * 4 + 64;
      try {
        ({ value: pool } = await client.send('Page.remotionCreateFramePool', {
          slotCount: 1,
          slotCapacity,
          backingDirectory: dir,
          preferredBackend: 'file',
        }));
      } catch (e) {
        throw Error(
          'Shared graphics need the Remotion headless shell with file-backed frame pools. ' + e.message,
        );
      }
      if (
        pool.backend !== 'file' ||
        pool.slotCapacity !== slotCapacity ||
        pool.slotCount !== 1 ||
        dirname(pool.sharedMemoryName) !== dir ||
        !/^rmshm-[A-Za-z0-9_.-]{1,120}$/.test(basename(pool.sharedMemoryName))
      )
        throw Error('Unexpected Chromium graphics pool');
      pool.next = 0;
      pools.set(client, pool);
    }
    const frameId = String(++pool.next);
    const { value } = await client.send('Page.captureScreenshot', {
      format: 'png',
      clip: { ...clip, scale: 1 },
      captureBeyondViewport: true,
      optimizeForSpeed: true,
      fromSurface: true,
      remotionFrameSlot: 0,
      remotionFrameId: frameId,
    });
    const m = value.remotionFrame;
    if (!m) throw Error('Chromium did not publish the shared overlay');
    try {
      if (
        value.data !== '' ||
        m.frameId !== frameId ||
        m.slot !== 0 ||
        m.width !== clip.width ||
        m.height !== clip.height ||
        m.pixelFormat !== 'bgra' ||
        m.alphaType !== 'straight' ||
        m.colorSpace !== 'srgb' ||
        !Number.isSafeInteger(m.stride) ||
        m.stride < 4 * m.width ||
        m.byteLength !== m.stride * m.height ||
        m.byteLength > pool.slotCapacity - 64
      )
        throw Error('Invalid shared overlay format');
      stats.sharedGraphicsBytes += m.byteLength;
      return await upload(pool, m, clip);
    } finally {
      await client.send('Page.remotionReleaseFrame', { slot: 0, frameId });
    }
  }
  // Every resident ID owns a full-size texture even for a cropped image.
  const limit = Math.max(1, Math.min(12, Math.floor(100_000_000 / (4 * plan.width * plan.height))));
  return { capture, evict, limit };
}

// A capture can leave the lookup cache while several out-of-order workers
// still reference it. Release native storage after the last ordered send.
export function holdOverlay(cache, id, issue, evict, limit) {
  let item = cache.get(id);
  const hit = !!item;
  if (!item) {
    const picture = issue();
    let owners = 0;
    item = {
      picture,
      retain: () => {
        owners++;
      },
      release: () => {
        if (--owners === 0 && evict) picture.then(evict, () => {});
      },
    };
    if (id) {
      item.retain();
      cache.set(id, item);
      if (cache.size > limit) {
        const oldest = cache.keys().next().value;
        cache.get(oldest).release();
        cache.delete(oldest);
      }
    }
  }
  item.retain();
  return { hit, picture: item.picture, release: item.release };
}
