// Each tab can load its next camera image while Chromium paints this frame.
// Reserve at most one frame per tab. A slow tab can lose its reservation,
// so the ready tabs cannot get arbitrarily far ahead of the encoder.
export function cameraQueue(frames, workers) {
  const reserved = new Map();
  let cursor = 0;
  for (; cursor < Math.min(workers, frames.length); cursor++) reserved.set(cursor, cursor);
  const retries = [];
  return {
    getNextFrame(page) {
      if (!Number.isInteger(page) || page < 0) throw Error('Missing camera tab index');
      if (retries.length) return retries.shift();
      const oldest = reserved.keys().next().value;
      if (oldest === undefined) throw Error('No more camera frames to render');
      const key = !reserved.has(page) || cursor - reserved.get(oldest) >= 2 * workers ? oldest : page;
      const index = reserved.get(key);
      reserved.delete(key);
      // If this tab took another tab's frame, keep its original reservation.
      // Assign the replacement to the tab whose reservation was taken.
      if (cursor < frames.length) reserved.set(reserved.has(page) ? key : page, cursor++);
      return frames[index];
    },
    returnFrame(frame) {
      retries.push(frame);
    },
    next(page) {
      return frames[reserved.get(page)] ?? null;
    },
  };
}

export function installCameraQueue(load, version, workers) {
  const timeline = load('./next-frame-to-render.js');
  const original = timeline.nextFrameToRenderState;
  const pool = load('./pool.js');
  const Pool = pool.Pool;
  const pages = [];
  let queue;
  // In .532 the renderer passes the tab index directly. In .539 each
  // acquire() is followed immediately by a parameterless getNextFrame().
  // Record the order in which the page promises resolve. Both hooks are
  // private to this CLI process and restored even when a render fails.
  if (version === '4.0.539') {
    pool.Pool = class extends Pool {
      async acquire() {
        const page = await super.acquire();
        pages.push(page.pageIndex);
        return page;
      }
    };
  }
  timeline.nextFrameToRenderState = ({ allFramesAndExtraFrames }) => {
    queue = cameraQueue(allFramesAndExtraFrames, workers);
    return {
      getNextFrame: (index) => queue.getNextFrame(version === '4.0.539' ? pages.shift() : index),
      returnFrame: queue.returnFrame,
    };
  };
  return {
    next: (index) => queue?.next(index) ?? null,
    restore() {
      timeline.nextFrameToRenderState = original;
      pool.Pool = Pool;
    },
  };
}
