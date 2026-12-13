//! A JavaScriptCore VM stays on one thread. Only the caller paints and encodes.
use std::{sync::mpsc::sync_channel, thread};

const PREFETCH: usize = 3;

fn ordered<T: Send>(
    count: usize,
    workers: usize,
    produce: impl Fn(usize, usize) -> T + Sync,
    mut consume: impl FnMut(usize, T) -> bool,
) -> bool {
    if workers == 0 || workers > 16 {
        return false;
    }
    let produce = &produce;
    thread::scope(|scope| {
        let mut lanes = Vec::new();
        for worker in 0..workers.min(count) {
            let (sender, receiver) = sync_channel(PREFETCH);
            lanes.push(receiver);
            scope.spawn(move || {
                for index in (worker..count).step_by(workers) {
                    if sender.send(produce(worker, index)).is_err() {
                        break;
                    }
                }
            });
        }
        // Dropping the receivers on early exit frees queued snapshots and
        // unblocks every sender before the scoped threads are joined.
        for index in 0..count {
            let Ok(value) = lanes[index % workers].recv() else {
                return false;
            };
            if !consume(index, value) {
                return false;
            }
        }
        true
    })
}

type Handle = usize;
struct Snapshot(Handle, extern "C" fn(Handle));
impl Drop for Snapshot {
    fn drop(&mut self) {
        (self.1)(self.0);
    }
}

/// The Swift caller owns the context until all threads join. Produce returns a
/// retained opaque object. Consume borrows it. Release runs exactly once.
#[no_mangle]
pub extern "C" fn fm_run(
    context: Handle,
    frames: usize,
    workers: usize,
    produce: extern "C" fn(Handle, usize, usize) -> Handle,
    consume: extern "C" fn(Handle, usize, Handle) -> bool,
    release: extern "C" fn(Handle),
) -> bool {
    ordered(
        frames,
        workers,
        |worker, index| Snapshot(produce(context, worker, index), release),
        |index, packet| consume(context, index, packet.0),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};
    #[test]
    fn non_divisible_and_short_jobs() {
        for count in [0, 1, 2, 67] {
            let mut next = 0;
            assert!(ordered(
                count,
                4,
                |w, i| {
                    if i == 0 {
                        thread::sleep(std::time::Duration::from_millis(3));
                    }
                    (w, i)
                },
                |i, payload| {
                    assert_eq!(i, next);
                    assert_eq!(payload, (i % 4, i));
                    next += 1;
                    true
                }
            ));
            assert_eq!(next, count);
        }
        assert!(!ordered(1, 0, |_, _| (), |_, _| true));
    }
    #[test]
    fn cancellation_is_bounded_and_releases_everything() {
        static MADE: AtomicUsize = AtomicUsize::new(0);
        static FREED: AtomicUsize = AtomicUsize::new(0);
        extern "C" fn make(_: usize, _: usize, i: usize) -> usize {
            MADE.fetch_add(1, SeqCst);
            i
        }
        extern "C" fn stop(_: usize, i: usize, p: usize) -> bool {
            assert_eq!(p, i);
            i < 10
        }
        extern "C" fn free(_: usize) {
            FREED.fetch_add(1, SeqCst);
        }
        assert!(!fm_run(0, 9000, 4, make, stop, free));
        assert_eq!(MADE.load(SeqCst), FREED.load(SeqCst));
        assert!(MADE.load(SeqCst) <= 11 + 4 * (PREFETCH + 1));
    }
}
mod animation;
#[cfg(target_os = "macos")]
mod encoder;
mod scene;
